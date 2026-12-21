import AVFoundation
import Foundation
import Speech

/// High-level conversational state for the cascade Full-Duplex controller.
/// Designed so Step 2 (Turn-Taking), Step 3 (Backchannel), and Step 4 (Proactive)
/// can plug directly into this state machine.
enum CascadeFullDuplexState: String, Sendable {
    case idle
    case listening
    case userSpeaking
    case aiThinking
    case aiSpeaking
    case bargeIn

    var displayLabel: String {
        switch self {
        case .idle: return "停止中"
        case .listening: return "聞き取り待機中（AEC有効）"
        case .userSpeaking: return "あなたの発話を聞き取り中..."
        case .aiThinking: return "応答を生成中（割り込み可）"
        case .aiSpeaking: return "AI発話中（話しかけると割り込み）"
        case .bargeIn: return "割り込み検知！聞き取りに切替中..."
        }
    }
}

enum BargeInSensitivity: String, CaseIterable, Identifiable {
    case low
    case medium
    case high

    static let userDefaultsKey = "fullDuplex.bargeInSensitivity"

    var id: String { rawValue }

    var label: String {
        switch self {
        case .low: return "低（大音量スピーカー向け）"
        case .medium: return "標準"
        case .high: return "高（イヤホン・敏感）"
        }
    }

    var shortLabel: String {
        switch self {
        case .low: return "低"
        case .medium: return "標準"
        case .high: return "高"
        }
    }

    /// Extra dB above normal speech threshold required while AI is speaking,
    /// to avoid residual speaker echo triggering false barge-in.
    var bargeInMarginDB: Float {
        switch self {
        case .low: return 11.0
        case .medium: return 7.0
        case .high: return 3.0
        }
    }

    /// Continuous speech duration (ms) required to confirm barge-in.
    var bargeInHoldMs: Double {
        switch self {
        case .low: return 320.0
        case .medium: return 240.0
        case .high: return 170.0
        }
    }

    static func load() -> BargeInSensitivity {
        let raw = UserDefaults.standard.string(forKey: userDefaultsKey) ?? ""
        return BargeInSensitivity(rawValue: raw) ?? .medium
    }
}

/// Persistent single-AVAudioEngine full-duplex audio I/O with hardware AEC (VoiceProcessingIO),
/// adaptive noise-floor VAD, pre-roll ring buffer, barge-in detection, and zero-restart PCM playback.
@MainActor
final class CascadeFullDuplexAudioEngine {
    static let endOfTurnSilenceMsKey = "fullDuplex.endOfTurnSilenceMs"
    static let defaultEndOfTurnSilenceMs: Double = 850.0

    var onPartialTranscript: ((String) -> Void)?
    var onUserSpeechStarted: (() -> Void)?
    var onUserSpeechEnded: ((String) -> Void)?
    var onBargeInDetected: (() -> Void)?
    var onInputLevel: ((Float, Float) -> Void)? // (normalized 0...1, noiseFloorDB)
    var onEngineError: ((String) -> Void)?

    private var engine: AVAudioEngine?
    private var playerNode: AVAudioPlayerNode?
    private var timePitchNode: AVAudioUnitTimePitch?
    private var playbackFormat: AVAudioFormat?
    private var activePlaybackSignal: DuplexPlaybackSignal?

    private var recognizer: SFSpeechRecognizer?
    private var recognitionRequest: SFSpeechAudioBufferRecognitionRequest?
    private var recognitionTask: SFSpeechRecognitionTask?
    private var latestPartialText = ""
    private var recognitionGeneration: UInt64 = 0

    private let tapProcessor = FullDuplexTapProcessor()
    private(set) var isRunning = false
    private(set) var isVoiceProcessingActive = false

    private var localeIdentifier: String {
        UserDefaults.standard.string(forKey: "conversation.language") == "en" ? "en-US" : "ja-JP"
    }

    func updateSensitivity(_ sensitivity: BargeInSensitivity) {
        tapProcessor.updateSensitivity(sensitivity)
    }

