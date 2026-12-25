import AVFoundation
import CoreML
import FluidAudio
import Foundation
import Speech

/// High-level conversational state for the cascade Full-Duplex controller.
/// Designed so Step 2 (Turn-Taking), Step 3 (Backchannel), and Step 4 (Proactive)
/// can plug directly into this state machine.
enum CascadeFullDuplexState: String, Sendable {
    case idle
    case calibrating
    case listening
    case userSpeaking
    case aiThinking
    case aiSpeaking
    case bargeIn

    var displayLabel: String {
        switch self {
        case .idle: return "停止中"
        case .calibrating: return "環境音を計測中（少しお待ちください）..."
        case .listening: return "聞き取り待機中（話しかけてください）"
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

    /// Continuous speech duration (ms) required to confirm barge-in (prevents self-echo triggers).
    var bargeInHoldMs: Double {
        switch self {
        case .low: return 220.0
        case .medium: return 160.0
        case .high: return 110.0
        }
    }

    /// Echo-model evidence (ms) of near-end sound required to interrupt the AI while it is audible.
    var nearEndEvidenceMs: Double {
        switch self {
        case .low: return 180.0
        case .medium: return 130.0
        case .high: return 90.0
        }
    }

    /// Silero neural VAD speech probability required (alongside echo-floor energy check) for barge-in.
    var bargeInVadThreshold: Float {
        switch self {
        case .low: return 0.58
        case .medium: return 0.48
        case .high: return 0.35
        }
    }

    /// Extra dB above the live AI-playback echo floor required to trigger barge-in.
    var bargeInEchoDeltaDB: Float {
        switch self {
        case .low: return 12.0
        case .medium: return 8.5
        case .high: return 5.5
        }
    }

    /// Interpolation ratio between AI echo floor (0.0) and learned user speaking level (1.0).
    var bargeInUserLevelRatio: Float {
        switch self {
        case .low: return 0.65
        case .medium: return 0.45
        case .high: return 0.30
        }
    }

    static func load() -> BargeInSensitivity {
        let raw = UserDefaults.standard.string(forKey: userDefaultsKey) ?? ""
        return BargeInSensitivity(rawValue: raw) ?? .medium
    }
}

/// Hot-reloadable tuning parameters for Full-Duplex VAD, Barge-In, and Smart Turn.
/// Can be updated live over USB via `POST /api/tuning` without rebuilding the app.
struct FullDuplexTuningParams: Sendable, Equatable {
    /// true: learned echo-leak model decides barge-in during playback. false: previous RMS thresholds (for A/B).
    var echoModelBargeIn: Bool = true
    var nearEndEvidenceMsOverride: Double? = nil
    /// Subtract linearly predictable echo in the app, on top of whatever iOS cancels.
    var linearAEC: Bool = true
    /// Keeps the last 30 s of mic + playback in memory for `GET /api/duplex/tape` (USB only). Off by default.
    var debugTape: Bool = false
    var bargeInHoldMsOverride: Double? = nil
    var bargeInVadThresholdOverride: Float? = nil
    var bargeInEchoDeltaDBOverride: Float? = nil
    var bargeInUserLevelRatioOverride: Float? = nil
    var aiPlaybackEchoGuardMs: Double = 400.0
    var playbackEnvelopeScale: Float = 0.50
    var bargeInPreRollMs: Double = 220.0
    var allowEnergyOnlyBargeIn: Bool = false
    var softPauseEnabled: Bool = true
    var voiceprintRejectThreshold: Float = 0.93
    var vapAssistEnabled: Bool = true
    /// `p_now` of the AI side from which a pause counts as the end of the user's turn.
    var vapCommitThreshold: Float = 0.68
    /// With VAP v3 running, Smart Turn's "complete" also needs this much `p_now` of the AI side. 0: Smart Turn alone.
    var smartTurnMinVAP: Float = 0.6
    /// Score from which the LLM's judgement "just a reaction" lets the AI talk on.
    var reactionMinScore: Float = 2.0
    /// ... unless VAP v3 is this sure that the user takes the turn. (Recorded talk: 0 of 12 reactions, 9 of 18 turns.)
    var reactionMaxVAPUser: Float = 0.85
    var vadSpeechThreshold: Float = 0.45
    var vadSilenceThreshold: Float = 0.28
    var sileroBoostMaxGain: Float = 8.0
    var smartTurnCompleteThreshold: Float = 0.65
    var smartTurnPauseMs: Double = 300.0
    var backchannelMaxTurnProb: Float = 0.55
    var backchannelMinSpeechMs: Double = 1400.0

    func toDictionary(sensitivity: BargeInSensitivity) -> [String: Any] {
        [
            "echo_model_barge_in": echoModelBargeIn,
            "near_end_evidence_ms": nearEndEvidenceMsOverride ?? sensitivity.nearEndEvidenceMs,
            "debug_tape": debugTape,
            "linear_aec": linearAEC,
            "barge_in_hold_ms": bargeInHoldMsOverride ?? sensitivity.bargeInHoldMs,
            "barge_in_vad_threshold": Double(bargeInVadThresholdOverride ?? sensitivity.bargeInVadThreshold),
            "barge_in_echo_delta_db": Double(bargeInEchoDeltaDBOverride ?? sensitivity.bargeInEchoDeltaDB),
            "barge_in_user_level_ratio": Double(bargeInUserLevelRatioOverride ?? sensitivity.bargeInUserLevelRatio),
            "ai_playback_echo_guard_ms": aiPlaybackEchoGuardMs,
            "playback_envelope_scale": Double(playbackEnvelopeScale),
            "barge_in_pre_roll_ms": bargeInPreRollMs,
            "allow_energy_only_barge_in": allowEnergyOnlyBargeIn,
            "soft_pause_enabled": softPauseEnabled,
            "voiceprint_reject_threshold": Double(voiceprintRejectThreshold),
            "vap_assist_enabled": vapAssistEnabled,
            "vap_commit_threshold": Double(vapCommitThreshold),
            "smart_turn_min_vap": Double(smartTurnMinVAP),
            "reaction_min_score": Double(reactionMinScore),
            "reaction_max_vap_user": Double(reactionMaxVAPUser),
            "vad_speech_threshold": Double(vadSpeechThreshold),
            "vad_silence_threshold": Double(vadSilenceThreshold),
            "silero_boost_max_gain": Double(sileroBoostMaxGain),
            "smart_turn_complete_threshold": Double(smartTurnCompleteThreshold),
            "smart_turn_pause_ms": smartTurnPauseMs,
            "backchannel_max_turn_prob": Double(backchannelMaxTurnProb),
            "backchannel_min_speech_ms": backchannelMinSpeechMs,
        ]
    }
}

/// Captured user utterance from the full-duplex engine: either live-recognized text
/// (Apple on-device SFSpeechRecognizer) or raw 16 kHz mono Int16 PCM for local ASR
/// (WhisperKit / FluidAudio / fallback).
enum FullDuplexUtterance: Sendable {
    /// The live text, and the audio for a second, better transcription.
    case text(String, pcm16k: Data)
    case pcm16k(Data)
}

/// Persistent single-AVAudioEngine full-duplex audio I/O with hardware AEC (VoiceProcessingIO),
/// adaptive noise-floor VAD, pre-roll ring buffer, barge-in detection, and zero-restart PCM playback.
@MainActor
final class CascadeFullDuplexAudioEngine {
    static let endOfTurnSilenceMsKey = "fullDuplex.endOfTurnSilenceMs"
    static let defaultEndOfTurnSilenceMs: Double = 850.0

    var onPartialTranscript: ((String) -> Void)?
    /// How surely this interjection is only a reaction to what the AI says (log-odds). nil: no judgement available.
    var judgeReaction: ((String) async -> Float?)?
    /// A second transcription of the same audio, nil while its model is not ready.
    var transcribeAgain: ((Data) async -> String?)?
    /// Words the user is likely to say next. They steer the recognizer between homophones and towards names.
    var recognitionHints: (() -> [String])?
    /// Final transcripts with the recognizer's other candidates, for judging what a better choice could gain.
    private(set) var recognitionLog: [String] = []
    var onCalibrationFinished: (() -> Void)?
    var onUserSpeechStarted: (() -> Void)?
    var onUserSpeechDiscarded: (() -> Void)?
    var onUserUtteranceReady: ((FullDuplexUtterance) -> Void)?
    var onBackchannelWindow: (() -> Void)?
    var onBargeInDetected: (() -> Void)?
    var onSoftPauseResumed: ((String) -> Void)?
    var onInputLevel: ((Float, Float) -> Void)? // (normalized 0...1, noiseFloorDB)
    var onOutputLevel: ((Float) -> Void)?       // (normalized 0...1 while AI is speaking)
    var onTurnTelemetry: ((String) -> Void)?    // e.g. "Silero VAD • SmartTurn p=0.86 (4ms)"
    var onWarmupProgress: ((String?, String?) -> Void)? // (overlayTitle, detail) nil title = hide overlay

    private var engine: AVAudioEngine?
    private var outputSourceNode: AVAudioSourceNode?
    private var inputSinkNode: AVAudioSinkNode?
    private var playbackFormat: AVAudioFormat?
    private let playbackQueueBuffer = DuplexAudioPlaybackQueue()
    private var playbackEpoch: UInt64 = 0
    private var playbackMeterTask: Task<Void, Never>?
    private var inputWatchdogTask: Task<Void, Never>?
    private let captureQueue = DispatchQueue(label: "cascade.fullduplex.capture", qos: .userInitiated)

    private var recognizer: SFSpeechRecognizer?
    private var recognitionRequest: SFSpeechAudioBufferRecognitionRequest?
    private var recognitionTask: SFSpeechRecognitionTask?
    private var latestPartialText = ""
    private var softPauseStartedAt: TimeInterval = 0
    private var softPauseTranscript = ""
    private var reactionJudgement: (text: String, score: Float)?
    private var isJudgingPartial = false
    /// The candidate has ended and its transcript is being finalized; that result decides, not the timeout.
    private var isEvaluatingSoftPause = false
    private var recognitionGeneration: UInt64 = 0
    private var pendingFinalContinuation: CheckedContinuation<String, Never>?

    private var vadRunner: NeuralVADRunner?
    private var neuralWarmupTask: Task<Void, Never>?
    private var smartTurnCheckTask: Task<Void, Never>?
    private var vapLoopTask: Task<Void, Never>?
    private(set) var isSileroVADActive = false
    private(set) var isSmartTurnActive = false
    private(set) var isVAPActive = false
    private(set) var lastSmartTurnSummary = "準備中..."
    private(set) var vadInitError = ""
    private(set) var vapInitError = ""
    private(set) var lastVAPResult: MaAIVAPResult?
    /// "v3 (cpu)" / "v3 (gpu)" for the speech.cpp stream, "v2 Core ML" for the fallback, "" when off.
    private(set) var vapBackend = ""
    /// Slowest v3 frame since the conversation started; a frame must stay well under 80 ms.
    private(set) var vapMaxFrameMs: Double = 0
    private var vapLastBackchannelUptime: TimeInterval = 0
    private var vapShiftFrames = 0
    private var vapAgreeFrames = 0
    /// Smart Turn judged the current pause complete and waits for VAP v3 to agree.
    private var smartTurnAwaitsVAP = false
    private(set) var softPauseResumedCount: Int = 0
    private var isSoftPauseVerifying = false
    private var softPauseCommitTask: Task<Void, Never>?
    private(set) var tuningParams = FullDuplexTuningParams()
    var tapCallbackCount: Int { tapProcessor.tapCallbackCountSnapshot }
    /// How the audio graph came up, so a silent loss of echo cancellation is visible in the status API.
    private(set) var audioStartLog: [String] = []
    /// Most recent barge-in candidates and how each one was resolved, oldest first.
    private(set) var bargeInLog: [String] = []
    var nearEndDiagnostics: NearEndDiagnostics { tapProcessor.nearEndDiagnosticsSnapshot }
    func debugTapeWAV() -> Data? { tapProcessor.debugTapeWAV() }

    /// How recent user turns were ended, for judging turn-taking from `/api/fullduplex/status`.
    private(set) var turnEndLog: [String] = []

    private func logTurnEnd(_ cause: String) {
        let vap = lastVAPResult.map { String(format: "pNowAI=%.2f", $0.pNowAI) } ?? "no VAP"
        turnEndLog.append("\(cause) \(vap)")
        if turnEndLog.count > 20 { turnEndLog.removeFirst() }
    }

    private func logBargeIn(_ outcome: String) {
        let waitedMs = softPauseStartedAt > 0 ? (ProcessInfo.processInfo.systemUptime - softPauseStartedAt) * 1000 : 0
        bargeInLog.append(String(format: "%@ after %.0fms heard=\"%@\" | %@", outcome, waitedMs, softPauseTranscript, lastBargeInEvent))
        if bargeInLog.count > 20 { bargeInLog.removeFirst() }
    }

    var lastBargeInEvent: String { tapProcessor.lastBargeInEventSnapshot }
    /// Possible interruptions the voice check delayed ("interrupted") or never let through ("missed").
    var blockedBargeInLog: [String] { tapProcessor.blockedBargeInSnapshot }
    var debugDiagnostics: (rmsDB: Float, sileroProb: Float, echoFloorDB: Float, userSpeechDB: Float, playbackEnvelopeDB: Float, isPlaybackActive: Bool) {
        let base = tapProcessor.debugDiagnosticsSnapshot
        let pb = playbackQueueBuffer.outputEnvelopeSnapshot()
        return (base.rmsDB, base.sileroProb, base.echoFloorDB, base.userSpeechDB, pb.envelopeDB, pb.isPlaying)
    }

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

    func updateTuning(_ params: FullDuplexTuningParams) {
        tuningParams = params
        tapProcessor.updateTuning(params)
    }

    func setAIBusy(_ busy: Bool) {
        if !busy {
            isSoftPauseVerifying = false
            softPauseCommitTask?.cancel()
            softPauseCommitTask = nil
            tapProcessor.setSoftPauseMode(false)
            playbackQueueBuffer.setSoftPaused(false)
        }
        tapProcessor.setAIBusy(busy)
    }

    var currentPlaybackEpoch: UInt64 { playbackEpoch }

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
        // The load announcements leave a playback session active. Voice processing should start from a clean one.
        try? session.setActive(false, options: .notifyOthersOnDeactivation)
        try session.setCategory(
            .playAndRecord,
            mode: .voiceChat,
            options: [.defaultToSpeaker, .allowBluetoothHFP]
        )
        try? session.setPreferredIOBufferDuration(0.01)
        try session.setActive(true, options: [])

        // Build and start the audio engine using the exact HaruAudio full-duplex graph
        // (AVAudioSourceNode continuous output render + AVAudioSinkNode direct input capture).
        let built: (engine: AVAudioEngine, source: AVAudioSourceNode, sink: AVAudioSinkNode, format: AVAudioFormat, vpActive: Bool)
        audioStartLog = []
        let useVoiceProcessing = !Self.voiceProcessingKnownBroken
        do {
            if !useVoiceProcessing { preferSessionEchoCancellation() }
            built = try buildAndStartEngine(enableVoiceProcessing: useVoiceProcessing, sensitivity: sensitivity, endOfTurnSilenceMs: endOfTurnSilenceMs)
            audioStartLog.append("start: voice_processing=\(built.vpActive)")
        } catch {
            audioStartLog.append("start: voice processing failed: \(error)")
            preferSessionEchoCancellation()
            built = try buildAndStartEngine(enableVoiceProcessing: false, sensitivity: sensitivity, endOfTurnSilenceMs: endOfTurnSilenceMs)
        }

        engine = built.engine
        outputSourceNode = built.source
        inputSinkNode = built.sink
        playbackFormat = built.format
        isVoiceProcessingActive = built.vpActive
        isRunning = true

        // Watchdog: if hardware VoiceProcessingIO still delivers 0 input callbacks after 1.2s,
        // automatically fall back to non-VP AVAudioEngine (keeps AVAudioSession .voiceChat AEC).
        startInputWatchdog(sensitivity: sensitivity, endOfTurnSilenceMs: endOfTurnSilenceMs)

        // Warm up Silero VAD (FluidAudio Core ML) & Smart Turn v3.2 (16.8MB Core ML) in background;
        // audio conversation starts immediately with adaptive RMS fallback and upgrades seamlessly once ready.
        startNeuralVADAndSmartTurnWarmup()
    }

    private func startInputWatchdog(sensitivity: BargeInSensitivity, endOfTurnSilenceMs: Double) {
        inputWatchdogTask?.cancel()
        inputWatchdogTask = Task { @MainActor [weak self] in
            // The first start after an install or while models load can be slow, so rebuild voice processing
            // once before giving up on it: without it the AI's voice reaches the microphone uncancelled.
            for (delayMs, useVoiceProcessing) in [(1200, true), (2000, false)] {
                try? await Task.sleep(for: .milliseconds(delayMs))
                guard !Task.isCancelled, let self, self.isRunning else { return }
                guard self.tapCallbackCount == 0, self.isVoiceProcessingActive else { return }
                if !useVoiceProcessing {
                    UserDefaults.standard.set(
                        ProcessInfo.processInfo.operatingSystemVersionString, forKey: Self.voiceProcessingBrokenKey
                    )
                }
                await self.rebuildEngine(voiceProcessing: useVoiceProcessing, sensitivity: sensitivity, endOfTurnSilenceMs: endOfTurnSilenceMs)
            }
        }
    }

    /// The iOS build on which voice processing delivered no microphone audio even after a rebuild. Trying it again
    /// at every start would cost the first 3 s of each conversation. An iOS update triggers a new attempt.
    private static let voiceProcessingBrokenKey = "fullDuplex.voiceProcessingBrokenOn"

    private static var voiceProcessingKnownBroken: Bool {
        UserDefaults.standard.string(forKey: voiceProcessingBrokenKey) == ProcessInfo.processInfo.operatingSystemVersionString
    }

    static func retryVoiceProcessing() {
        UserDefaults.standard.removeObject(forKey: voiceProcessingBrokenKey)
    }

    private func rebuildEngine(voiceProcessing: Bool, sensitivity: BargeInSensitivity, endOfTurnSilenceMs: Double) async {
        if let oldEngine = engine {
            oldEngine.stop()
            if let sink = inputSinkNode { oldEngine.detach(sink) }
            if let source = outputSourceNode { oldEngine.detach(source) }
        }
        // While the old engine still holds the microphone, a new one reports an input format of 0 Hz.
        engine = nil
        outputSourceNode = nil
        inputSinkNode = nil
        let session = AVAudioSession.sharedInstance()
        try? session.setActive(false)
        try? await Task.sleep(for: .milliseconds(150))
        guard !Task.isCancelled, isRunning else { return }
        if !voiceProcessing { preferSessionEchoCancellation() }
        do {
            try session.setActive(true)
        } catch {
            audioStartLog.append("session reactivation failed: \(error)")
        }
        do {
            let rebuilt = try buildAndStartEngine(
                enableVoiceProcessing: voiceProcessing,
                sensitivity: sensitivity,
                endOfTurnSilenceMs: endOfTurnSilenceMs
            )
            engine = rebuilt.engine
            outputSourceNode = rebuilt.source
            inputSinkNode = rebuilt.sink
            playbackFormat = rebuilt.format
            isVoiceProcessingActive = rebuilt.vpActive
            audioStartLog.append("no input callbacks; rebuilt: voice_processing=\(rebuilt.vpActive)")
        } catch {
            audioStartLog.append("no input callbacks; rebuild (voice_processing=\(voiceProcessing)) failed: \(error)")
        }
        // Rebuilding reconfigured the processor, which forgets models that had already loaded.
        tapProcessor.setNeuralVADAvailable(isSileroVADActive)
        tapProcessor.setSmartTurnAvailable(isSmartTurnActive)
        tapProcessor.setVAPFeedEnabled(vapBackend.hasPrefix("v3"))
    }

    /// Without the voice-processing unit iOS only cancels echo when the session asks for it (default mode, iOS 18.2+).
    private func preferSessionEchoCancellation() {
        let session = AVAudioSession.sharedInstance()
        do {
            try session.setCategory(.playAndRecord, mode: .default, options: [.defaultToSpeaker, .allowBluetoothHFP])
            guard #available(iOS 18.2, *), session.isEchoCancelledInputAvailable else {
                audioStartLog.append("session echo cancellation: unavailable")
                return
            }
            try session.setPrefersEchoCancelledInput(true)
            try session.setActive(true)
            audioStartLog.append("session echo cancellation: requested, enabled=\(session.isEchoCancelledInputEnabled)")
        } catch {
            audioStartLog.append("session echo cancellation failed: \(error)")
        }
    }

