import AVFoundation
import Foundation

@MainActor
final class StandaloneAudio {
    static let playbackRateKey = "tts.playbackRate"
    static let defaultPlaybackRate: Double = 1.0
    static let minPlaybackRate: Double = 0.7
    static let maxPlaybackRate: Double = 1.6

    static var playbackRate: Float {
        let raw = UserDefaults.standard.object(forKey: playbackRateKey) as? Double ?? defaultPlaybackRate
        return Float(max(minPlaybackRate, min(maxPlaybackRate, raw)))
    }

    var onPlaybackLevel: ((Float) -> Void)?

    private var recorder: AVAudioRecorder?
    private var player: AVAudioPlayer?
    private var playbackDelegate: PlayerFinishDelegate?
    private var audioEngine: AVAudioEngine?
    private var playerNode: AVAudioPlayerNode?
    private var timePitchNode: AVAudioUnitTimePitch?
    private var engineFormat: AVAudioFormat?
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
        // Zero-disk-I/O in-memory PCM playback via persistent turn-scoped AVAudioEngine + AVAudioUnitTimePitch.
        if let buffer = Self.decodeWAVToPCMBuffer(data) {
            let effectiveEmotion = SpeechEmotion.isProsodyEnabled ? emotion : .neutral
            if (try? await playPCMBuffer(buffer, emotion: effectiveEmotion)) != nil {
                return
            }
        }
        // Fallback to AVAudioPlayer for non-PCM WAV variants.
        let player = try AVAudioPlayer(data: data)
        let userRate = Self.playbackRate
        if abs(userRate - 1.0) > 0.01 {
            player.enableRate = true
            player.rate = userRate
        }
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

    private func ensureEngine(for format: AVAudioFormat) throws -> (AVAudioPlayerNode, AVAudioUnitTimePitch) {
        if let engine = audioEngine,
           let node = playerNode,
           let timePitch = timePitchNode,
           let currentFormat = engineFormat,
           currentFormat.sampleRate == format.sampleRate,
           currentFormat.channelCount == format.channelCount {
            if !engine.isRunning {
                try engine.start()
            }
            return (node, timePitch)
        }

        // Rebuild only when audio format changes (once per turn in practice).
        playerNode?.stop()
        audioEngine?.stop()

        let engine = AVAudioEngine()
        let node = AVAudioPlayerNode()
        let timePitch = AVAudioUnitTimePitch()
        engine.attach(node)
        engine.attach(timePitch)
        engine.connect(node, to: timePitch, format: format)
        engine.connect(timePitch, to: engine.mainMixerNode, format: format)
        let levelCallback = onPlaybackLevel
        var lastLevelTime: TimeInterval = 0
        node.installTap(onBus: 0, bufferSize: 1024, format: format) { buffer, _ in
            guard let levelCallback else { return }
            let now = ProcessInfo.processInfo.systemUptime
            guard now - lastLevelTime >= 0.05 else { return }
            lastLevelTime = now
            let frameCount = Int(buffer.frameLength)
            guard frameCount > 0, let ch = buffer.floatChannelData?[0] else { return }
            var sum: Float = 0
            for i in 0..<frameCount {
                let s = ch[i]
                sum += s * s
            }
            let rms = sqrtf(sum / Float(frameCount))
            let db: Float = rms > 1e-6 ? 20.0 * log10f(rms) : -120.0
            let normalized = max(0, min(1, (db + 54.0) / 46.0))
            Task { @MainActor in
                levelCallback(normalized)
            }
        }
        engine.prepare()
        try engine.start()

        audioEngine = engine
        playerNode = node
        timePitchNode = timePitch
        engineFormat = format
        return (node, timePitch)
    }

    private func playPCMBuffer(_ buffer: AVAudioPCMBuffer, emotion: SpeechEmotion) async throws {
        let (node, timePitch) = try ensureEngine(for: buffer.format)
        let prosody = emotion.neuralProsody
        timePitch.pitch = prosody.pitchCents
        timePitch.rate = max(0.5, min(2.0, prosody.rate * Self.playbackRate))

        let finishedSignal = PlayerFinishDelegate()
        self.playbackDelegate = finishedSignal
        node.scheduleBuffer(buffer, at: nil, options: []) {
            finishedSignal.resumeNow()
        }
        if !node.isPlaying {
            node.play()
        }

        defer {
            if self.playbackDelegate === finishedSignal {
                self.playbackDelegate = nil
            }
        }

        try await withTaskCancellationHandler {
            await finishedSignal.wait()
        } onCancel: {
            Task { @MainActor [weak self] in
                self?.playerNode?.stop()
                self?.playbackDelegate?.resumeNow()
            }
        }
        try Task.checkCancellation()
    }