    func updateEndOfTurnSilenceMs(_ ms: Double) {
        tapProcessor.updateEndOfTurnSilenceMs(ms)
    }

    func setAIBusy(_ busy: Bool) {
        tapProcessor.setAIBusy(busy)
    }

    func start(
        sensitivity: BargeInSensitivity,
        endOfTurnSilenceMs: Double
    ) async throws {
        stop()

        guard await AVAudioApplication.requestRecordPermission() else {
            throw ConversationError.message("iPhoneの設定でマイクを許可してください")
        }
        guard SFSpeechRecognizer.authorizationStatus() == .authorized,
              let speechRecognizer = SFSpeechRecognizer(locale: Locale(identifier: localeIdentifier)),
              speechRecognizer.isAvailable,
              speechRecognizer.supportsOnDeviceRecognition else {
            throw ConversationError.message("オンデバイス音声認識（SFSpeechRecognizer）を利用できません")
        }
        recognizer = speechRecognizer

        let session = AVAudioSession.sharedInstance()
        try session.setCategory(
            .playAndRecord,
            mode: .voiceChat,
            options: [.defaultToSpeaker, .allowBluetooth]
        )
        try? session.setPreferredIOBufferDuration(0.01)
        try session.setActive(true, options: [])

        let audioEngine = AVAudioEngine()
        let inputNode = audioEngine.inputNode

        // Enable Apple's hardware VoiceProcessingIO (AEC + noise suppression + AGC).
        do {
            try inputNode.setVoiceProcessingEnabled(true)
            inputNode.isVoiceProcessingBypassed = false
            inputNode.isVoiceProcessingAGCEnabled = true
            isVoiceProcessingActive = true
        } catch {
            // Fallback without hardware VP if unavailable (e.g. Simulator).
            isVoiceProcessingActive = false
        }

        let player = AVAudioPlayerNode()
        let timePitch = AVAudioUnitTimePitch()
        guard let fixedPlaybackFormat = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: 48_000,
            channels: 1,
            interleaved: false
        ) else {
            throw ConversationError.message("再生フォーマットの初期化に失敗しました")
        }

        audioEngine.attach(player)
        audioEngine.attach(timePitch)
        audioEngine.connect(player, to: timePitch, format: fixedPlaybackFormat)
        audioEngine.connect(timePitch, to: audioEngine.mainMixerNode, format: fixedPlaybackFormat)

        let tapFormat = inputNode.outputFormat(forBus: 0)
        guard tapFormat.sampleRate > 0, tapFormat.channelCount > 0 else {
            throw ConversationError.message("マイク入力フォーマットを取得できません")
        }

        tapProcessor.configure(
            sampleRate: tapFormat.sampleRate,
            sensitivity: sensitivity,
            endOfTurnSilenceMs: endOfTurnSilenceMs,
            onSpeechStart: { [weak self] in
                Task { @MainActor [weak self] in
                    self?.onUserSpeechStarted?()
                }
            },
            onSpeechEnd: { [weak self] in
                Task { @MainActor [weak self] in
                    self?.handleDetectedSpeechEnd()
                }
            },
            onBargeIn: { [weak self] in
                Task { @MainActor [weak self] in
                    self?.handleDetectedBargeIn()
                }
            },
            onLevel: { [weak self] level, floorDB in
                Task { @MainActor [weak self] in
                    self?.onInputLevel?(level, floorDB)
                }
            }
        )

        let processor = tapProcessor
        inputNode.installTap(onBus: 0, bufferSize: 1024, format: tapFormat) { buffer, _ in
            processor.process(buffer: buffer)
        }

        audioEngine.prepare()
        try audioEngine.start()

        engine = audioEngine
        playerNode = player
        timePitchNode = timePitch
        playbackFormat = fixedPlaybackFormat
        isRunning = true