    private func startNeuralVADAndSmartTurnWarmup() {
        neuralWarmupTask?.cancel()
        isSileroVADActive = false
        isSmartTurnActive = false
        lastSmartTurnSummary = "Silero VAD / Smart Turn 準備中..."
        onTurnTelemetry?(lastSmartTurnSummary)
        onWarmupProgress?("全二重AIモデルを準備中", "Silero VAD (Core ML) をロード中...")

        neuralWarmupTask = Task { @MainActor [weak self] in
            defer {
                self?.onWarmupProgress?(nil, nil)
            }
            guard let self else { return }
            do {
                let manager = try await VadManager(config: VadConfig(defaultThreshold: 0.5, computeUnits: .cpuOnly))
                // CPU on purpose: on the Neural Engine this tiny model queues behind TTS exactly while the AI speaks.
                guard !Task.isCancelled, self.isRunning else { return }
                let processor = self.tapProcessor
                self.vadRunner?.stop()
                self.vadRunner = NeuralVADRunner(manager: manager) { processor.updateNeuralVAD(probability: $0) }
                let runner = self.vadRunner
                processor.setVADSink { runner?.submit($0) }
                self.isSileroVADActive = true
                self.vadInitError = ""
                self.tapProcessor.setNeuralVADAvailable(true)
            } catch {
                self.isSileroVADActive = false
                self.vadInitError = error.localizedDescription
                self.tapProcessor.setNeuralVADAvailable(false)
            }

            do {
                try await SmartTurnCoreMLEngine.shared.ensureLoaded { [weak self] status in
                    Task { @MainActor [weak self] in
                        guard let self, self.isRunning else { return }
                        self.lastSmartTurnSummary = status
                        self.onTurnTelemetry?(status)
                        self.onWarmupProgress?("全二重AIモデルを準備中", status)
                    }
                }
                guard !Task.isCancelled, self.isRunning else { return }
                self.isSmartTurnActive = true
                self.tapProcessor.setSmartTurnAvailable(true)
            } catch {
                self.isSmartTurnActive = false
                self.tapProcessor.setSmartTurnAvailable(false)
            }

            self.vapInitError = ""
            if MaAIVAPStreamEngine.isInstalled {
                self.onWarmupProgress?("全二重AIモデルを準備中", "MaAI VAP v3 をロード中...")
                await self.startVAPStream()
            }
            guard !Task.isCancelled, self.isRunning else { return }
            if !self.isVAPActive {
                // Keep turn prediction working with the older Core ML model until v3 is on the phone.
                do {
                    try await MaAIVAPCoreMLEngine.shared.ensureLoaded { [weak self] status in
                        Task { @MainActor [weak self] in
                            guard let self, self.isRunning else { return }
                            self.lastSmartTurnSummary = status
                            self.onTurnTelemetry?(status)
                            self.onWarmupProgress?("全二重AIモデルを準備中", status)
                        }
                    }
                    guard !Task.isCancelled, self.isRunning else { return }
                    self.isVAPActive = true
                    self.vapBackend = "v2 Core ML"
                    self.startVAPLoop()
                } catch {
                    self.isVAPActive = false
                    self.vapInitError = error.localizedDescription
                }
            }

            guard !Task.isCancelled, self.isRunning else { return }
            let vadTag = self.isSileroVADActive ? "Silero VAD" : "RMS VAD"
            let turnTag = self.isVAPActive ? "MaAI VAP 2ch" : (self.isSmartTurnActive ? "SmartTurn v3.2" : "無音タイマー")
            self.lastSmartTurnSummary = "\(vadTag) ・ \(turnTag)"
            self.onTurnTelemetry?(self.lastSmartTurnSummary)

            if !MaAIVAPStreamEngine.isInstalled {
                self.onWarmupProgress?(nil, nil)
                do {
                    try await MaAIVAPStreamEngine.shared.ensureDownloaded()
                    guard !Task.isCancelled, self.isRunning else { return }
                    await self.startVAPStream()
                } catch {
                    // Not an error for the conversation: the Core ML model keeps running.
                    guard !Task.isCancelled else { return }
                    self.vapInitError = "v3: \(error.localizedDescription)"
                }
            }
        }
    }

