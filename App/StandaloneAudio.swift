import AVFoundation
import Foundation

@MainActor
final class StandaloneAudio {
    private var recorder: AVAudioRecorder?
    private var player: AVAudioPlayer?
    private var playbackDelegate: PlayerFinishDelegate?
    private var audioEngine: AVAudioEngine?
    private var playerNode: AVAudioPlayerNode?
    private var isStreamingSessionActive = false

    func record() async throws {
        guard await AVAudioApplication.requestRecordPermission() else {
            throw ConversationError.message("iPhoneの設定でマイクを許可してください")
        }
        let session = AVAudioSession.sharedInstance()
        try session.setCategory(.playAndRecord, mode: .default, options: [.defaultToSpeaker])
        try session.setActive(true)
        let url = URL.temporaryDirectory.appending(path: UUID().uuidString).appendingPathExtension("wav")
        do {
            let recorder = try AVAudioRecorder(url: url, settings: [
                AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: 16_000,
                AVNumberOfChannelsKey: 1, AVLinearPCMBitDepthKey: 16,
                AVLinearPCMIsFloatKey: false, AVLinearPCMIsBigEndianKey: false
            ])
            guard recorder.record() else {
                throw ConversationError.message("マイクで録音できません")
            }
            self.recorder = recorder
        } catch {
            try? FileManager.default.removeItem(at: url)
            deactivate()
            throw error
        }
    }

    func endRecording(keepSessionActive: Bool = false) throws -> Data {
        guard let recorder else { throw ConversationError.message("録音データがありません") }
        recorder.stop()
        self.recorder = nil
        defer { try? FileManager.default.removeItem(at: recorder.url) }
        if !keepSessionActive {
            deactivate()
        }
        let file = try AVAudioFile(forReading: recorder.url, commonFormat: .pcmFormatInt16, interleaved: true)
        guard file.length > 0, file.length <= 9_600_000,
              file.processingFormat.sampleRate == 16_000, file.processingFormat.channelCount == 1,
              let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat,
                                            frameCapacity: AVAudioFrameCount(file.length)) else {
            throw ConversationError.message("録音した音声の形式を読み込めません")
        }
        try file.read(into: buffer)
        guard let samples = buffer.int16ChannelData?[0] else {
            throw ConversationError.message("録音した音声を読み込めません")
        }
        return Data(bytes: samples, count: Int(buffer.frameLength) * 2)
    }

    func beginStreamingPlayback() throws {
        let session = AVAudioSession.sharedInstance()
        try session.setCategory(.playback, mode: .spokenAudio, options: [.duckOthers])
        try session.setActive(true)
        isStreamingSessionActive = true
    }

    func playChunk(_ data: Data, emotion: SpeechEmotion = .neutral) async throws {
        if !isStreamingSessionActive {
            try beginStreamingPlayback()
        }
        if SpeechEmotion.isProsodyEnabled && emotion != .neutral {
            if (try? await playChunkWithProsody(data, emotion: emotion)) != nil {
                return
            }
        }
        let player = try AVAudioPlayer(data: data)
        let delegate = PlayerFinishDelegate()
        player.delegate = delegate
        self.player = player
        self.playbackDelegate = delegate
        player.prepareToPlay()
        guard player.play() else { throw ConversationError.message("応答を再生できません") }
        do {
            try await withTaskCancellationHandler {
                await delegate.wait()
            } onCancel: {
                Task { @MainActor [weak self] in
                    self?.player?.stop()
                    self?.playbackDelegate?.resumeNow()
                }
            }
        }
        try Task.checkCancellation()
        self.player = nil
        self.playbackDelegate = nil
    }

    private func playChunkWithProsody(_ data: Data, emotion: SpeechEmotion) async throws {
        let tempURL = URL.temporaryDirectory.appending(path: UUID().uuidString).appendingPathExtension("wav")
        try data.write(to: tempURL, options: .atomic)
        defer { try? FileManager.default.removeItem(at: tempURL) }

        let file = try AVAudioFile(forReading: tempURL)
        let frameCount = AVAudioFrameCount(file.length)
        guard frameCount > 0,
              let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: frameCount) else {
            throw ConversationError.message("音声バッファを読み込めません")
        }
        try file.read(into: buffer)

        let engine = AVAudioEngine()
        let node = AVAudioPlayerNode()
        let timePitch = AVAudioUnitTimePitch()
        let prosody = emotion.neuralProsody
        timePitch.pitch = prosody.pitchCents
        timePitch.rate = prosody.rate

        engine.attach(node)
        engine.attach(timePitch)
        engine.connect(node, to: timePitch, format: buffer.format)
        engine.connect(timePitch, to: engine.mainMixerNode, format: buffer.format)

        try engine.start()
        self.audioEngine = engine
        self.playerNode = node

        let finishedSignal = PlayerFinishDelegate()
        self.playbackDelegate = finishedSignal
        node.scheduleBuffer(buffer, at: nil, options: []) {
            finishedSignal.resumeNow()
        }
        node.play()

        defer {
            node.stop()
            engine.stop()
            self.playerNode = nil
            self.audioEngine = nil
            self.playbackDelegate = nil
        }

        try await withTaskCancellationHandler {
            await finishedSignal.wait()
        } onCancel: {
            Task { @MainActor [weak self] in
                self?.playerNode?.stop()
                self?.audioEngine?.stop()
                self?.playbackDelegate?.resumeNow()
            }
        }
        try Task.checkCancellation()
    }

    func endStreamingPlayback() {
        player?.stop()
        player = nil
        playerNode?.stop()
        playerNode = nil
        audioEngine?.stop()
        audioEngine = nil
        playbackDelegate?.resumeNow()
        playbackDelegate = nil
        isStreamingSessionActive = false
        deactivate()
    }

    func play(_ data: Data, emotion: SpeechEmotion = .neutral) async throws {
        try beginStreamingPlayback()
        defer { endStreamingPlayback() }
        try await playChunk(data, emotion: emotion)
    }

    func deactivate() {
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
    }
}

private final class PlayerFinishDelegate: NSObject, AVAudioPlayerDelegate, @unchecked Sendable {
    private let lock = NSLock()
    private var finished = false
    private var continuation: CheckedContinuation<Void, Never>?

    func wait() async {
        await withCheckedContinuation { cont in
            lock.lock()
            if finished {
                lock.unlock()
                cont.resume()
            } else {
                continuation = cont
                lock.unlock()
            }
        }
    }

    func resumeNow() {
        lock.lock()
        finished = true
        let cont = continuation
        continuation = nil
        lock.unlock()
        cont?.resume()
    }

    func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) {
        resumeNow()
    }

    func audioPlayerDecodeErrorDidOccur(_ player: AVAudioPlayer, error: Error?) {
        resumeNow()
    }
}