        startFreshRecognitionSession(flushPreRoll: false)
    }

    func stop() {
        isRunning = false
        isVoiceProcessingActive = false
        stopPlaybackImmediately()
        cancelRecognitionSession()

        if let engine {
            engine.inputNode.removeTap(onBus: 0)
            engine.stop()
        }
        engine = nil
        playerNode = nil
        timePitchNode = nil
        playbackFormat = nil
        recognizer = nil
        tapProcessor.reset()

        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
    }

    /// Immediately halts any playing TTS audio (<20ms) without stopping the audio engine or AEC.
    func stopPlaybackImmediately() {
        playerNode?.stop()
        playerNode?.reset()
        activePlaybackSignal?.resumeNow()
        activePlaybackSignal = nil
    }

    /// Plays a WAV chunk through the persistent VoiceProcessingIO engine so hardware AEC
    /// uses this playback stream as its echo-cancellation reference.
    func playWAVChunk(_ wavData: Data, emotion: SpeechEmotion = .neutral) async throws {
        guard isRunning,
              let engine,
              let player = playerNode,
              let timePitch = timePitchNode,
              let targetFormat = playbackFormat else {
            throw ConversationError.message("全二重オーディオエンジンが起動していません")
        }
        if !engine.isRunning {
            try engine.start()
        }
        guard let decoded = Self.decodeWAVToFloat32Buffer(wavData) else {
            throw ConversationError.message("WAVデータのデコードに失敗しました")
        }
        let bufferToPlay: AVAudioPCMBuffer
        if abs(decoded.format.sampleRate - targetFormat.sampleRate) < 1.0 &&
            decoded.format.channelCount == targetFormat.channelCount {
            bufferToPlay = decoded
        } else if let converted = Self.convert(buffer: decoded, to: targetFormat) {
            bufferToPlay = converted
        } else {
            throw ConversationError.message("再生フォーマットへの変換に失敗しました")
        }

        let effectiveEmotion = SpeechEmotion.isProsodyEnabled ? emotion : .neutral
        let prosody = effectiveEmotion.neuralProsody
        timePitch.pitch = prosody.pitchCents
        timePitch.rate = max(0.5, min(2.0, prosody.rate * StandaloneAudio.playbackRate))

        let signal = DuplexPlaybackSignal()
        activePlaybackSignal = signal

        player.scheduleBuffer(bufferToPlay, at: nil, options: []) {
            signal.resumeNow()
        }
        if !player.isPlaying {
            player.play()
        }

        defer {
            if activePlaybackSignal === signal {
                activePlaybackSignal = nil
            }
        }

        try await withTaskCancellationHandler {
            await signal.wait()
        } onCancel: {
            Task { @MainActor [weak self] in
                self?.stopPlaybackImmediately()
            }
        }
        try Task.checkCancellation()
    }

    /// Manually commits the current utterance (useful in noisy environments).
    func commitCurrentUtteranceNow() {
        guard isRunning else { return }
        tapProcessor.forceEndSpeech()
        handleDetectedSpeechEnd()
    }

    private func handleDetectedBargeIn() {
        guard isRunning else { return }
        stopPlaybackImmediately()
        // Re-arm ASR with pre-roll audio so the very first syllables of the interruption are preserved.
        startFreshRecognitionSession(flushPreRoll: true)
        onBargeInDetected?()
    }

    private func handleDetectedSpeechEnd() {
        guard isRunning else { return }
        let captured = latestPartialText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !captured.isEmpty else {
            // False alarm (breath/noise with no recognized words): stay listening cleanly.
            tapProcessor.markSpeechIdle()
            return
        }
        // End current ASR request and spin up a fresh one for the next turn (or upcoming barge-in).
        let finalText = captured
        latestPartialText = ""
        startFreshRecognitionSession(flushPreRoll: false)
        onUserSpeechEnded?(finalText)
    }

    private func startFreshRecognitionSession(flushPreRoll: Bool) {
        cancelRecognitionSession()
        guard isRunning, let recognizer else { return }

        let request = SFSpeechAudioBufferRecognitionRequest()
        request.requiresOnDeviceRecognition = true
        request.shouldReportPartialResults = true
        if #available(iOS 16.0, *) {
            request.addsPunctuation = true
        }

        recognitionGeneration &+= 1
        let generation = recognitionGeneration
        recognitionRequest = request
        latestPartialText = ""

        tapProcessor.setRecognitionRequest(request, flushPreRoll: flushPreRoll)

        recognitionTask = recognizer.recognitionTask(with: request) { [weak self] result, error in
            Task { @MainActor [weak self] in
                guard let self, self.isRunning, self.recognitionGeneration == generation else { return }
                if let result {
                    let text = result.bestTranscription.formattedString
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                    if !text.isEmpty {
                        self.latestPartialText = text
                        self.onPartialTranscript?(text)
                    }
                }
                if error != nil {
                    // SFSpeechRecognizer periodically expires (~60s) or resets on silence; silently re-arm.
                    if self.isRunning && !self.tapProcessor.isAIBusySnapshot {
                        self.startFreshRecognitionSession(flushPreRoll: false)
                    }
                }
            }
        }
    }

    private func cancelRecognitionSession() {
        tapProcessor.setRecognitionRequest(nil, flushPreRoll: false)
        recognitionRequest?.endAudio()
        recognitionRequest = nil
        recognitionTask?.cancel()
        recognitionTask = nil
    }

    // MARK: - In-memory WAV decoding & sample-rate conversion

    private static func convert(buffer: AVAudioPCMBuffer, to targetFormat: AVAudioFormat) -> AVAudioPCMBuffer? {
        guard let converter = AVAudioConverter(from: buffer.format, to: targetFormat) else { return nil }
        let ratio = targetFormat.sampleRate / buffer.format.sampleRate
        let estimatedFrames = AVAudioFrameCount(ceil(Double(buffer.frameLength) * ratio)) + 64
        guard let outBuffer = AVAudioPCMBuffer(pcmFormat: targetFormat, frameCapacity: estimatedFrames) else {
            return nil
        }

        var didProvideInput = false
        var conversionError: NSError?
        let status = converter.convert(to: outBuffer, error: &conversionError) { _, outStatus in
            if didProvideInput {
                outStatus.pointee = .endOfStream
                return nil
            }
            didProvideInput = true
            outStatus.pointee = .haveData
            return buffer
        }
        guard conversionError == nil, status != .error, outBuffer.frameLength > 0 else { return nil }
        return outBuffer
    }

    private static func decodeWAVToFloat32Buffer(_ data: Data) -> AVAudioPCMBuffer? {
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
}