    /// Parses standard uncompressed RIFF/WAVE bytes directly in memory into a Float32 AVAudioPCMBuffer.
    private static func decodeWAVToPCMBuffer(_ data: Data) -> AVAudioPCMBuffer? {
        guard data.count >= 44,
              String(data: data.prefix(4), encoding: .ascii) == "RIFF",
              String(data: data.subdata(in: 8..<12), encoding: .ascii) == "WAVE" else {
            return nil
        }

        var audioFormat: UInt16 = 0
        var channels: UInt16 = 0
        var sampleRate: UInt32 = 0
        var bitsPerSample: UInt16 = 0
        var pcmRange: Range<Int>?

        var offset = 12
        while offset + 8 <= data.count {
            let chunkID = String(data: data.subdata(in: offset..<(offset + 4)), encoding: .ascii) ?? ""
            let chunkSize = Int(readUInt32LE(data, at: offset + 4))
            let payloadStart = offset + 8
            let payloadEnd = min(data.count, payloadStart + chunkSize)
            if chunkID == "fmt " && payloadEnd - payloadStart >= 16 {
                audioFormat = readUInt16LE(data, at: payloadStart)
                channels = readUInt16LE(data, at: payloadStart + 2)
                sampleRate = readUInt32LE(data, at: payloadStart + 4)
                bitsPerSample = readUInt16LE(data, at: payloadStart + 14)
            } else if chunkID == "data" && payloadEnd > payloadStart {
                pcmRange = payloadStart..<payloadEnd
                break
            }
            offset = payloadStart + chunkSize + (chunkSize & 1)
        }

        guard let pcmRange,
              channels == 1 || channels == 2,
              sampleRate >= 8000,
              (audioFormat == 1 && bitsPerSample == 16) || (audioFormat == 3 && bitsPerSample == 32) else {
            return nil
        }

        let bytesPerSample = Int(bitsPerSample / 8)
        let frameStride = bytesPerSample * Int(channels)
        let frameCount = (pcmRange.upperBound - pcmRange.lowerBound) / frameStride
        guard frameCount > 0,
              let format = AVAudioFormat(
                commonFormat: .pcmFormatFloat32,
                sampleRate: Double(sampleRate),
                channels: AVAudioChannelCount(channels),
                interleaved: false
              ),
              let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(frameCount)),
              let channelData = buffer.floatChannelData else {
            return nil
        }
        buffer.frameLength = AVAudioFrameCount(frameCount)

        let chCount = Int(channels)
        data.withUnsafeBytes { raw in
            let base = raw.baseAddress!.advanced(by: pcmRange.lowerBound)
            if audioFormat == 1 {
                let src = base.assumingMemoryBound(to: Int16.self)
                for frame in 0..<frameCount {
                    for ch in 0..<chCount {
                        let sample = Int16(littleEndian: src[frame * chCount + ch])
                        channelData[ch][frame] = Float(sample) / 32768.0
                    }
                }
            } else {
                let src = base.assumingMemoryBound(to: UInt32.self)
                for frame in 0..<frameCount {
                    for ch in 0..<chCount {
                        let bits = UInt32(littleEndian: src[frame * chCount + ch])
                        channelData[ch][frame] = Float(bitPattern: bits)
                    }
                }
            }
        }
        return buffer
    }

    private static func readUInt16LE(_ data: Data, at offset: Int) -> UInt16 {
        UInt16(data[offset]) | (UInt16(data[offset + 1]) << 8)
    }

    private static func readUInt32LE(_ data: Data, at offset: Int) -> UInt32 {
        UInt32(data[offset])
            | (UInt32(data[offset + 1]) << 8)
            | (UInt32(data[offset + 2]) << 16)
            | (UInt32(data[offset + 3]) << 24)
    }

    func endStreamingPlayback() {
        player?.stop()
        player = nil
        playerNode?.removeTap(onBus: 0)
        playerNode?.stop()
        playerNode = nil
        audioEngine?.stop()
        audioEngine = nil
        timePitchNode = nil
        engineFormat = nil
        playbackDelegate?.resumeNow()
        playbackDelegate = nil
        isStreamingSessionActive = false
        onPlaybackLevel?(0)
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
