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
        case .low: return 10.0
        case .medium: return 6.0
        case .high: return 2.5
        }
    }

    /// Continuous speech duration (ms) required to confirm barge-in.
    var bargeInHoldMs: Double {
        switch self {
        case .low: return 300.0
        case .medium: return 220.0
        case .high: return 150.0
        }
    }

    static func load() -> BargeInSensitivity {
        let raw = UserDefaults.standard.string(forKey: userDefaultsKey) ?? ""
        return BargeInSensitivity(rawValue: raw) ?? .medium
    }
}

/// Captured user utterance from the full-duplex engine: either live-recognized text
/// (Apple on-device SFSpeechRecognizer) or raw 16 kHz mono Int16 PCM for local ASR
/// (WhisperKit / FluidAudio / fallback).
enum FullDuplexUtterance: Sendable {
    case text(String)
    case pcm16k(Data)
}

/// Persistent single-AVAudioEngine full-duplex audio I/O with hardware AEC (VoiceProcessingIO),
/// adaptive noise-floor VAD, pre-roll ring buffer, barge-in detection, and zero-restart PCM playback.
@MainActor
final class CascadeFullDuplexAudioEngine {
    static let endOfTurnSilenceMsKey = "fullDuplex.endOfTurnSilenceMs"
    static let defaultEndOfTurnSilenceMs: Double = 850.0

    var onPartialTranscript: ((String) -> Void)?
    var onUserSpeechStarted: (() -> Void)?
    var onUserUtteranceReady: ((FullDuplexUtterance) -> Void)?
    var onBargeInDetected: (() -> Void)?
    var onInputLevel: ((Float, Float) -> Void)? // (normalized 0...1, noiseFloorDB)
    var onOutputLevel: ((Float) -> Void)?       // (normalized 0...1 while AI is speaking)

    private var engine: AVAudioEngine?
    private var playerNode: AVAudioPlayerNode?
    private var playbackFormat: AVAudioFormat?
    private var activePlaybackSignal: DuplexPlaybackSignal?

    private var recognizer: SFSpeechRecognizer?
    private var recognitionRequest: SFSpeechAudioBufferRecognitionRequest?
    private var recognitionTask: SFSpeechRecognitionTask?
    private var latestPartialText = ""
    private var recognitionGeneration: UInt64 = 0
    private var pendingFinalContinuation: CheckedContinuation<String, Never>?