/// Real-time audio tap processor running off the main thread.
/// Handles adaptive noise-floor tracking, pre-roll ring buffering, speech onset/offset,
/// and continuous-energy barge-in detection while AI is speaking.
private final class FullDuplexTapProcessor: @unchecked Sendable {
    private let lock = NSLock()
    private var sampleRate: Double = 48_000
    private var sensitivity: BargeInSensitivity = .medium
    private var endOfTurnSilenceMs: Double = 850.0

    private var isAIBusy = false
    private var isUserSpeaking = false
    private var noiseFloorDB: Float = -50.0
    private var speechOnsetMs: Double = 0
    private var silenceDurationMs: Double = 0
    private var bargeInHoldAccumMs: Double = 0
    private var lastLevelReportTime: TimeInterval = 0

    private var preRollBuffers: [AVAudioPCMBuffer] = []
    private var preRollDurationMs: Double = 0
    private let maxPreRollMs: Double = 450.0

    private var recognitionRequest: SFSpeechAudioBufferRecognitionRequest?

    private var onSpeechStart: (@Sendable () -> Void)?
    private var onSpeechEnd: (@Sendable () -> Void)?
    private var onBargeIn: (@Sendable () -> Void)?
    private var onLevel: (@Sendable (Float, Float) -> Void)?

    var isAIBusySnapshot: Bool {
        lock.lock()
        defer { lock.unlock() }
        return isAIBusy
    }

