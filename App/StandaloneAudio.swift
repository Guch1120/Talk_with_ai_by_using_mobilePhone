import AVFoundation
import Foundation

@MainActor
final class StandaloneAudio {
    private var recorder: AVAudioRecorder?
    private var player: AVAudioPlayer?
    private var playbackDelegate: PlayerFinishDelegate?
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

    func playChunk(_ data: Data) async throws {
        if !isStreamingSessionActive {
            try beginStreamingPlayback()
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

    func endStreamingPlayback() {
        player?.stop()
        player = nil
        playbackDelegate?.resumeNow()
        playbackDelegate = nil
        isStreamingSessionActive = false
        deactivate()
    }

    func play(_ data: Data) async throws {
        try beginStreamingPlayback()
        defer { endStreamingPlayback() }
        try await playChunk(data)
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