    private let tapProcessor = FullDuplexTapProcessor()
    private(set) var isRunning = false
    private(set) var isVoiceProcessingActive = false
    private(set) var isUsingAppleLiveASR = false
    private(set) var activeASRModeLabel = "未起動"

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
        preferAppleLiveASR: Bool,
        sensitivity: BargeInSensitivity,
        endOfTurnSilenceMs: Double
    ) async throws {
        stop()

        guard await AVAudioApplication.requestRecordPermission() else {
            throw ConversationError.message("iPhoneの設定でマイクを許可してください")
        }

        // Try Apple on-device live ASR if preferred; automatically request permission if undetermined,
        // and gracefully fall back to 16 kHz PCM capture (WhisperKit / FluidAudio / offline ASR) otherwise.
        var resolvedRecognizer: SFSpeechRecognizer?
        if preferAppleLiveASR {
            if SFSpeechRecognizer.authorizationStatus() == .notDetermined {
                _ = await ConversationSpeech.authorize()
            }
            if SFSpeechRecognizer.authorizationStatus() == .authorized,
               let candidate = SFSpeechRecognizer(locale: Locale(identifier: localeIdentifier)),
               candidate.isAvailable,
               candidate.supportsOnDeviceRecognition {
                resolvedRecognizer = candidate
            }
        }
        recognizer = resolvedRecognizer
        isUsingAppleLiveASR = (resolvedRecognizer != nil)
        activeASRModeLabel = isUsingAppleLiveASR ? "Apple Live ASR" : "ローカルASR (PCM)"

        let session = AVAudioSession.sharedInstance()
        try session.setCategory(
            .playAndRecord,
            mode: .voiceChat,
            options: [.defaultToSpeaker, .allowBluetooth]
        )
        try? session.setPreferredIOBufferDuration(0.01)
        try session.setActive(true, options: [])

        // Build and start the audio engine. First try with hardware VoiceProcessingIO (AEC);
        // if CoreAudio rejects the graph format (-10868 / kAudioUnitErr_FormatNotSupported),
        // retry automatically without VoiceProcessingIO so Full-Duplex still starts reliably.
        let built: (engine: AVAudioEngine, player: AVAudioPlayerNode, format: AVAudioFormat, vpActive: Bool)
        do {
            built = try buildAndStartEngine(enableVoiceProcessing: true, sensitivity: sensitivity, endOfTurnSilenceMs: endOfTurnSilenceMs)
        } catch {
            built = try buildAndStartEngine(enableVoiceProcessing: false, sensitivity: sensitivity, endOfTurnSilenceMs: endOfTurnSilenceMs)
        }

        engine = built.engine
        playerNode = built.player
        playbackFormat = built.format
        isVoiceProcessingActive = built.vpActive
        isRunning = true
        // Start SFSpeechRecognizer on demand when speech onset is detected so idle silence
        // never causes background recognition timeouts or restart loops.
    }

    private func buildAndStartEngine(
        enableVoiceProcessing: Bool,
        sensitivity: BargeInSensitivity,
        endOfTurnSilenceMs: Double
    ) throws -> (engine: AVAudioEngine, player: AVAudioPlayerNode, format: AVAudioFormat, vpActive: Bool) {
        let audioEngine = AVAudioEngine()
        let inputNode = audioEngine.inputNode
        var vpActive = false

        if enableVoiceProcessing {
            do {
                try inputNode.setVoiceProcessingEnabled(true)
                inputNode.isVoiceProcessingBypassed = false
                inputNode.isVoiceProcessingAGCEnabled = true
                vpActive = true
            } catch {
                vpActive = false
            }
        }

        // Query the output/mixer sample rate AFTER VoiceProcessingIO is configured so we never
        // trigger kAudioUnitErr_FormatNotSupported (-10868). Avoid AVAudioUnitTimePitch in the
        // VoiceProcessingIO graph, which frequently causes -10868 on iOS.
        let mixerRate = audioEngine.mainMixerNode.outputFormat(forBus: 0).sampleRate
        let resolvedRate = (mixerRate >= 16_000 && mixerRate <= 96_000) ? mixerRate : 48_000
        guard let fixedPlaybackFormat = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: resolvedRate,
            channels: 1,
            interleaved: false
        ) else {
            throw ConversationError.message("再生フォーマットの初期化に失敗しました")
        }

        let player = AVAudioPlayerNode()
        audioEngine.attach(player)
        audioEngine.connect(player, to: audioEngine.mainMixerNode, format: fixedPlaybackFormat)

        // Tap playerNode directly for real-time AI output waveform bars (does not disturb AEC).
        let outputMeter = PlaybackLevelTracker { [weak self] level in
            Task { @MainActor [weak self] in
                self?.onOutputLevel?(level)
            }
        }
        player.installTap(onBus: 0, bufferSize: 1024, format: fixedPlaybackFormat) { buffer, _ in
            outputMeter.process(buffer: buffer)
        }

        tapProcessor.configure(
            sensitivity: sensitivity,
            endOfTurnSilenceMs: endOfTurnSilenceMs,
            onSpeechStart: { [weak self] in
                Task { @MainActor [weak self] in
                    self?.handleDetectedSpeechStart()
                }
            },
            onSpeechEnd: { [weak self] pcm16k in
                Task { @MainActor [weak self] in
                    await self?.handleDetectedSpeechEnd(capturedPCM16k: pcm16k)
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
        inputNode.installTap(onBus: 0, bufferSize: 1024, format: nil) { buffer, _ in
            processor.process(buffer: buffer)
        }

        audioEngine.prepare()
        do {
            try audioEngine.start()
        } catch {
            player.removeTap(onBus: 0)
            inputNode.removeTap(onBus: 0)
            audioEngine.stop()
            throw error
        }
        return (audioEngine, player, fixedPlaybackFormat, vpActive)
    }

    func stop() {
        isRunning = false
        isVoiceProcessingActive = false
        isUsingAppleLiveASR = false
        activeASRModeLabel = "停止中"
        stopPlaybackImmediately()
        cancelRecognitionSession()

        playerNode?.removeTap(onBus: 0)
        if let engine {
            engine.inputNode.removeTap(onBus: 0)
            engine.stop()
        }
        engine = nil
        playerNode = nil
        playbackFormat = nil
        recognizer = nil
        tapProcessor.reset()
        onOutputLevel?(0)

        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
    }

    /// Immediately halts any playing TTS audio (<20ms) without stopping the audio engine or AEC.
    func stopPlaybackImmediately() {
        playerNode?.stop()
        playerNode?.reset()
        activePlaybackSignal?.resumeNow()
        activePlaybackSignal = nil
        onOutputLevel?(0)
    }

    /// Plays a WAV chunk through the persistent VoiceProcessingIO engine so hardware AEC
    /// uses this playback stream as its echo-cancellation reference.
    func playWAVChunk(_ wavData: Data, emotion: SpeechEmotion = .neutral) async throws {
        guard isRunning,
              let engine,
              let player = playerNode,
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
            onOutputLevel?(0)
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
        let pcm = tapProcessor.forceEndSpeechAndExtractPCM()
        Task { @MainActor [weak self] in
            await self?.handleDetectedSpeechEnd(capturedPCM16k: pcm)
        }
    }

    private func handleDetectedSpeechStart() {
        guard isRunning else { return }
        if isUsingAppleLiveASR {
            startFreshRecognitionSession(flushPreRoll: true)
        }
        onUserSpeechStarted?()
    }

    private func handleDetectedBargeIn() {
        guard isRunning else { return }
        stopPlaybackImmediately()
        if isUsingAppleLiveASR {
            // Re-arm ASR with pre-roll audio so the very first syllables of the interruption are preserved.
            startFreshRecognitionSession(flushPreRoll: true)
        } else {
            tapProcessor.beginUtteranceFromPreRoll()
        }
        onBargeInDetected?()
    }

    private func handleDetectedSpeechEnd(capturedPCM16k: Data) async {
        guard isRunning else { return }

        if isUsingAppleLiveASR {
            // Signal end of utterance and give SFSpeechRecognizer up to 400ms to flush trailing words.
            recognitionRequest?.endAudio()
            var text = latestPartialText.trimmingCharacters(in: .whitespacesAndNewlines)
            if text.isEmpty {
                text = await waitForFinalRecognition(timeoutMs: 400)
            }
            let finalText = text.trimmingCharacters(in: .whitespacesAndNewlines)
            latestPartialText = ""
            cancelRecognitionSession()

            if !finalText.isEmpty {
                onUserUtteranceReady?(.text(finalText))
                return
            }
            // If Apple Live ASR returned empty despite real audio (>250ms), fall back to PCM recognition.
            if capturedPCM16k.count >= 8_000 {
                onUserUtteranceReady?(.pcm16k(capturedPCM16k))
                return
            }
            tapProcessor.markSpeechIdle()
        } else {
            // Local ASR mode (WhisperKit / FluidAudio): require at least ~220ms of audio.
            guard capturedPCM16k.count >= 7_000 else {
                tapProcessor.markSpeechIdle()
                return
            }
            onUserUtteranceReady?(.pcm16k(capturedPCM16k))
        }
    }

    private func waitForFinalRecognition(timeoutMs: Int) async -> String {
        let initial = latestPartialText.trimmingCharacters(in: .whitespacesAndNewlines)
        if !initial.isEmpty { return initial }
        return await withCheckedContinuation { continuation in
            pendingFinalContinuation = continuation
            Task { @MainActor [weak self] in
                try? await Task.sleep(for: .milliseconds(timeoutMs))
                guard let self else { return }
                self.resolvePendingFinal(with: self.latestPartialText)
            }
        }
    }

    private func resolvePendingFinal(with text: String) {
        if let cont = pendingFinalContinuation {
            pendingFinalContinuation = nil
            cont.resume(returning: text)
        }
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
                        if self.pendingFinalContinuation != nil {
                            self.resolvePendingFinal(with: text)
                        }
                    }
                    if result.isFinal {
                        self.resolvePendingFinal(with: self.latestPartialText)
                    }
                }
                if error != nil {
                    self.resolvePendingFinal(with: self.latestPartialText)
                }
            }
        }
    }

    private func cancelRecognitionSession() {
        resolvePendingFinal(with: latestPartialText)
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
/// Handles adaptive noise-floor tracking, pre-roll ring buffering, 16 kHz mono PCM capture
/// (for WhisperKit / FluidAudio / fallback ASR), speech onset/offset, and barge-in detection.
private final class FullDuplexTapProcessor: @unchecked Sendable {
    private let lock = NSLock()
    private var sensitivity: BargeInSensitivity = .medium
    private var endOfTurnSilenceMs: Double = 850.0

    private var isAIBusy = false
    private var isUserSpeaking = false
    private var noiseFloorDB: Float = -50.0
    private var calibrationRemainingMs: Double = 350.0
    private var calibrationSamples = 0
    private var calibrationSumDB: Float = 0
    private var speechOnsetMs: Double = 0
    private var speechActiveMs: Double = 0
    private var silenceDurationMs: Double = 0
    private var bargeInHoldAccumMs: Double = 0
    private var lastLevelReportTime: TimeInterval = 0

    private var preRollBuffers: [AVAudioPCMBuffer] = []
    private var preRollDurationMs: Double = 0
    private let maxPreRollMs: Double = 450.0

    // Accumulated 16 kHz mono Int16 PCM for the current utterance (max ~30s = 960 KB).
    private var utterancePCM16k = Data()
    private let maxUtterancePCMBytes = 960_000

    private var recognitionRequest: SFSpeechAudioBufferRecognitionRequest?

    private var onSpeechStart: (@Sendable () -> Void)?
    private var onSpeechEnd: (@Sendable (Data) -> Void)?
    private var onBargeIn: (@Sendable () -> Void)?
    private var onLevel: (@Sendable (Float, Float) -> Void)?

    var isAIBusySnapshot: Bool {
        lock.lock()
        defer { lock.unlock() }
        return isAIBusy
    }

    func configure(
        sensitivity: BargeInSensitivity,
        endOfTurnSilenceMs: Double,
        onSpeechStart: @escaping @Sendable () -> Void,
        onSpeechEnd: @escaping @Sendable (Data) -> Void,
        onBargeIn: @escaping @Sendable () -> Void,
        onLevel: @escaping @Sendable (Float, Float) -> Void
    ) {
        lock.lock()
        defer { lock.unlock() }
        self.sensitivity = sensitivity
        self.endOfTurnSilenceMs = max(300, min(2500, endOfTurnSilenceMs))
        self.onSpeechStart = onSpeechStart
        self.onSpeechEnd = onSpeechEnd
        self.onBargeIn = onBargeIn
        self.onLevel = onLevel
        self.isAIBusy = false
        self.isUserSpeaking = false
        self.noiseFloorDB = -50.0
        self.calibrationRemainingMs = 350.0
        self.calibrationSamples = 0
        self.calibrationSumDB = 0
        self.speechOnsetMs = 0
        self.speechActiveMs = 0
        self.silenceDurationMs = 0
        self.bargeInHoldAccumMs = 0
        self.preRollBuffers.removeAll()
        self.preRollDurationMs = 0
        self.utterancePCM16k.removeAll(keepingCapacity: false)
    }

    func reset() {
        lock.lock()
        defer { lock.unlock() }
        recognitionRequest = nil
        preRollBuffers.removeAll()
        preRollDurationMs = 0
        utterancePCM16k.removeAll(keepingCapacity: false)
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
            self.utterancePCM16k.removeAll(keepingCapacity: true)
        }
        lock.unlock()
    }

    func markSpeechIdle() {
        lock.lock()
        isUserSpeaking = false
        speechOnsetMs = 0
        silenceDurationMs = 0
        utterancePCM16k.removeAll(keepingCapacity: true)
        lock.unlock()
    }

    func forceEndSpeechAndExtractPCM() -> Data {
        lock.lock()
        isUserSpeaking = false
        speechOnsetMs = 0
        silenceDurationMs = 0
        let pcm = utterancePCM16k
        utterancePCM16k.removeAll(keepingCapacity: true)
        lock.unlock()
        return pcm
    }

    func beginUtteranceFromPreRoll() {
        lock.lock()
        self.isAIBusy = false
        self.isUserSpeaking = true
        self.silenceDurationMs = 0
        self.speechOnsetMs = 0
        self.bargeInHoldAccumMs = 0
        self.utterancePCM16k.removeAll(keepingCapacity: true)
        for buf in preRollBuffers {
            appendDownsampled16kInt16(from: buf, into: &utterancePCM16k)
        }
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
            self.utterancePCM16k.removeAll(keepingCapacity: true)
            for buf in preRollBuffers {
                appendDownsampled16kInt16(from: buf, into: &utterancePCM16k)
            }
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
        guard frameLength > 0 else { return }

        let rms = computeRMS(buffer: buffer)
        let rmsDB: Float = rms > 1e-6 ? 20.0 * log10f(rms) : -120.0
        let sampleRate = max(8_000.0, buffer.format.sampleRate)
        let bufferCopy = copyMonoFloat32Buffer(buffer)

        var triggerSpeechStart: (@Sendable () -> Void)?
        var triggerSpeechEnd: ((@Sendable (Data) -> Void), Data)?
        var triggerBargeIn: (@Sendable () -> Void)?
        var triggerLevel: (@Sendable (Float, Float) -> Void)?
        var reportedLevel: Float = 0
        var reportedFloor: Float = -58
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
                preRollDurationMs -= (Double(removed.frameLength) / max(8_000.0, removed.format.sampleRate)) * 1000.0
            }
        }

        // Initial 350ms ambient noise calibration so room noise never immediately latches VAD.
        if calibrationRemainingMs > 0 {
            calibrationRemainingMs -= durationMs
            let clamped = max(-72.0, min(-28.0, rmsDB))
            calibrationSumDB += clamped
            calibrationSamples += 1
            noiseFloorDB = calibrationSumDB / Float(max(1, calibrationSamples))
            let now = ProcessInfo.processInfo.systemUptime
            if now - lastLevelReportTime >= 0.065 {
                lastLevelReportTime = now
                reportedLevel = max(0, min(1, (rmsDB + 68.0) / 60.0))
                reportedFloor = noiseFloorDB
                triggerLevel = onLevel
            }
            lock.unlock()
            triggerLevel?(reportedLevel, reportedFloor)
            return
        }

        // Adaptive noise floor (only update during quiet non-speaking intervals).
        let baseSpeechThreshold = max(-46.0, noiseFloorDB + 9.0)
        if !isUserSpeaking && !isAIBusy && rmsDB < baseSpeechThreshold {
            let clamped = max(-70.0, min(-30.0, rmsDB))
            noiseFloorDB = noiseFloorDB * 0.94 + clamped * 0.06
        }

        let speechThreshold = max(-46.0, noiseFloorDB + 9.0)
        let releaseThreshold = speechThreshold - 3.5

        if isAIBusy {
            // Gate ASR while AI speaks to prevent echo contamination; watch for sustained barge-in.
            let bargeInThreshold = max(-40.0, speechThreshold + sensitivity.bargeInMarginDB)
            if rmsDB >= bargeInThreshold {
                bargeInHoldAccumMs += durationMs
                if bargeInHoldAccumMs >= sensitivity.bargeInHoldMs {
                    isAIBusy = false
                    isUserSpeaking = true
                    bargeInHoldAccumMs = 0
                    silenceDurationMs = 0
                    speechActiveMs = 0
                    triggerBargeIn = onBargeIn
                }
            } else {
                bargeInHoldAccumMs = max(0, bargeInHoldAccumMs - durationMs * 1.5)
            }
        } else {
            if !isUserSpeaking {
                if rmsDB >= speechThreshold {
                    speechOnsetMs += durationMs
                    if speechOnsetMs >= 80.0 {
                        isUserSpeaking = true
                        silenceDurationMs = 0
                        speechOnsetMs = 0
                        speechActiveMs = 0
                        utterancePCM16k.removeAll(keepingCapacity: true)
                        for buf in preRollBuffers {
                            appendDownsampled16kInt16(from: buf, into: &utterancePCM16k)
                        }
                        triggerSpeechStart = onSpeechStart
                    }
                } else {
                    speechOnsetMs = max(0, speechOnsetMs - durationMs)
                }
            } else {
                speechActiveMs += durationMs
                asrTarget = recognitionRequest
                if let bufferCopy, utterancePCM16k.count < maxUtterancePCMBytes {
                    appendDownsampled16kInt16(from: bufferCopy, into: &utterancePCM16k)
                }
                if rmsDB < releaseThreshold {
                    silenceDurationMs += durationMs
                } else {
                    silenceDurationMs = 0
                }
                // End turn on sustained silence, or safety cap (15s) to prevent ambient-noise deadlock.
                if silenceDurationMs >= endOfTurnSilenceMs || speechActiveMs >= 15_000.0 {
                    isUserSpeaking = false
                    silenceDurationMs = 0
                    speechActiveMs = 0
                    let capturedPCM = utterancePCM16k
                    utterancePCM16k.removeAll(keepingCapacity: true)
                    if let onSpeechEnd {
                        triggerSpeechEnd = (onSpeechEnd, capturedPCM)
                    }
                }
            }
        }

        let now = ProcessInfo.processInfo.systemUptime
        if now - lastLevelReportTime >= 0.065 {
            lastLevelReportTime = now
            // Normalize -68dB...-8dB into 0...1 so VoiceProcessingIO levels display clearly.
            reportedLevel = max(0, min(1, (rmsDB + 68.0) / 60.0))
            reportedFloor = noiseFloorDB
            triggerLevel = onLevel
        }
        lock.unlock()

        if let asrTarget {
            if !preRollToFlush.isEmpty {
                for buf in preRollToFlush {
                    asrTarget.append(buf)
                }
            } else if let bufferCopy {
                asrTarget.append(bufferCopy)
            }
        }

        triggerSpeechStart?()
        if let (handler, pcm) = triggerSpeechEnd {
            handler(pcm)
        }
        triggerBargeIn?()
        triggerLevel?(reportedLevel, reportedFloor)
    }

    private func computeRMS(buffer: AVAudioPCMBuffer) -> Float {
        let frameLength = Int(buffer.frameLength)
        guard frameLength > 0 else { return 0 }
        var sumSquares: Float = 0
        if let ch = buffer.floatChannelData?[0] {
            for i in 0..<frameLength {
                let s = ch[i]
                sumSquares += s * s
            }
        } else if let ch = buffer.int16ChannelData?[0] {
            for i in 0..<frameLength {
                let s = Float(ch[i]) / 32768.0
                sumSquares += s * s
            }
        }
        return sqrtf(sumSquares / Float(frameLength))
    }

    /// Always normalizes tapped mic buffers to mono Float32 so SFSpeechRecognizer and PCM capture
    /// never choke on multi-channel VoiceProcessingIO layouts.
    private func copyMonoFloat32Buffer(_ source: AVAudioPCMBuffer) -> AVAudioPCMBuffer? {
        let frameLength = Int(source.frameLength)
        guard frameLength > 0,
              let monoFormat = AVAudioFormat(
                commonFormat: .pcmFormatFloat32,
                sampleRate: source.format.sampleRate,
                channels: 1,
                interleaved: false
              ),
              let copy = AVAudioPCMBuffer(pcmFormat: monoFormat, frameCapacity: source.frameLength),
              let dst = copy.floatChannelData?[0] else {
            return nil
        }
        copy.frameLength = source.frameLength
        if let src = source.floatChannelData?[0] {
            dst.update(from: src, count: frameLength)
            return copy
        }
        if let src = source.int16ChannelData?[0] {
            for i in 0..<frameLength {
                dst[i] = Float(src[i]) / 32768.0
            }
            return copy
        }
        return nil
    }

    /// Fast linear-interpolated downsampler from any sample rate to 16 kHz mono Int16 PCM.
    private func appendDownsampled16kInt16(from buffer: AVAudioPCMBuffer, into out: inout Data) {
        let frameLength = Int(buffer.frameLength)
        guard frameLength > 0, let src = buffer.floatChannelData?[0] else { return }
        let srcRate = buffer.format.sampleRate
        guard srcRate >= 8_000 else { return }

        let targetRate = 16_000.0
        let ratio = srcRate / targetRate
        let outCount = max(1, Int(Double(frameLength) / ratio))
        var samples = [Int16](repeating: 0, count: outCount)
        for i in 0..<outCount {
            let pos = Double(i) * ratio
            let idx = min(frameLength - 1, Int(pos))
            let nextIdx = min(frameLength - 1, idx + 1)
            let frac = Float(pos - Double(idx))
            let val = src[idx] * (1.0 - frac) + src[nextIdx] * frac
            let clamped = max(-1.0, min(1.0, val))
            samples[i] = Int16(clamped * 32767.0).littleEndian
        }
        samples.withUnsafeBufferPointer { ptr in
            if let base = ptr.baseAddress {
                out.append(UnsafeBufferPointer(start: base, count: outCount))
            }
        }
    }
}

private final class PlaybackLevelTracker: @unchecked Sendable {
    private let lock = NSLock()
    private var lastReport: TimeInterval = 0
    private let onLevel: @Sendable (Float) -> Void

    init(onLevel: @escaping @Sendable (Float) -> Void) {
        self.onLevel = onLevel
    }

    func process(buffer: AVAudioPCMBuffer) {
        let frameLength = Int(buffer.frameLength)
        guard frameLength > 0, let ch = buffer.floatChannelData?[0] else { return }
        let now = ProcessInfo.processInfo.systemUptime
        lock.lock()
        let shouldReport = (now - lastReport) >= 0.05
        if shouldReport { lastReport = now }
        lock.unlock()
        guard shouldReport else { return }

        var sum: Float = 0
        for i in 0..<frameLength {
            let s = ch[i]
            sum += s * s
        }
        let rms = sqrtf(sum / Float(frameLength))
        let db: Float = rms > 1e-6 ? 20.0 * log10f(rms) : -120.0
        let normalized = max(0, min(1, (db + 54.0) / 46.0))
        onLevel(normalized)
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