    func configure(
        sampleRate: Double,
        sensitivity: BargeInSensitivity,
        endOfTurnSilenceMs: Double,
        onSpeechStart: @escaping @Sendable () -> Void,
        onSpeechEnd: @escaping @Sendable () -> Void,
        onBargeIn: @escaping @Sendable () -> Void,
        onLevel: @escaping @Sendable (Float, Float) -> Void
    ) {
        lock.lock()
        defer { lock.unlock() }
        self.sampleRate = max(8_000, sampleRate)
        self.sensitivity = sensitivity
        self.endOfTurnSilenceMs = max(300, min(2500, endOfTurnSilenceMs))
        self.onSpeechStart = onSpeechStart
        self.onSpeechEnd = onSpeechEnd
        self.onBargeIn = onBargeIn
        self.onLevel = onLevel
        self.isAIBusy = false
        self.isUserSpeaking = false
        self.noiseFloorDB = -50.0
        self.speechOnsetMs = 0
        self.silenceDurationMs = 0
        self.bargeInHoldAccumMs = 0
        self.preRollBuffers.removeAll()
        self.preRollDurationMs = 0
    }

    func reset() {
        lock.lock()
        defer { lock.unlock() }
        recognitionRequest = nil
        preRollBuffers.removeAll()
        preRollDurationMs = 0
        isAIBusy = false
        isUserSpeaking = false
        speechOnsetMs = 0
        silenceDurationMs = 0
        bargeInHoldAccumMs = 0
    }

    func updateSensitivity(_ sensitivity: BargeInSensitivity) {
        lock.lock()
        self.sensitivity = sensitivity
        lock.unlock()
    }

    func updateEndOfTurnSilenceMs(_ ms: Double) {
        lock.lock()
        self.endOfTurnSilenceMs = max(300, min(2500, ms))
        lock.unlock()
    }

    func setAIBusy(_ busy: Bool) {
        lock.lock()
        self.isAIBusy = busy
        if busy {
            self.isUserSpeaking = false
            self.speechOnsetMs = 0
            self.silenceDurationMs = 0
            self.bargeInHoldAccumMs = 0
        }
        lock.unlock()
    }

    func markSpeechIdle() {
        lock.lock()
        isUserSpeaking = false
        speechOnsetMs = 0
        silenceDurationMs = 0
        lock.unlock()
    }

    func forceEndSpeech() {
        lock.lock()
        isUserSpeaking = false
        speechOnsetMs = 0
        silenceDurationMs = 0
        lock.unlock()
    }

    func setRecognitionRequest(_ request: SFSpeechAudioBufferRecognitionRequest?, flushPreRoll: Bool) {
        lock.lock()
        self.recognitionRequest = request
        let toFlush = (flushPreRoll && request != nil) ? preRollBuffers : []
        if flushPreRoll {
            self.isAIBusy = false
            self.isUserSpeaking = true
            self.silenceDurationMs = 0
            self.speechOnsetMs = 0
            self.bargeInHoldAccumMs = 0
        }
        lock.unlock()

        if let request {
            for buf in toFlush {
                request.append(buf)
            }
        }
    }