    /// Switches turn prediction to the stateful v3 stream. On failure whatever ran before keeps running.
    private func startVAPStream() async {
        do {
            let device = try await MaAIVAPStreamEngine.shared.begin()
            guard !Task.isCancelled, isRunning else { return }
            tapProcessor.setVAPFeedEnabled(true)
            isVAPActive = true
            vapBackend = "v3 (\(device))"
            vapInitError = ""
            startVAPStreamLoop()
        } catch {
            vapInitError = "v3: \(error.localizedDescription)"
        }
    }

    private func startVAPStreamLoop() {
        vapLoopTask?.cancel()
        vapShiftFrames = 0
        vapAgreeFrames = 0
        smartTurnAwaitsVAP = false
        vapMaxFrameMs = 0
        vapLoopTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(40))
                guard !Task.isCancelled, let self, self.isRunning, self.isVAPActive else { break }
                guard let feed = self.tapProcessor.drainVAPFeed() else { continue }
                do {
                    let results = try await MaAIVAPStreamEngine.shared.push(user: feed.user, ai: feed.ai)
                    guard !Task.isCancelled, self.isRunning else { break }
                    for (index, res) in results.enumerated() {
                        self.vapMaxFrameMs = max(self.vapMaxFrameMs, res.elapsedMs)
                        // Two frames in a row, so a single outlier does not end the user's turn.
                        let userQuiet = res.vadUser < 0.35
                        let isShift = userQuiet && res.pNowAI >= self.tuningParams.vapCommitThreshold
                        let agrees = userQuiet && res.pNowAI >= self.tuningParams.smartTurnMinVAP
                        self.vapShiftFrames = isShift ? self.vapShiftFrames + 1 : 0
                        self.vapAgreeFrames = agrees ? self.vapAgreeFrames + 1 : 0
                        if index == results.count - 1 {
                            await self.applyVAPResult(res, predictsShift: self.vapShiftFrames >= 2)
                        }
                    }
                } catch {
                    // The stream takes no more audio after an error; Smart Turn and the silence timer remain.
                    self.tapProcessor.setVAPFeedEnabled(false)
                    self.isVAPActive = false
                    self.vapBackend = ""
                    self.vapInitError = "v3: \(error.localizedDescription)"
                    break
                }
            }
        }
    }

    /// MaAI VAP's role: predictive end of turn and backchannel timing during the user's pauses.
    /// It never bypasses the barge-in detector.
    private func applyVAPResult(_ res: MaAIVAPResult, predictsShift: Bool) async {
        lastVAPResult = res
        tapProcessor.updateVAPSignal(vadUser: res.vadUser, pNowUser: res.pNowUser)
        onTurnTelemetry?(res.summary)

        let pause = tapProcessor.userPauseStateForVAP
        if !pause.isPaused { smartTurnAwaitsVAP = false }
        guard tuningParams.vapAssistEnabled, !isSoftPauseVerifying else { return }
        guard pause.isPaused, pause.speechActiveMs >= 350.0, pause.silenceMs >= 180.0 else { return }
        if predictsShift || (smartTurnAwaitsVAP && vapAgreeFrames >= 2) {
            let cause = predictsShift ? "vap" : "smart_turn+vap"
            smartTurnAwaitsVAP = false
            // The AI's turn now: commit immediately without waiting 850-1350ms.
            if let pcm = tapProcessor.commitTurnIfStillPaused() {
                logTurnEnd(String(format: "%@ silence=%.0fms", cause, pause.silenceMs))
                await handleDetectedSpeechEnd(capturedPCM16k: pcm)
            }
        } else if res.pNowUser >= 0.55 && res.vadUser < 0.35 && tapProcessor.isEligibleForBackchannel {
            let now = ProcessInfo.processInfo.systemUptime
            if now - vapLastBackchannelUptime >= 3.5 {
                vapLastBackchannelUptime = now
                onBackchannelWindow?()
            }
        }
    }

    private func startVAPLoop() {
        vapLoopTask?.cancel()
        vapLoopTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(200))
                guard !Task.isCancelled, let self, self.isRunning, self.isVAPActive else { break }
                let user5s = self.tapProcessor.snapshotUserRing5s16k()
                let ai5s = self.playbackQueueBuffer.snapshotAIRing5s16k()
                if let res = try? await MaAIVAPCoreMLEngine.shared.predict(userSamples16k: user5s, aiSamples16k: ai5s) {
                    guard !Task.isCancelled, self.isRunning else { break }
                    await self.applyVAPResult(
                        res,
                        predictsShift: res.pNowAI >= self.tuningParams.vapCommitThreshold && res.vadUser < 0.35
                    )
                }
            }
        }
    }

    private func buildAndStartEngine(
        enableVoiceProcessing: Bool,
        sensitivity: BargeInSensitivity,
        endOfTurnSilenceMs: Double
    ) throws -> (engine: AVAudioEngine, source: AVAudioSourceNode, sink: AVAudioSinkNode, format: AVAudioFormat, vpActive: Bool) {
        let audioEngine = AVAudioEngine()
        let inputNode = audioEngine.inputNode
        var vpActive = false

        if enableVoiceProcessing {
            do {
                try inputNode.setVoiceProcessingEnabled(true)
                vpActive = true
            } catch {
                audioStartLog.append("setVoiceProcessingEnabled failed: \(error)")
                vpActive = false
            }
        }

        let inputFormat = inputNode.outputFormat(forBus: 0)
        guard inputFormat.sampleRate > 0, inputFormat.channelCount > 0 else {
            throw ConversationError.message("マイク入力フォーマットを取得できません")
        }

        // Match HaruAudio's exact full-duplex pattern: attach a continuous AVAudioSourceNode
        // to mainMixerNode so VoiceProcessingIO's full-duplex I/O render cycle runs immediately,
        // pulling both playback (silence when idle) and microphone input every ~10ms.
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

        let playbackBuf = playbackQueueBuffer
        playbackBuf.clear()
        playbackBuf.setOutputSampleRate(resolvedRate)
        let sourceNode = AVAudioSourceNode(format: fixedPlaybackFormat) { silence, _, frameCount, audioBufferList in
            guard let buffer = UnsafeMutableAudioBufferListPointer(audioBufferList).first,
                  let dst = buffer.mData?.assumingMemoryBound(to: Float.self),
                  buffer.mNumberChannels == 1,
                  buffer.mDataByteSize >= frameCount * 4 else {
                return noErr
            }
            let isSilent = playbackBuf.render(into: dst, count: Int(frameCount))
            silence.pointee = ObjCBool(isSilent)
            return noErr
        }
        audioEngine.attach(sourceNode)
        audioEngine.connect(sourceNode, to: audioEngine.mainMixerNode, format: fixedPlaybackFormat)

        tapProcessor.setPlaybackQueue(playbackBuf)
        tapProcessor.configure(
            sensitivity: sensitivity,
            endOfTurnSilenceMs: endOfTurnSilenceMs,
            onCalibrationDone: { [weak self] in
                Task { @MainActor [weak self] in
                    self?.onCalibrationFinished?()
                }
            },
            onSpeechStart: { [weak self] in
                Task { @MainActor [weak self] in
                    self?.handleDetectedSpeechStart()
                }
            },
            onSpeechEnd: { [weak self] pcm16k in
                Task { @MainActor [weak self] in
                    self?.logTurnEnd("silence_timer")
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
            },
            onSmartTurnCheck: { [weak self] trailing8s in
                Task { @MainActor [weak self] in
                    self?.runSmartTurnCheck(samples16k: trailing8s)
                }
            }
        )

        let processor = tapProcessor
        let queue = captureQueue
        let captureSampleRate = inputFormat.sampleRate
        let sinkNode = AVAudioSinkNode { _, frameCount, audioBufferList in
            let count = Int(frameCount)
            guard count > 0 else { return noErr }
            let list = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: audioBufferList))
            var mono = [Float](repeating: 0, count: count)
            var totalChannels = 0
            for buf in list {
                let width = Int(buf.mNumberChannels)
                guard width > 0,
                      let data = buf.mData?.assumingMemoryBound(to: Float.self),
                      Int(buf.mDataByteSize) >= count * width * MemoryLayout<Float>.size else { continue }
                totalChannels += width
                for i in 0..<count {
                    for ch in 0..<width {
                        mono[i] += data[i * width + ch]
                    }
                }
            }
            guard totalChannels > 0 else { return noErr }
            if totalChannels > 1 {
                let scale = 1.0 / Float(totalChannels)
                for i in 0..<count { mono[i] *= scale }
            }
            queue.async {
                processor.processMonoFloat32(samples: mono, sampleRate: captureSampleRate)
            }
            return noErr
        }

        audioEngine.attach(sinkNode)
        audioEngine.connect(inputNode, to: sinkNode, format: inputFormat)

        audioEngine.prepare()
        do {
            try audioEngine.start()
        } catch {
            audioEngine.stop()
            throw error
        }
        return (audioEngine, sourceNode, sinkNode, fixedPlaybackFormat, vpActive)
    }

    func stop() {
        isRunning = false
        isVoiceProcessingActive = false
        isUsingAppleLiveASR = false
        isSileroVADActive = false
        isSmartTurnActive = false
        isVAPActive = false
        activeASRModeLabel = "停止中"
        inputWatchdogTask?.cancel()
        inputWatchdogTask = nil
        neuralWarmupTask?.cancel()
        neuralWarmupTask = nil
        vadRunner?.stop()
        vadRunner = nil
        smartTurnCheckTask?.cancel()
        smartTurnCheckTask = nil
        vapLoopTask?.cancel()
        vapLoopTask = nil
        vapBackend = ""
        softPauseCommitTask?.cancel()
        softPauseCommitTask = nil
        isSoftPauseVerifying = false
        softPauseResumedCount = 0
        playbackMeterTask?.cancel()
        playbackMeterTask = nil
        onWarmupProgress?(nil, nil)
        stopPlaybackImmediately()
        cancelRecognitionSession()

        if let engine {
            engine.stop()
            if let sink = inputSinkNode {
                engine.detach(sink)
            }
            if let src = outputSourceNode {
                engine.detach(src)
            }
        }
        engine = nil
        outputSourceNode = nil
        inputSinkNode = nil
        playbackFormat = nil
        recognizer = nil
        tapProcessor.reset()
        onOutputLevel?(0)

        let session = AVAudioSession.sharedInstance()
        if #available(iOS 18.2, *) { try? session.setPrefersEchoCancelledInput(false) }
        try? session.setActive(false, options: .notifyOthersOnDeactivation)
    }

    /// Immediately halts any playing TTS audio (<10ms) without stopping the audio engine or AEC,
    /// and bumps `playbackEpoch` so any late-arriving TTS chunk from a cancelled turn is dropped.
    func stopPlaybackImmediately() {
        playbackEpoch &+= 1
        playbackMeterTask?.cancel()
        playbackMeterTask = nil
        playbackQueueBuffer.clear()
        onOutputLevel?(0)
    }

    /// Plays a WAV chunk through the persistent VoiceProcessingIO AVAudioSourceNode so hardware AEC
    /// uses this playback stream as its echo-cancellation reference.
    func playWAVChunk(_ wavData: Data, emotion: SpeechEmotion = .neutral, expectedEpoch: UInt64? = nil) async throws {
        try Task.checkCancellation()
        let startEpoch = expectedEpoch ?? playbackEpoch
        if startEpoch != playbackEpoch {
            throw CancellationError()
        }
        guard isRunning,
              let engine,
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

        // Re-check cancellation and epoch right before enqueueing so barge-in never leaks a trailing chunk.
        try Task.checkCancellation()
        guard startEpoch == playbackEpoch, isRunning else {
            throw CancellationError()
        }

        let frameCount = Int(bufferToPlay.frameLength)
        guard frameCount > 0, let ch = bufferToPlay.floatChannelData?[0] else { return }
        let samples = Array(UnsafeBufferPointer(start: ch, count: frameCount))

        let signal = DuplexPlaybackSignal()
        playbackQueueBuffer.enqueue(samples: samples, completion: signal)

        let envelope = Self.computeEnvelope50ms(buffer: bufferToPlay)
        playbackMeterTask?.cancel()
        playbackMeterTask = Task { @MainActor [weak self] in
            for level in envelope {
                guard !Task.isCancelled, let self, self.isRunning else { break }
                self.onOutputLevel?(level)
                try? await Task.sleep(for: .milliseconds(50))
            }
        }

        defer {
            playbackMeterTask?.cancel()
            playbackMeterTask = nil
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

    /// Plays a short cached backchannel clip softly without interrupting ASR or claiming the turn.
    func playBackchannelWAV(_ wavData: Data, gain: Float = 0.72) {
        // Never overlap a backchannel onto AI's own TTS response.
        guard isRunning, !tapProcessor.isAIBusySnapshot, let targetFormat = playbackFormat else { return }
        guard let decoded = Self.decodeWAVToFloat32Buffer(wavData) else { return }
        let bufferToPlay: AVAudioPCMBuffer
        if abs(decoded.format.sampleRate - targetFormat.sampleRate) < 1.0 &&
            decoded.format.channelCount == targetFormat.channelCount {
            bufferToPlay = decoded
        } else if let converted = Self.convert(buffer: decoded, to: targetFormat) {
            bufferToPlay = converted
        } else {
            return
        }
        let frameCount = Int(bufferToPlay.frameLength)
        guard frameCount > 0, let ch = bufferToPlay.floatChannelData?[0] else { return }
        var samples = Array(UnsafeBufferPointer(start: ch, count: frameCount))
        if gain < 0.99 {
            for i in 0..<samples.count {
                samples[i] *= gain
            }
        }
        let signal = DuplexPlaybackSignal()
        playbackQueueBuffer.enqueue(samples: samples, completion: signal)
    }

    /// Manually commits the current utterance (useful in noisy environments).
    func commitCurrentUtteranceNow() {
        guard isRunning else { return }
        let pcm = tapProcessor.forceEndSpeechAndExtractPCM()
        Task { @MainActor [weak self] in
            await self?.handleDetectedSpeechEnd(capturedPCM16k: pcm)
        }
    }

    private func runSmartTurnCheck(samples16k: [Float]) {
        guard isRunning, isSmartTurnActive else { return }
        smartTurnCheckTask?.cancel()
        smartTurnCheckTask = Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                let res = try await SmartTurnCoreMLEngine.shared.predictCompletion(samples16k: samples16k)
                guard !Task.isCancelled, self.isRunning else { return }
                let completeThresh = self.tuningParams.smartTurnCompleteThreshold
                let bcMaxProb = self.tuningParams.backchannelMaxTurnProb
                let vadTag = self.isSileroVADActive ? "Silero VAD" : "RMS VAD"
                let verdict = res.probability >= completeThresh ? "完了" : "継続"
                let summary = String(format: "%@ ・ SmartTurn %@ (p=%.2f, %.1fms)", vadTag, verdict, res.probability, res.elapsedMs)
                self.lastSmartTurnSummary = summary
                self.onTurnTelemetry?(summary)
                let needsVAP = self.vapBackend.hasPrefix("v3") && self.tuningParams.vapAssistEnabled
                    && self.tuningParams.smartTurnMinVAP > 0
                if res.probability >= completeThresh, needsVAP, self.vapAgreeFrames < 2 {
                    // On a two-speaker recording, 24 of 71 mid-turn pauses were cut when either model could end the
                    // turn, and 13 when Smart Turn needed VAP to agree. The silence timer still ends the turn.
                    self.smartTurnAwaitsVAP = true
                } else if res.probability >= completeThresh {
                    if let pcm = self.tapProcessor.commitTurnIfStillPaused() {
                        self.logTurnEnd("smart_turn")
                        await self.handleDetectedSpeechEnd(capturedPCM16k: pcm)
                    }
                } else if res.probability < bcMaxProb && self.tapProcessor.isEligibleForBackchannel {
                    // User paused mid-thought after speaking >= minSpeechMs: ideal natural backchannel window!
                    self.onBackchannelWindow?()
                }
            } catch {
                // Fallback gracefully to silence timer.
            }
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
        // Reach back to where the interruption actually began; a fixed window clips the first syllable
        // whenever detection took longer than the window.
        let bargeInPreRoll = max(tuningParams.bargeInPreRollMs, tapProcessor.bargeInOnsetMsSnapshot + 120)
        if tuningParams.softPauseEnabled {
            // Also between phrases and while thinking, when nothing is queued: a "うん" there used to
            // abort the whole reply. Audio that arrives meanwhile waits in the paused queue.
            // Phase 2 Soft-Pause: mute playback in <10ms WITHOUT discarding the queue yet.
            // If the candidate turns out to be a short backchannel ("うん", "なるほど"), cough/noise,
            // or high-similarity AI voiceprint echo, we seamlessly resume AI speech.
            isSoftPauseVerifying = true
            softPauseStartedAt = ProcessInfo.processInfo.systemUptime
            softPauseTranscript = ""
            reactionJudgement = nil
            isEvaluatingSoftPause = false
            tapProcessor.setSoftPauseMode(true)
            playbackQueueBuffer.setSoftPaused(true)
            if isUsingAppleLiveASR {
                startFreshRecognitionSession(flushPreRoll: true, maxPreRollMs: bargeInPreRoll)
            } else {
                tapProcessor.beginUtteranceFromPreRoll(maxPreRollMs: bargeInPreRoll)
            }
            softPauseCommitTask?.cancel()
            softPauseCommitTask = Task { @MainActor [weak self] in
                try? await Task.sleep(for: .milliseconds(1400))
                guard let self else { return }
                // "そうなんですね" plus 350 ms of silence plus final recognition takes longer than 1400 ms.
                // Give it up to 1 s more while all that was heard so far is a reaction.
                let deadline = ProcessInfo.processInfo.systemUptime + 1.0
                while !Task.isCancelled, self.isSoftPauseVerifying, !self.isEvaluatingSoftPause,
                      self.soundsLikeReaction(self.latestPartialText),
                      ProcessInfo.processInfo.systemUptime < deadline {
                    try? await Task.sleep(for: .milliseconds(50))
                }
                guard !Task.isCancelled, self.isRunning, self.isSoftPauseVerifying, !self.isEvaluatingSoftPause else { return }
                // A noise or a breath must not end the AI's reply: both recognizers have to agree that nobody spoke.
                if self.latestPartialText.isEmpty,
                   let second = await self.transcribeAgain?(self.tapProcessor.utterancePCMSnapshot), second.isEmpty {
                    guard !Task.isCancelled, self.isRunning, self.isSoftPauseVerifying, !self.isEvaluatingSoftPause,
                          self.latestPartialText.isEmpty else { return }
                    self.resumeFromSoftPause(reason: "no_words")
                    return
                }
                guard !Task.isCancelled, self.isRunning, self.isSoftPauseVerifying, !self.isEvaluatingSoftPause else { return }
                // Sustained speech without finishing: commit as a real user barge-in.
                self.softPauseTranscript = self.latestPartialText
                self.commitSoftPauseAsRealBargeIn()
            }
            return
        }

        logBargeIn("immediate")
        stopPlaybackImmediately()
        if isUsingAppleLiveASR {
            // Re-arm ASR with trimmed pre-roll audio so pure AI-only echo preceding user onset is dropped
            // while preserving the very first syllables of the user's interruption.
            startFreshRecognitionSession(flushPreRoll: true, maxPreRollMs: bargeInPreRoll)
        } else {
            tapProcessor.beginUtteranceFromPreRoll(maxPreRollMs: bargeInPreRoll)
        }
        onBargeInDetected?()
    }

    private func soundsLikeReaction(_ text: String) -> Bool {
        if AIVoiceprintGuard.isShortBackchannel(text) { return true }
        guard let judged = reactionJudgement else { return false }
        return judged.text == text && judged.score >= tuningParams.reactionMinScore
    }

    /// While the user still speaks: stop for good as soon as the words ask for something. In tests on partial
    /// transcripts no reaction fell below 0, and most requests did before they were finished.
    private func judgePartialDuringSoftPause() {
        guard let judgeReaction, latestPartialText.count <= Self.longestReaction else {
            commitSoftPauseAsRealBargeIn()
            return
        }
        guard !isJudgingPartial else { return }
        isJudgingPartial = true
        let text = latestPartialText
        let pause = softPauseStartedAt
        Task { @MainActor [weak self] in
            let score = await judgeReaction(text)
            guard let self else { return }
            self.isJudgingPartial = false
            // Once the utterance has ended, its final transcript decides.
            guard self.isRunning, self.isSoftPauseVerifying, !self.isEvaluatingSoftPause,
                  self.softPauseStartedAt == pause else { return }
            guard let score, score >= 0 else {
                self.softPauseTranscript = text
                self.commitSoftPauseAsRealBargeIn()
                return
            }
            self.reactionJudgement = (text, score)
            if self.latestPartialText != text, self.latestPartialText.count >= 5,
               !AIVoiceprintGuard.isShortBackchannel(self.latestPartialText) {
                self.judgePartialDuringSoftPause()
            }
        }
    }

    private static let longestReaction = 30

    /// Why the AI may talk on although the words are not in the list of common reactions; nil: the user wants the turn.
    private func reactionReason(for text: String) async -> String? {
        guard let judgeReaction, !text.isEmpty, text.count <= Self.longestReaction else { return nil }
        let judged: Float?
        if let known = reactionJudgement, known.text == text { judged = known.score } else { judged = await judgeReaction(text) }
        guard let score = judged, score >= tuningParams.reactionMinScore else { return nil }
        let userTurn = vapBackend.hasPrefix("v3") ? (lastVAPResult?.pNowUser ?? 0) : 0
        guard userTurn < tuningParams.reactionMaxVAPUser else {
            softPauseTranscript += String(format: " [VAP: user turn, llm=%.1f vap=%.2f]", score, userTurn)
            return nil
        }
        return String(format: "reaction(llm=%.1f vap=%.2f)", score, userTurn)
    }

    private func commitSoftPauseAsRealBargeIn() {
        guard isSoftPauseVerifying else { return }
        logBargeIn("committed")
        isSoftPauseVerifying = false
        tapProcessor.setSoftPauseMode(false)
        softPauseCommitTask?.cancel()
        softPauseCommitTask = nil
        playbackQueueBuffer.setSoftPaused(false)
        stopPlaybackImmediately()
        onBargeInDetected?()
    }

    private func resumeFromSoftPause(reason: String) {
        isSoftPauseVerifying = false
        tapProcessor.setSoftPauseMode(false)
        softPauseCommitTask?.cancel()
        softPauseCommitTask = nil
        softPauseResumedCount += 1
        logBargeIn("resumed:\(reason)")
        if reason == "empty_noise" || reason.hasPrefix("ai_voiceprint_echo") {
            tapProcessor.learnFromFalseAlarm()
        }
        cancelRecognitionSession()
        tapProcessor.setAIBusy(true)
        playbackQueueBuffer.resumeRewinding()
        onSoftPauseResumed?(reason)
    }

    private func handleDetectedSpeechEnd(capturedPCM16k: Data) async {
        guard isRunning else { return }
        isEvaluatingSoftPause = isSoftPauseVerifying
        defer { isEvaluatingSoftPause = false }

        if isUsingAppleLiveASR {
            // Always signal endAudio and wait for SFSpeechRecognizer's `isFinal` rescoring
            // (up to 420ms, matching standard ConversationSpeech accuracy) rather than cutting off
            // on the first partial hypothesis.
            recognitionRequest?.endAudio()
            let text = await waitForFinalRecognition(timeoutMs: 420)
            var finalText = text.trimmingCharacters(in: .whitespacesAndNewlines)
            latestPartialText = ""
            cancelRecognitionSession()

            if isSoftPauseVerifying, finalText.isEmpty, let second = await transcribeAgain?(capturedPCM16k) {
                guard isRunning else { return }
                if second.isEmpty, isSoftPauseVerifying {
                    resumeFromSoftPause(reason: "no_words")
                    return
                }
                finalText = second
            }
            if isSoftPauseVerifying {
                softPauseTranscript = finalText
                let diag = tapProcessor.debugDiagnosticsSnapshot
                let eval = AIVoiceprintGuard.shared.evaluateSoftPauseCandidate(
                    transcript: finalText,
                    pcm16kInt16: capturedPCM16k,
                    speechContinuedAfterPause: tapProcessor.speechContinuedAfterPause,
                    peakRMSDB: tapProcessor.utterancePeakDBSnapshot,
                    userRefDB: diag.userSpeechDB,
                    voiceprintThreshold: tuningParams.voiceprintRejectThreshold
                )
                if eval.shouldResumeAI {
                    resumeFromSoftPause(reason: eval.reason)
                    return
                }
                let reaction = await reactionReason(for: finalText)
                guard isRunning else { return }
                if let reaction, isSoftPauseVerifying {
                    resumeFromSoftPause(reason: reaction)
                    return
                }
                commitSoftPauseAsRealBargeIn()
            }

            if !finalText.isEmpty {
                onUserUtteranceReady?(.text(finalText, pcm16k: capturedPCM16k))
                return
            }
            // If Apple Live ASR returned empty despite real audio (>200ms), fall back to PCM recognition.
            if capturedPCM16k.count >= 6_400 {
                onUserUtteranceReady?(.pcm16k(capturedPCM16k))
                return
            }
            tapProcessor.markSpeechIdle()
            resetSileroStateIfNeeded()
            onUserSpeechDiscarded?()
        } else {
            if isSoftPauseVerifying {
                let diag = tapProcessor.debugDiagnosticsSnapshot
                let eval = AIVoiceprintGuard.shared.evaluateSoftPauseCandidate(
                    transcript: "",
                    pcm16kInt16: capturedPCM16k,
                    speechContinuedAfterPause: tapProcessor.speechContinuedAfterPause,
                    peakRMSDB: tapProcessor.utterancePeakDBSnapshot,
                    userRefDB: diag.userSpeechDB,
                    voiceprintThreshold: tuningParams.voiceprintRejectThreshold
                )
                if eval.shouldResumeAI {
                    resumeFromSoftPause(reason: eval.reason)
                    return
                }
                commitSoftPauseAsRealBargeIn()
            }
            // Local ASR mode (WhisperKit / FluidAudio): require at least ~200ms of audio.
            guard capturedPCM16k.count >= 6_400 else {
                tapProcessor.markSpeechIdle()
                resetSileroStateIfNeeded()
                onUserSpeechDiscarded?()
                return
            }
            onUserUtteranceReady?(.pcm16k(capturedPCM16k))
        }
    }

    /// Resets Silero VAD's internal RNN hidden state between turns to prevent long-session drift.
    func resetSileroStateIfNeeded() {
        vadRunner?.resetState()
    }

    private func waitForFinalRecognition(timeoutMs: Int) async -> String {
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

    private func startFreshRecognitionSession(flushPreRoll: Bool, maxPreRollMs: Double? = nil) {
        cancelRecognitionSession()
        guard isRunning, let recognizer else { return }

        let request = SFSpeechAudioBufferRecognitionRequest()
        request.requiresOnDeviceRecognition = true
        request.shouldReportPartialResults = true
        request.taskHint = .dictation
        if #available(iOS 16.0, *) {
            request.addsPunctuation = true
        }
        request.contextualStrings = recognitionHints?() ?? []

        recognitionGeneration &+= 1
        let generation = recognitionGeneration
        recognitionRequest = request
        latestPartialText = ""

        tapProcessor.setRecognitionRequest(request, flushPreRoll: flushPreRoll, maxPreRollMs: maxPreRollMs)

        recognitionTask = recognizer.recognitionTask(with: request) { [weak self] result, error in
            Task { @MainActor [weak self] in
                guard let self, self.isRunning, self.recognitionGeneration == generation else { return }
                if let result {
                    let text = result.bestTranscription.formattedString
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                    if !text.isEmpty {
                        self.latestPartialText = text
                        if self.isSoftPauseVerifying && text.count >= 5 && !AIVoiceprintGuard.isShortBackchannel(text) {
                            self.judgePartialDuringSoftPause()
                        }
                        self.onPartialTranscript?(text)
                    }
                    if result.isFinal {
                        let candidates = result.transcriptions.prefix(4).map(\.formattedString)
                        self.recognitionLog.append(candidates.joined(separator: " | "))
                        if self.recognitionLog.count > 20 { self.recognitionLog.removeFirst() }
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

    private static func computeEnvelope50ms(buffer: AVAudioPCMBuffer) -> [Float] {
        let frameLength = Int(buffer.frameLength)
        guard frameLength > 0, let ch = buffer.floatChannelData?[0] else { return [] }
        let step = max(1, Int(buffer.format.sampleRate * 0.05))
        var out: [Float] = []
        out.reserveCapacity(frameLength / step + 1)
        var i = 0
        while i < frameLength {
            let end = min(frameLength, i + step)
            var sum: Float = 0
            for j in i..<end {
                let s = ch[j]
                sum += s * s
            }
            let rms = sqrtf(sum / Float(max(1, end - i)))
            let db: Float = rms > 1e-6 ? 20.0 * log10f(rms) : -120.0
            out.append(max(0, min(1, (db + 54.0) / 46.0)))
            i = end
        }
        return out
    }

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
    private var tuning = FullDuplexTuningParams()

    private var isAIBusy = false
    private var isSoftPauseMode = false
    private var isUserSpeaking = false
    private var noiseFloorDB: Float = -55.0
    private var aiEchoFloorDB: Float = -58.0
    private var userSpeechRefDB: Float = -44.0
    private var hasLearnedUserSpeech = false
    private var latestRMSDB: Float = -65.0
    private var calibrationRemainingMs: Double = 200.0
    private var calibrationSamples = 0
    private var calibrationSumDB: Float = 0
    private var speechOnsetMs: Double = 0
    private var speechActiveMs: Double = 0
    private var silenceDurationMs: Double = 0
    private var bargeInHoldAccumMs: Double = 0
    private var aiBusyElapsedMs: Double = 0
    private var playbackActiveElapsedMs: Double = 0
    private var wasPlaybackActive = false
    private weak var playbackQueue: DuplexAudioPlaybackQueue?
    private let aiPlaybackEchoGuardMs: Double = 400.0
    private var lastLevelReportTime: TimeInterval = 0
    private var tapCallbackCount: Int = 0
    private var lastBargeInEvent: String = ""
    /// Sound the echo model could not explain while the AI spoke, but that the voice check held back.
    private var blockedMs: Double = 0
    private var blockedPeakProb: Float = 0
    private var blockedPeakDB: Float = -120
    private var blockedLog: [String] = []
    var blockedBargeInSnapshot: [String] {
        lock.lock()
        defer { lock.unlock() }
        return blockedLog
    }

    private func finishBlockedBargeInLocked(_ outcome: String) {
        if blockedMs >= 150 {
            blockedLog.append(String(
                format: "%@ held %.0fms silero_max=%.2f rms_max=%.1fdB user_ref=%.1fdB",
                outcome, blockedMs, blockedPeakProb, blockedPeakDB, userSpeechRefDB
            ))
            if blockedLog.count > 20 { blockedLog.removeFirst() }
        }
        blockedMs = 0
        blockedPeakProb = 0
        blockedPeakDB = -120
    }

    var lastBargeInEventSnapshot: String {
        lock.lock()
        defer { lock.unlock() }
        return lastBargeInEvent
    }

    var tapCallbackCountSnapshot: Int {
        lock.lock()
        defer { lock.unlock() }
        return tapCallbackCount
    }

    var isEligibleForBackchannel: Bool {
        lock.lock()
        defer { lock.unlock() }
        return isUserSpeaking && !isAIBusy && speechActiveMs >= tuning.backchannelMinSpeechMs
    }

    var userPauseStateForVAP: (isPaused: Bool, silenceMs: Double, speechActiveMs: Double) {
        lock.lock()
        defer { lock.unlock() }
        let paused = isUserSpeaking && !isAIBusy && silenceDurationMs > 0
        return (paused, silenceDurationMs, speechActiveMs)
    }

    var debugDiagnosticsSnapshot: (rmsDB: Float, sileroProb: Float, echoFloorDB: Float, userSpeechDB: Float) {
        lock.lock()
        defer { lock.unlock() }
        return (latestRMSDB, latestNeuralSpeechProb, aiEchoFloorDB, userSpeechRefDB)
    }

    // Neural VAD (Silero via FluidAudio), MaAI VAP 2ch & Smart Turn v3.2 state
    private var neuralVADAvailable = false
    private var latestNeuralSpeechProb: Float = 0
    private var recentNeuralProbs: [Float] = []
    private var detector = NearEndSpeechDetector()
    private var echoCanceller = LinearEchoCanceller()
    private var bargeInOnsetMs: Double = 0
    private var utterancePeakDB: Float = -120
    private var softPauseStartedUptime: TimeInterval = 0
    private var softPauseMaxProb: Float = 0
    private var resamplePhase: Double = 0
    private var resampleSum: Float = 0
    private var resampleCount: Float = 0
    private var resampleLast: Float = 0
    private var tapeMic: [Float] = []
    private var tapeRef: [Float] = []
    private static let tapeCapacity = 30 * 16_000

    var bargeInOnsetMsSnapshot: Double {
        lock.lock()
        defer { lock.unlock() }
        return bargeInOnsetMs
    }

    var utterancePeakDBSnapshot: Float {
        lock.lock()
        defer { lock.unlock() }
        return utterancePeakDB
    }

    /// Whether speech was still heard once the AI had been silenced. Without a neural VAD nobody can say, so assume yes.
    var speechContinuedAfterPause: Bool {
        lock.lock()
        defer { lock.unlock() }
        return !neuralVADAvailable || softPauseMaxProb >= 0.5
    }

    var nearEndDiagnosticsSnapshot: NearEndDiagnostics {
        lock.lock()
        defer { lock.unlock() }
        return NearEndDiagnostics(
            evidenceMs: detector.evidenceMs, score: detector.score, meanLeakDB: detector.meanLeakDB,
            converged: detector.isConverged, falseAlarmCount: detector.falseAlarmCount,
            neuralVADInUse: neuralVADAvailable, linearAECReductionDB: echoCanceller.reductionDB
        )
    }

    func learnFromFalseAlarm() {
        lock.lock()
        detector.learnFromFalseAlarm()
        lock.unlock()
    }

    func setVADSink(_ sink: @escaping @Sendable ([Float]) -> Void) {
        lock.lock()
        vadSink = sink
        lock.unlock()
    }

    /// Stereo 16 kHz WAV: left = microphone after hardware AEC, right = rendered playback.
    func debugTapeWAV() -> Data? {
        lock.lock()
        let mic = tapeMic, ref = tapeRef
        lock.unlock()
        let count = min(mic.count, ref.count)
        guard count > 0 else { return nil }
        var pcm = Data(capacity: count * 4)
        let micStart = mic.count - count, refStart = ref.count - count
        for i in 0..<count {
            for sample in [mic[micStart + i], ref[refStart + i]] {
                let value = Int16(max(-1, min(1, sample)) * 32767)
                withUnsafeBytes(of: value.littleEndian) { pcm.append(contentsOf: $0) }
            }
        }
        var wav = Data()
        func append32(_ value: Int) { withUnsafeBytes(of: UInt32(value).littleEndian) { wav.append(contentsOf: $0) } }
        func append16(_ value: Int) { withUnsafeBytes(of: UInt16(value).littleEndian) { wav.append(contentsOf: $0) } }
        wav.append(contentsOf: "RIFF".utf8)
        append32(36 + pcm.count)
        wav.append(contentsOf: "WAVEfmt ".utf8)
        append32(16)
        append16(1)
        append16(2)
        append32(16_000)
        append32(64_000)
        append16(4)
        append16(16)
        wav.append(contentsOf: "data".utf8)
        append32(pcm.count)
        wav.append(pcm)
        return wav
    }
    private var latestVAPVadUser: Float = 0
    private var vapFeedEnabled = false
    private var vapFeedUser: [Float] = []
    private var vapFeedAI: [Float] = []
    private static let vapFeedCapacity = 16_000 // drop the oldest audio if prediction stalls for 1 s
    private var latestVAPPNowUser: Float = 0
    private var smartTurnAvailable = false
    private var smartTurnTriggeredForPause = false
    private var vadAccumulator16k: [Float] = []
    private var ringBuffer8s16k: [Float] = [] // Trailing 8s (128,000 samples) for Smart Turn v3.2

    private var preRollBuffers: [AVAudioPCMBuffer] = []
    private var preRollDurationMs: Double = 0
    private let maxPreRollMs: Double = 800.0
    private let normalPreRollMs: Double = 450.0

    // Accumulated 16 kHz mono Int16 PCM for the current utterance (max ~30s = 960 KB).
    private var utterancePCM16k = Data()
    private let maxUtterancePCMBytes = 960_000

    private var recognitionRequest: SFSpeechAudioBufferRecognitionRequest?

    private var onCalibrationDone: (@Sendable () -> Void)?
    private var onSpeechStart: (@Sendable () -> Void)?
    private var onSpeechEnd: (@Sendable (Data) -> Void)?
    private var onBargeIn: (@Sendable () -> Void)?
    private var onLevel: (@Sendable (Float, Float) -> Void)?
    private var vadSink: (@Sendable ([Float]) -> Void)?
    private var onSmartTurnCheck: (@Sendable ([Float]) -> Void)?

    var isAIBusySnapshot: Bool {
        lock.lock()
        defer { lock.unlock() }
        return isAIBusy
    }

    func configure(
        sensitivity: BargeInSensitivity,
        endOfTurnSilenceMs: Double,
        onCalibrationDone: @escaping @Sendable () -> Void,
        onSpeechStart: @escaping @Sendable () -> Void,
        onSpeechEnd: @escaping @Sendable (Data) -> Void,
        onBargeIn: @escaping @Sendable () -> Void,
        onLevel: @escaping @Sendable (Float, Float) -> Void,
        onSmartTurnCheck: @escaping @Sendable ([Float]) -> Void
    ) {
        lock.lock()
        defer { lock.unlock() }
        self.sensitivity = sensitivity
        self.endOfTurnSilenceMs = max(300, min(2500, endOfTurnSilenceMs))
        self.onCalibrationDone = onCalibrationDone
        self.onSpeechStart = onSpeechStart
        self.onSpeechEnd = onSpeechEnd
        self.onBargeIn = onBargeIn
        self.onLevel = onLevel
        self.onSmartTurnCheck = onSmartTurnCheck
        self.isAIBusy = false
        self.isSoftPauseMode = false
        self.isUserSpeaking = false
        self.noiseFloorDB = -55.0
        self.aiEchoFloorDB = -58.0
        self.userSpeechRefDB = -44.0
        self.hasLearnedUserSpeech = false
        self.latestRMSDB = -65.0
        self.calibrationRemainingMs = 200.0
        self.calibrationSamples = 0
        self.calibrationSumDB = 0
        self.speechOnsetMs = 0
        self.speechActiveMs = 0
        self.silenceDurationMs = 0
        self.bargeInHoldAccumMs = 0
        self.tapCallbackCount = 0
        self.neuralVADAvailable = false
        self.latestNeuralSpeechProb = 0
        self.recentNeuralProbs.removeAll()
        self.detector = NearEndSpeechDetector()
        self.echoCanceller = LinearEchoCanceller()
        self.bargeInOnsetMs = 0
        self.lastBargeInEvent = ""
        self.tapeMic.removeAll()
        self.tapeRef.removeAll()
        self.vapFeedEnabled = false
        self.vapFeedUser.removeAll()
        self.vapFeedAI.removeAll()
        self.smartTurnAvailable = false
        self.smartTurnTriggeredForPause = false
        self.vadAccumulator16k.removeAll(keepingCapacity: false)
        self.ringBuffer8s16k.removeAll(keepingCapacity: false)
        self.preRollBuffers.removeAll()
        self.preRollDurationMs = 0
        self.utterancePCM16k.removeAll(keepingCapacity: false)
    }

    func setNeuralVADAvailable(_ available: Bool) {
        lock.lock()
        neuralVADAvailable = available
        if !available { latestNeuralSpeechProb = 0 }
        lock.unlock()
    }

    func updateNeuralVAD(probability: Float) {
        lock.lock()
        latestNeuralSpeechProb = probability
        recentNeuralProbs.append(probability)
        if recentNeuralProbs.count > 3 { recentNeuralProbs.removeFirst() }
        // Each result covers the trailing 256 ms; skip those still dominated by audio from before the pause.
        if isSoftPauseMode && ProcessInfo.processInfo.systemUptime - softPauseStartedUptime >= 0.2 {
            softPauseMaxProb = max(softPauseMaxProb, probability)
        }
        lock.unlock()
    }

    func updateVAPSignal(vadUser: Float, pNowUser: Float) {
        lock.lock()
        latestVAPVadUser = vadUser
        latestVAPPNowUser = pNowUser
        lock.unlock()
    }

    func setVAPFeedEnabled(_ enabled: Bool) {
        lock.lock()
        vapFeedEnabled = enabled
        vapFeedUser.removeAll()
        vapFeedAI.removeAll()
        lock.unlock()
    }

    /// Whole 80 ms frames of both speakers captured since the last call, or nil before the next one is complete.
    func drainVAPFeed() -> (user: [Float], ai: [Float])? {
        lock.lock()
        defer { lock.unlock() }
        let frame = MaAIVAPStream.frameSamples
        let count = vapFeedUser.count / frame * frame
        guard count > 0 else { return nil }
        let out = (user: Array(vapFeedUser.prefix(count)), ai: Array(vapFeedAI.prefix(count)))
        vapFeedUser.removeFirst(count)
        vapFeedAI.removeFirst(count)
        return out
    }

    func snapshotUserRing5s16k() -> [Float] {
        lock.lock()
        let n = MaAIVAPCoreMLEngine.windowSamples
        let out: [Float]
        if ringBuffer8s16k.count >= n {
            out = Array(ringBuffer8s16k.suffix(n))
        } else {
            out = ringBuffer8s16k
        }
        lock.unlock()
        return out
    }

    func setSmartTurnAvailable(_ available: Bool) {
        lock.lock()
        smartTurnAvailable = available
        lock.unlock()
    }

    /// What the user has said so far in the current utterance.
    var utterancePCMSnapshot: Data {
        lock.lock()
        defer { lock.unlock() }
        return utterancePCM16k
    }

    /// Called when Smart Turn v3.2 predicts turn completion during a pause; commits immediately if user hasn't resumed.
    func commitTurnIfStillPaused() -> Data? {
        lock.lock()
        defer { lock.unlock() }
        guard isUserSpeaking && silenceDurationMs >= 200.0 else { return nil }
        isUserSpeaking = false
        silenceDurationMs = 0
        speechActiveMs = 0
        smartTurnTriggeredForPause = false
        let pcm = utterancePCM16k
        utterancePCM16k.removeAll(keepingCapacity: true)
        return pcm
    }

    func reset() {
        lock.lock()
        defer { lock.unlock() }
        recognitionRequest = nil
        preRollBuffers.removeAll()
        preRollDurationMs = 0
        utterancePCM16k.removeAll(keepingCapacity: false)
        isAIBusy = false
        isSoftPauseMode = false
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

    func updateTuning(_ params: FullDuplexTuningParams) {
        lock.lock()
        self.tuning = params
        lock.unlock()
    }

    func setSoftPauseMode(_ active: Bool) {
        lock.lock()
        self.isSoftPauseMode = active
        if active {
            softPauseStartedUptime = ProcessInfo.processInfo.systemUptime
            softPauseMaxProb = 0
        }
        lock.unlock()
    }

    func setPlaybackQueue(_ queue: DuplexAudioPlaybackQueue) {
        lock.lock()
        self.playbackQueue = queue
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
            self.aiBusyElapsedMs = 0
            self.detector.resetEvidence()
            self.playbackActiveElapsedMs = 0
            self.wasPlaybackActive = false
            // Reset AI echo floor to current ambient noise floor so energy-based barge-in adapts quickly.
            self.aiEchoFloorDB = self.noiseFloorDB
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

    private func slicePreRollLocked(maxMs: Double?) -> [AVAudioPCMBuffer] {
        let maxMs = maxMs ?? normalPreRollMs
        var accMs: Double = 0
        var selected: [AVAudioPCMBuffer] = []
        for buf in preRollBuffers.reversed() {
            selected.append(buf)
            accMs += (Double(buf.frameLength) / max(8_000.0, buf.format.sampleRate)) * 1000.0
            if accMs >= maxMs { break }
        }
        return selected.reversed()
    }

    func beginUtteranceFromPreRoll(maxPreRollMs: Double? = nil) {
        lock.lock()
        self.isAIBusy = false
        self.isUserSpeaking = true
        self.silenceDurationMs = 0
        self.speechOnsetMs = 0
        self.bargeInHoldAccumMs = 0
        self.utterancePCM16k.removeAll(keepingCapacity: true)
        for buf in slicePreRollLocked(maxMs: maxPreRollMs) {
            appendDownsampled16kInt16(from: buf, into: &utterancePCM16k)
        }
        lock.unlock()
    }

    func setRecognitionRequest(_ request: SFSpeechAudioBufferRecognitionRequest?, flushPreRoll: Bool, maxPreRollMs: Double? = nil) {
        lock.lock()
        self.recognitionRequest = request
        let slicedPreRoll = flushPreRoll ? slicePreRollLocked(maxMs: maxPreRollMs) : []
        let toFlush = (flushPreRoll && request != nil) ? slicedPreRoll : []
        if flushPreRoll {
            self.isAIBusy = false
            self.isUserSpeaking = true
            self.silenceDurationMs = 0
            self.speechOnsetMs = 0
            self.bargeInHoldAccumMs = 0
            self.utterancePCM16k.removeAll(keepingCapacity: true)
            for buf in slicedPreRoll {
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

    /// Entry point from AVAudioSinkNode (dispatched onto captureQueue, which serializes calls).
    /// Removes linear echo first, so detection, pre-roll and speech recognition all get the cleaned audio.
    func processMonoFloat32(samples: [Float], sampleRate: Double) {
        let mic16k = resampleTo16k(samples, sampleRate: max(8_000, sampleRate))
        guard !mic16k.isEmpty else { return }

        lock.lock()
        let rendered = playbackQueue?.drainRendered16k() ?? []
        if tuning.debugTape {
            tapeMic.append(contentsOf: mic16k)
            tapeRef.append(contentsOf: rendered)
            // Trim in 1 s steps; trimming every callback would shift 30 s of samples each time.
            if tapeMic.count > Self.tapeCapacity + 16_000 { tapeMic.removeFirst(16_000) }
            if tapeRef.count > Self.tapeCapacity + 16_000 { tapeRef.removeFirst(16_000) }
        } else if !tapeMic.isEmpty {
            tapeMic.removeAll()
            tapeRef.removeAll()
        }
        var (clean, ref) = echoCanceller.process(mic: mic16k, ref: rendered)
        if vapFeedEnabled {
            // Equal lengths by construction, which keeps the two speakers of the VAP stream aligned.
            vapFeedUser.append(contentsOf: clean)
            vapFeedAI.append(contentsOf: ref)
            if vapFeedUser.count > Self.vapFeedCapacity {
                let excess = vapFeedUser.count - Self.vapFeedCapacity
                vapFeedUser.removeFirst(excess)
                vapFeedAI.removeFirst(excess)
            }
        }
        if !tuning.linearAEC {
            // Keep the canceller running so it can be compared live, but pass the microphone through.
            clean = mic16k
            ref = rendered
        }
        lock.unlock()

        guard !clean.isEmpty,
              let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16_000, channels: 1, interleaved: false),
              let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(clean.count)),
              let dst = buffer.floatChannelData?[0] else { return }
        buffer.frameLength = AVAudioFrameCount(clean.count)
        clean.withUnsafeBufferPointer { ptr in
            if let base = ptr.baseAddress { dst.update(from: base, count: clean.count) }
        }
        process(buffer: buffer, ref: ref)
    }

    /// Averaging decimator; carries its phase across callbacks so 44.1 kHz input does not drift.
    private func resampleTo16k(_ samples: [Float], sampleRate: Double) -> [Float] {
        if abs(sampleRate - 16_000) < 1 { return samples }
        var out: [Float] = []
        out.reserveCapacity(Int(Double(samples.count) * 16_000 / sampleRate) + 1)
        for sample in samples {
            resampleSum += sample
            resampleCount += 1
            resamplePhase += 16_000
            while resamplePhase >= sampleRate {
                resamplePhase -= sampleRate
                if resampleCount > 0 { resampleLast = resampleSum / resampleCount }
                out.append(resampleLast)
                resampleSum = 0
                resampleCount = 0
            }
        }
        return out
    }

    private func process(buffer: AVAudioPCMBuffer, ref: [Float]) {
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
        var triggerVADSink: (@Sendable ([Float]) -> Void)?
        var vadChunks: [[Float]] = []
        var triggerSmartTurn: ((@Sendable ([Float]) -> Void), [Float])?
        var reportedLevel: Float = 0
        var reportedFloor: Float = -58
        var asrTarget: SFSpeechAudioBufferRecognitionRequest?
        var preRollToFlush: [AVAudioPCMBuffer] = []

        let float16kSamples: [Float] = bufferCopy.map { downsampleTo16kFloat32(from: $0) } ?? []

        lock.lock()
        tapCallbackCount += 1
        latestRMSDB = rmsDB
        let durationMs = (Double(frameLength) / sampleRate) * 1000.0

        // Feed 16 kHz Float32 ring buffer (trailing 8s for Smart Turn v3.2) and overlapping Silero VAD windows.
        if !float16kSamples.isEmpty {
            ringBuffer8s16k.append(contentsOf: float16kSamples)
            if ringBuffer8s16k.count > SmartTurnCoreMLEngine.windowSamples {
                ringBuffer8s16k.removeFirst(ringBuffer8s16k.count - SmartTurnCoreMLEngine.windowSamples)
            }
            // Echo-suppressed audio, so Silero judges the residual human voice rather than the AI's own.
            let cleaned = detector.process(mic: float16kSamples, ref: ref, learn: !isUserSpeaking)
            if neuralVADAvailable, let vadSink {
                vadAccumulator16k.append(contentsOf: tuning.echoModelBargeIn ? cleaned : float16kSamples)
                // Slide the 256 ms window by 64 ms: waiting for a full new chunk would add up to 256 ms.
                while vadAccumulator16k.count >= VadManager.chunkSize {
                    let rawChunk = Array(vadAccumulator16k.prefix(VadManager.chunkSize))
                    vadAccumulator16k.removeFirst(NeuralVADRunner.hop)
                    let vadChunk: [Float]
                    if !isAIBusy {
                        vadChunk = applySoftGainForVAD(rawChunk)
                    } else if tuning.echoModelBargeIn {
                        // Fixed gain that puts this user's usual level where Silero expects speech.
                        let gain = max(1, min(16, 0.05 / powf(10, userSpeechRefDB / 20)))
                        vadChunk = rawChunk.map { tanhf($0 * gain) }
                    } else {
                        vadChunk = applySoftGainForVAD(rawChunk, maxGainOverride: 3.5)
                    }
                    vadChunks.append(vadChunk)
                }
                if !vadChunks.isEmpty { triggerVADSink = vadSink }
            }
        }

        // Maintain pre-roll ring buffer (last ~800ms).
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
            let finishedCalibration = (calibrationRemainingMs <= 0)
            let doneHandler = finishedCalibration ? onCalibrationDone : nil
            let now = ProcessInfo.processInfo.systemUptime
            if now - lastLevelReportTime >= 0.065 {
                lastLevelReportTime = now
                reportedLevel = max(0, min(1, (rmsDB + 68.0) / 60.0))
                reportedFloor = noiseFloorDB
                triggerLevel = onLevel
            }
            lock.unlock()
            triggerLevel?(reportedLevel, reportedFloor)
            doneHandler?()
            return
        }

        // Adaptive noise floor (only update during quiet non-speaking intervals).
        let baseSpeechThreshold = max(-46.0, noiseFloorDB + 9.0)
        if !isUserSpeaking && !isAIBusy && rmsDB < baseSpeechThreshold {
            let clamped = max(-70.0, min(-30.0, rmsDB))
            noiseFloorDB = noiseFloorDB * 0.94 + clamped * 0.06
        }

        let speechThreshold = max(-62.0, noiseFloorDB + 7.5)
        let releaseThreshold = speechThreshold - 3.5

        // Learn the user's natural conversational speaking loudness (EMA) while they speak normally,
        // so barge-in thresholds adapt automatically to any device/mic gain (-70 dB or -30 dB).
        if isUserSpeaking && !isAIBusy && rmsDB > speechThreshold {
            if !hasLearnedUserSpeech {
                userSpeechRefDB = rmsDB
                hasLearnedUserSpeech = true
            } else {
                userSpeechRefDB = userSpeechRefDB * 0.92 + rmsDB * 0.08
            }
        }

        let dynamicDelta = tuning.bargeInEchoDeltaDBOverride ?? sensitivity.bargeInEchoDeltaDB
        let effectiveHoldMs = tuning.bargeInHoldMsOverride ?? sensitivity.bargeInHoldMs
        let effectiveBargeInVad = tuning.bargeInVadThresholdOverride ?? sensitivity.bargeInVadThreshold
        let effectiveUserRatio = tuning.bargeInUserLevelRatioOverride ?? sensitivity.bargeInUserLevelRatio
        let pbSnap = playbackQueue?.outputEnvelopeSnapshot() ?? (isPlaying: false, envelopeDB: -120.0)
        if isAIBusy {
            aiBusyElapsedMs += durationMs
            let clampedEcho = max(noiseFloorDB, min(-24.0, rmsDB))
            if pbSnap.isPlaying {
                if !wasPlaybackActive {
                    // Actual speaker audio just started: arm the hardware AEC convergence guard NOW
                    // (not during silent LLM thinking!), so initial speaker transients never self-barge-in.
                    wasPlaybackActive = true
                    playbackActiveElapsedMs = 0
                }
                playbackActiveElapsedMs += durationMs
                if !tuning.echoModelBargeIn && playbackActiveElapsedMs <= tuning.aiPlaybackEchoGuardMs {
                    aiEchoFloorDB = max(aiEchoFloorDB, clampedEcho)
                    bargeInHoldAccumMs = 0
                    lock.unlock()
                    if let triggerVADSink {
                        for chunk in vadChunks { triggerVADSink(chunk) }
                    }
                    triggerLevel?(reportedLevel, reportedFloor)
                    return
                }
                // Only adapt aiEchoFloorDB while speaker is actually outputting audio so short pauses
                // between TTS phrases never collapse the echo floor downward.
                if rmsDB < aiEchoFloorDB + dynamicDelta {
                    aiEchoFloorDB = max(noiseFloorDB, aiEchoFloorDB * 0.90 + clampedEcho * 0.10)
                }
            } else {
                wasPlaybackActive = false
            }
        }

        // Playback-envelope-correlated barge-in threshold:
        // When the speaker is actively outputting loud TTS audio, boost the threshold proportionally
        // to the known playback envelope; when the speaker is silent (thinking / pause), keep it responsive.
        let envelopeBoostDB: Float = pbSnap.isPlaying
            ? max(0.0, min(14.0, (pbSnap.envelopeDB + 42.0) * tuning.playbackEnvelopeScale))
            : 0.0
        let baseEchoThresh = aiEchoFloorDB + dynamicDelta + envelopeBoostDB
        let learnedInterpThresh: Float = hasLearnedUserSpeech
            ? (aiEchoFloorDB + max(dynamicDelta + envelopeBoostDB, (userSpeechRefDB - aiEchoFloorDB) * effectiveUserRatio))
            : baseEchoThresh
        let userFloorGuard: Float = (hasLearnedUserSpeech && pbSnap.isPlaying) ? (userSpeechRefDB - 7.0) : -58.0
        let energyBargeInThreshold = max(-58.0, max(userFloorGuard, max(baseEchoThresh, learnedInterpThresh)))
        let aboveEchoFloor = (rmsDB >= energyBargeInThreshold)
        let strongEnergySpike = tuning.allowEnergyOnlyBargeIn && (rmsDB >= energyBargeInThreshold + 4.0)

        let isSpeechDetected: Bool
        let isSilenceDetected: Bool
        let bargeInConditionMet: Bool
        if neuralVADAvailable {
            isSpeechDetected = (latestNeuralSpeechProb >= tuning.vadSpeechThreshold) && (rmsDB >= -66.0)
            isSilenceDetected = (latestNeuralSpeechProb < tuning.vadSilenceThreshold) || (rmsDB < -68.0)
            let neuralConfirmed = (latestNeuralSpeechProb >= effectiveBargeInVad)
            if pbSnap.isPlaying {
                // During active TTS playback, require echo-correlated energy AND Silero VAD confirmation
                // (never let keyboard taps or VAP bypass Silero VAD).
                bargeInConditionMet = (aboveEchoFloor && neuralConfirmed) || strongEnergySpike
            } else {
                // While AI is silently thinking, allow responsive interruption with standard speech detection.
                bargeInConditionMet = isSpeechDetected || (aboveEchoFloor && neuralConfirmed)
            }
        } else {
            isSpeechDetected = (rmsDB >= speechThreshold)
            isSilenceDetected = (rmsDB < releaseThreshold)
            bargeInConditionMet = aboveEchoFloor
        }

        if isAIBusy {
            let useEchoModel = tuning.echoModelBargeIn && pbSnap.isPlaying
            let evidenceNeeded = tuning.nearEndEvidenceMsOverride ?? sensitivity.nearEndEvidenceMs
            let nearEndConfirmed: Bool
            if neuralVADAvailable {
                nearEndConfirmed = detector.evidenceMs >= evidenceNeeded
                    && (recentNeuralProbs.max() ?? 0) >= effectiveBargeInVad
            } else {
                nearEndConfirmed = detector.evidenceMs >= evidenceNeeded * 2
            }
            if useEchoModel, neuralVADAvailable, detector.evidenceMs >= evidenceNeeded {
                blockedPeakProb = max(blockedPeakProb, recentNeuralProbs.max() ?? 0)
                blockedPeakDB = max(blockedPeakDB, rmsDB)
                if nearEndConfirmed && detector.isConverged {
                    finishBlockedBargeInLocked("interrupted")
                } else {
                    blockedMs += durationMs
                }
            } else {
                finishBlockedBargeInLocked("missed")
            }
            if useEchoModel ? (detector.isConverged && nearEndConfirmed) : bargeInConditionMet {
                bargeInHoldAccumMs += durationMs
                if useEchoModel || bargeInHoldAccumMs >= effectiveHoldMs {
                    lastBargeInEvent = String(
                        format: "rms=%.1fdB thresh=%.1fdB echo=%.1fdB pbEnv=%.1fdB pbActive=%@ silero=%.2f hold=%.0fms",
                        rmsDB, energyBargeInThreshold, aiEchoFloorDB, pbSnap.envelopeDB,
                        pbSnap.isPlaying ? "true" : "false", recentNeuralProbs.max() ?? 0, bargeInHoldAccumMs
                    ) + String(
                        format: " mode=%@ evidence=%.0fms onset=%.0fms leak=%.1fdB vad=%@",
                        useEchoModel ? "echo_model" : "rms", detector.evidenceMs, detector.onsetAgeMs,
                        detector.meanLeakDB, neuralVADAvailable ? "silero" : "none"
                    )
                    bargeInOnsetMs = useEchoModel ? detector.onsetAgeMs : bargeInHoldAccumMs
                    detector.markTriggered()
                    utterancePeakDB = rmsDB
                    isAIBusy = false
                    isUserSpeaking = true
                    bargeInHoldAccumMs = 0
                    silenceDurationMs = 0
                    speechActiveMs = 0
                    smartTurnTriggeredForPause = false
                    triggerBargeIn = onBargeIn
                }
            } else {
                bargeInHoldAccumMs = max(0, bargeInHoldAccumMs - durationMs * 1.5)
            }
        } else {
            if !isUserSpeaking {
                if isSpeechDetected {
                    speechOnsetMs += durationMs
                    if speechOnsetMs >= 80.0 {
                        isUserSpeaking = true
                        silenceDurationMs = 0
                        speechOnsetMs = 0
                        speechActiveMs = 0
                        utterancePeakDB = rmsDB
                        smartTurnTriggeredForPause = false
                        utterancePCM16k.removeAll(keepingCapacity: true)
                        for buf in slicePreRollLocked(maxMs: nil) {
                            appendDownsampled16kInt16(from: buf, into: &utterancePCM16k)
                        }
                        triggerSpeechStart = onSpeechStart
                    }
                } else {
                    speechOnsetMs = max(0, speechOnsetMs - durationMs)
                }
            } else {
                speechActiveMs += durationMs
                utterancePeakDB = max(utterancePeakDB, rmsDB)
                asrTarget = recognitionRequest
                if let bufferCopy, utterancePCM16k.count < maxUtterancePCMBytes {
                    appendDownsampled16kInt16(from: bufferCopy, into: &utterancePCM16k)
                }
                if isSilenceDetected {
                    silenceDurationMs += durationMs
                    // At `smartTurnPauseMs` pause, ask Smart Turn v3.2 (~4ms) whether the turn is complete.
                    if smartTurnAvailable,
                       !smartTurnTriggeredForPause,
                       silenceDurationMs >= tuning.smartTurnPauseMs,
                       speechActiveMs >= 350.0,
                       let onSmartTurnCheck {
                        smartTurnTriggeredForPause = true
                        triggerSmartTurn = (onSmartTurnCheck, ringBuffer8s16k)
                    }
                } else {
                    silenceDurationMs = 0
                    smartTurnTriggeredForPause = false
                }
                // During Soft-Pause verification, commit quickly after 350ms of silence so short
                // backchannels ("うん", "なるほど") or coughs immediately resume AI speech instead of
                // hitting the 1400ms forced-barge-in timeout.
                let effectiveSilenceTimeout: Double = isSoftPauseMode
                    ? 350.0
                    : (smartTurnAvailable ? (endOfTurnSilenceMs + 500.0) : endOfTurnSilenceMs)
                if silenceDurationMs >= effectiveSilenceTimeout || speechActiveMs >= 15_000.0 {
                    isUserSpeaking = false
                    silenceDurationMs = 0
                    speechActiveMs = 0
                    smartTurnTriggeredForPause = false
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
        if let triggerVADSink {
            for chunk in vadChunks { triggerVADSink(chunk) }
        }
        if let (turnHandler, window) = triggerSmartTurn {
            turnHandler(window)
        }
        if let (handler, pcm) = triggerSpeechEnd {
            handler(pcm)
        }
        triggerBargeIn?()
        triggerLevel?(reportedLevel, reportedFloor)
    }

    private func applySoftGainForVAD(_ samples: [Float], maxGainOverride: Float? = nil) -> [Float] {
        guard !samples.isEmpty else { return samples }
        var sumSq: Float = 0
        for s in samples { sumSq += s * s }
        let rms = sqrtf(sumSq / Float(samples.count))
        // Do not amplify digital silence (< -72 dB); gently boost quiet VoiceProcessingIO speech up to `sileroBoostMaxGain`.
        guard rms > 0.00025 else { return samples }
        let effectiveMax = maxGainOverride ?? tuning.sileroBoostMaxGain
        let maxGain = max(1.0, min(16.0, effectiveMax))
        let gain = min(maxGain, max(1.0, 0.12 / rms))
        if gain <= 1.05 { return samples }
        return samples.map { tanhf($0 * gain) }
    }

    private func downsampleTo16kFloat32(from buffer: AVAudioPCMBuffer) -> [Float] {
        let frameLength = Int(buffer.frameLength)
        guard frameLength > 0, let src = buffer.floatChannelData?[0] else { return [] }
        let srcRate = buffer.format.sampleRate
        guard srcRate >= 8_000 else { return [] }
        let ratio = srcRate / 16_000.0
        let outCount = max(1, Int(Double(frameLength) / ratio))
        var out = [Float](repeating: 0, count: outCount)
        for i in 0..<outCount {
            let pos = Double(i) * ratio
            let idx = min(frameLength - 1, Int(pos))
            let nextIdx = min(frameLength - 1, idx + 1)
            let frac = Float(pos - Double(idx))
            out[i] = max(-1.0, min(1.0, src[idx] * (1.0 - frac) + src[nextIdx] * frac))
        }
        return out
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

struct NearEndDiagnostics: Sendable {
    let evidenceMs: Double
    let score: Float
    let meanLeakDB: Float
    let converged: Bool
    let falseAlarmCount: Int
    let neuralVADInUse: Bool
    let linearAECReductionDB: Float
}

/// Runs Silero off the main actor so UI work cannot delay barge-in.
/// Windows overlap by 192 ms, so four recurrent states take turns: each one sees contiguous audio.
private final class NeuralVADRunner: @unchecked Sendable {
    static let hop = VadManager.chunkSize / streamCount
    private static let streamCount = 4

    private enum Job: Sendable {
        case chunk([Float], stream: Int)
        case reset
    }

    private let continuation: AsyncStream<Job>.Continuation
    private let task: Task<Void, Never>
    private let lock = NSLock()
    private var nextStream = 0

    init(manager: VadManager, onProbability: @escaping @Sendable (Float) -> Void) {
        // Bounded: if inference ever falls behind, stale audio is worthless.
        let (jobs, continuation) = AsyncStream<Job>.makeStream(bufferingPolicy: .bufferingNewest(8))
        self.continuation = continuation
        task = Task.detached(priority: .userInitiated) {
            var states = [VadStreamState](repeating: .initial(), count: Self.streamCount)
            for await job in jobs {
                switch job {
                case .reset:
                    states = [VadStreamState](repeating: .initial(), count: Self.streamCount)
                case .chunk(let samples, let stream):
                    guard let result = try? await manager.processStreamingChunk(samples, state: states[stream]) else { continue }
                    guard !Task.isCancelled else { return }
                    states[stream] = result.state
                    onProbability(result.probability)
                }
            }
        }
    }

    func submit(_ chunk: [Float]) {
        lock.lock()
        let stream = nextStream
        nextStream = (nextStream + 1) % Self.streamCount
        lock.unlock()
        continuation.yield(.chunk(chunk, stream: stream))
    }

    func resetState() { continuation.yield(.reset) }

    func stop() {
        continuation.finish()
        task.cancel()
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

/// Lock-protected Float32 FIFO queue feeding AVAudioSourceNode's real-time render callback.
/// Outputs silence when idle so VoiceProcessingIO's full-duplex cycle runs continuously,
/// and supports <10ms instant barge-in cancellation via `clear()`.
private final class DuplexAudioPlaybackQueue: @unchecked Sendable {
    private struct Chunk {
        let samples: [Float]
        var offset: Int
        let completion: DuplexPlaybackSignal
    }

    private let lock = NSLock()
    private var chunks: [Chunk] = []
    private var recentEnvelopeDB: Float = -120.0
    private var lastAudioUptime: TimeInterval = 0
    private var isSoftPaused = false
    private var outputSampleRate: Double = 48_000.0
    private var aiRing5s16k: [Float] = []
    private var aiRingWriteIdx: Int = 0
    private let aiRingCapacity: Int = MaAIVAPCoreMLEngine.windowSamples
    private var decimationPhase: Double = 0
    private var decimationSum: Float = 0
    private var decimationCount: Float = 0
    private var rendered16k: [Float] = []
    private static let renderedCapacity = 16_000

    func setOutputSampleRate(_ rate: Double) {
        lock.lock()
        outputSampleRate = max(16_000.0, rate)
        rendered16k.removeAll()
        rendered16k.reserveCapacity(Self.renderedCapacity)
        if aiRing5s16k.count != aiRingCapacity {
            aiRing5s16k = [Float](repeating: 0, count: aiRingCapacity)
            aiRingWriteIdx = 0
        }
        lock.unlock()
    }

    func snapshotAIRing5s16k() -> [Float] {
        lock.lock()
        defer { lock.unlock() }
        guard aiRing5s16k.count == aiRingCapacity else { return [] }
        let idx = aiRingWriteIdx
        if idx == 0 { return aiRing5s16k }
        var out = [Float](repeating: 0, count: aiRingCapacity)
        let tailCount = aiRingCapacity - idx
        out.replaceSubrange(0..<tailCount, with: aiRing5s16k[idx..<aiRingCapacity])
        out.replaceSubrange(tailCount..<aiRingCapacity, with: aiRing5s16k[0..<idx])
        return out
    }

    private func appendRenderedToAIRingLocked(ptr: UnsafePointer<Float>?, count: Int) {
        guard aiRing5s16k.count == aiRingCapacity, count > 0 else { return }
        for i in 0..<count {
            decimationSum += ptr?[i] ?? 0
            decimationCount += 1
            decimationPhase += 16_000
            guard decimationPhase >= outputSampleRate else { continue }
            decimationPhase -= outputSampleRate
            let sample = decimationSum / decimationCount
            decimationSum = 0
            decimationCount = 0
            aiRing5s16k[aiRingWriteIdx] = sample
            aiRingWriteIdx += 1
            if aiRingWriteIdx >= aiRingCapacity { aiRingWriteIdx = 0 }
            if rendered16k.count < Self.renderedCapacity { rendered16k.append(sample) }
        }
    }

    /// Playback rendered since the previous call, at 16 kHz.
    func drainRendered16k() -> [Float] {
        lock.lock()
        defer { lock.unlock() }
        let out = rendered16k
        rendered16k.removeAll(keepingCapacity: true)
        return out
    }

    /// Resumes a soft pause from the last quiet moment, so the AI does not restart mid-syllable.
    func resumeRewinding() {
        lock.lock()
        if isSoftPaused, !chunks.isEmpty {
            let block = max(1, Int(outputSampleRate * 0.01))
            let end = chunks[0].offset
            let earliest = max(0, end - Int(outputSampleRate * 0.7))
            var quietest = earliest
            var lowest = Float.greatestFiniteMagnitude
            var pos = earliest
            while pos + block <= end {
                var energy: Float = 0
                for i in pos..<(pos + block) { energy += chunks[0].samples[i] * chunks[0].samples[i] }
                if energy <= lowest {
                    lowest = energy
                    quietest = pos
                }
                pos += block
            }
            chunks[0].offset = quietest
        }
        isSoftPaused = false
        lock.unlock()
    }

    func setSoftPaused(_ paused: Bool) {
        lock.lock()
        isSoftPaused = paused
        if paused {
            recentEnvelopeDB = -120.0
            lastAudioUptime = 0
        }
        lock.unlock()
    }

    func outputEnvelopeSnapshot() -> (isPlaying: Bool, envelopeDB: Float) {
        let now = ProcessInfo.processInfo.systemUptime
        lock.lock()
        let active = !isSoftPaused && (!chunks.isEmpty || (now - lastAudioUptime) < 0.40)
        let env = active ? recentEnvelopeDB : -120.0
        lock.unlock()
        return (active, env)
    }

    func enqueue(samples: [Float], completion: DuplexPlaybackSignal) {
        guard !samples.isEmpty else {
            completion.resumeNow()
            return
        }
        lock.lock()
        chunks.append(Chunk(samples: samples, offset: 0, completion: completion))
        lock.unlock()
    }

    func clear() {
        lock.lock()
        let cancelled = chunks
        chunks.removeAll()
        isSoftPaused = false
        recentEnvelopeDB = -120.0
        lastAudioUptime = 0
        lock.unlock()
        for c in cancelled {
            c.completion.resumeNow()
        }
    }

    /// Renders `count` Float32 samples into `dst`. Returns `true` if the output was pure silence.
    func render(into dst: UnsafeMutablePointer<Float>, count: Int) -> Bool {
        var written = 0
        var finishedSignals: [DuplexPlaybackSignal] = []

        lock.lock()
        if isSoftPaused {
            appendRenderedToAIRingLocked(ptr: nil, count: count)
            lock.unlock()
            dst.initialize(repeating: 0, count: count)
            return true
        }
        while written < count, !chunks.isEmpty {
            let remainingInChunk = chunks[0].samples.count - chunks[0].offset
            let toCopy = min(count - written, remainingInChunk)
            chunks[0].samples.withUnsafeBufferPointer { ptr in
                if let base = ptr.baseAddress {
                    dst.advanced(by: written).update(from: base.advanced(by: chunks[0].offset), count: toCopy)
                }
            }
            written += toCopy
            chunks[0].offset += toCopy
            if chunks[0].offset >= chunks[0].samples.count {
                finishedSignals.append(chunks[0].completion)
                chunks.removeFirst()
            }
        }
        if written < count {
            dst.advanced(by: written).initialize(repeating: 0, count: count - written)
        }
        appendRenderedToAIRingLocked(ptr: dst, count: count)
        lock.unlock()
        if written > 0 {
            var sumSq: Float = 0
            for i in 0..<written {
                let s = dst[i]
                sumSq += s * s
            }
            let rms = sqrtf(sumSq / Float(written))
            let db: Float = rms > 1e-6 ? 20.0 * log10f(rms) : -120.0
            let now = ProcessInfo.processInfo.systemUptime
            lock.lock()
            if db > -60.0 {
                lastAudioUptime = now
                // Fast attack, slow decay (~250ms acoustic echo tail)
                recentEnvelopeDB = db >= recentEnvelopeDB ? db : (recentEnvelopeDB * 0.88 + db * 0.12)
            } else {
                recentEnvelopeDB = recentEnvelopeDB * 0.85 + (-120.0) * 0.15
            }
            lock.unlock()
        }
        for sig in finishedSignals {
            sig.resumeNow()
        }
        return written == 0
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