    func process(buffer: AVAudioPCMBuffer) {
        let frameLength = Int(buffer.frameLength)
        guard frameLength > 0, let channelData = buffer.floatChannelData?[0] else { return }

        var sumSquares: Float = 0
        for i in 0..<frameLength {
            let s = channelData[i]
            sumSquares += s * s
        }
        let rms = sqrtf(sumSquares / Float(frameLength))
        let rmsDB: Float = rms > 1e-6 ? 20.0 * log10f(rms) : -120.0

        let bufferCopy = copyBuffer(buffer)

        var triggerSpeechStart: (@Sendable () -> Void)?
        var triggerSpeechEnd: (@Sendable () -> Void)?
        var triggerBargeIn: (@Sendable () -> Void)?
        var triggerLevel: (@Sendable (Float, Float) -> Void)?
        var reportedLevel: Float = 0
        var reportedFloor: Float = -50
        var asrTarget: SFSpeechAudioBufferRecognitionRequest?
        var preRollToFlush: [AVAudioPCMBuffer] = []

        lock.lock()
        let durationMs = (Double(frameLength) / sampleRate) * 1000.0

        // Maintain pre-roll ring buffer (last ~450ms).
        if let bufferCopy {
            preRollBuffers.append(bufferCopy)
            preRollDurationMs += durationMs
            while preRollDurationMs > maxPreRollMs, preRollBuffers.count > 1 {
                let removed = preRollBuffers.removeFirst()
                preRollDurationMs -= (Double(removed.frameLength) / sampleRate) * 1000.0
            }
        }

        // Adaptive noise floor (only update during quiet non-speaking intervals).
        let baseSpeechThreshold = max(-42.0, noiseFloorDB + 10.0)
        if !isUserSpeaking && !isAIBusy && rmsDB < baseSpeechThreshold {
            let clamped = max(-62.0, min(-34.0, rmsDB))
            noiseFloorDB = noiseFloorDB * 0.96 + clamped * 0.04
        }

        let speechThreshold = max(-42.0, noiseFloorDB + 10.0)
        let releaseThreshold = speechThreshold - 3.0

        if isAIBusy {
            // Gate ASR while AI speaks to prevent echo contamination; watch for sustained barge-in.
            let bargeInThreshold = max(-36.0, speechThreshold + sensitivity.bargeInMarginDB)
            if rmsDB >= bargeInThreshold {
                bargeInHoldAccumMs += durationMs
                if bargeInHoldAccumMs >= sensitivity.bargeInHoldMs {
                    isAIBusy = false
                    isUserSpeaking = true
                    bargeInHoldAccumMs = 0
                    silenceDurationMs = 0
                    triggerBargeIn = onBargeIn
                }
            } else {
                bargeInHoldAccumMs = max(0, bargeInHoldAccumMs - durationMs * 1.5)
            }
        } else {
            if !isUserSpeaking {
                if rmsDB >= speechThreshold {
                    speechOnsetMs += durationMs
                    if speechOnsetMs >= 90.0 {
                        isUserSpeaking = true
                        silenceDurationMs = 0
                        speechOnsetMs = 0
                        asrTarget = recognitionRequest
                        preRollToFlush = preRollBuffers
                        triggerSpeechStart = onSpeechStart
                    }
                } else {
                    speechOnsetMs = max(0, speechOnsetMs - durationMs)
                }
            } else {
                asrTarget = recognitionRequest
                if rmsDB < releaseThreshold {
                    silenceDurationMs += durationMs
                    if silenceDurationMs >= endOfTurnSilenceMs {
                        isUserSpeaking = false
                        silenceDurationMs = 0
                        triggerSpeechEnd = onSpeechEnd
                    }
                } else {
                    silenceDurationMs = 0
                }
            }
        }

        let now = ProcessInfo.processInfo.systemUptime
        if now - lastLevelReportTime >= 0.065 {
            lastLevelReportTime = now
            // Normalize -60dB...0dB into 0...1
            reportedLevel = max(0, min(1, (rmsDB + 60.0) / 50.0))
            reportedFloor = noiseFloorDB
            triggerLevel = onLevel
        }
        lock.unlock()

        if let asrTarget {
            if !preRollToFlush.isEmpty {
                for buf in preRollToFlush {
                    asrTarget.append(buf)
                }
            } else {
                asrTarget.append(buffer)
            }
        }

        triggerSpeechStart?()
        triggerSpeechEnd?()
        triggerBargeIn?()
        triggerLevel?(reportedLevel, reportedFloor)
    }

    private func copyBuffer(_ source: AVAudioPCMBuffer) -> AVAudioPCMBuffer? {
        guard let copy = AVAudioPCMBuffer(pcmFormat: source.format, frameCapacity: source.frameLength) else {
            return nil
        }
        copy.frameLength = source.frameLength
        let channelCount = Int(source.format.channelCount)
        let frameLength = Int(source.frameLength)
        if let src = source.floatChannelData, let dst = copy.floatChannelData {
            for ch in 0..<channelCount {
                dst[ch].update(from: src[ch], count: frameLength)
            }
            return copy
        }
        return nil
    }
}

private final class DuplexPlaybackSignal: @unchecked Sendable {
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
}
