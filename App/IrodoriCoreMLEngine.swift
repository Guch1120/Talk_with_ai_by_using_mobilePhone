@preconcurrency import AVFoundation
import Foundation
import IrodoriTTSV5

struct IrodoriCoreMLMetricsSummary: Sendable, Equatable {
    let synthesisMS: Double
    let loadMS: Double
    let ditMS: Double
    let decoderMS: Double
    let textMS: Double
    let styleMS: Double
    let referenceMS: Double
    let durationMS: Double
    let rtf: Double
    let audioSeconds: Double
    let sampleRate: Int
    let usedFastDecoder: Bool
    let ditComputeUnits: String?

    var formatted: String {
        let khz = sampleRate / 1000
        let decLabel = usedFastDecoder ? "Fast \(khz)kHz" : "標準 \(khz)kHz"
        return String(format: "%.0f ms (RTF %.3f · %.2fs · %@)", synthesisMS, rtf, audioSeconds, decLabel)
    }

    var breakdownFormatted: String {
        String(
            format: "DiT %.0fms / Dec %.0fms / Txt %.0fms / Ref %.0fms / Sty %.0fms / Load %.0fms",
            ditMS, decoderMS, textMS, referenceMS, styleMS, loadMS
        )
    }

    func toDictionary() -> [String: Any] {
        var dict: [String: Any] = [
            "synthesis_ms": synthesisMS,
            "load_ms": loadMS,
            "dit_ms": ditMS,
            "decoder_ms": decoderMS,
            "text_ms": textMS,
            "style_ms": styleMS,
            "reference_ms": referenceMS,
            "duration_ms": durationMS,
            "rtf": rtf,
            "audio_seconds": audioSeconds,
            "sample_rate": sampleRate,
            "used_fast_decoder": usedFastDecoder,
        ]
        if let ditComputeUnits {
            dict["dit_compute_units"] = ditComputeUnits
        }
        return dict
    }
}

/// On-device Core ML / Apple Neural Engine Irodori-TTS v5 engine powered by `Corvelis/irodori-tts-coreml` (`IrodoriTTSV5`).
/// Supports DeNA PDD2 (2-step), Small MF INT8/FP16, and Aratako Fast Decoder (24 kHz ANE).
actor IrodoriCoreMLEngine {
    static let rootDirectory = URL.applicationSupportDirectory.appending(path: "IrodoriCoreML")
    static let activeModelKindKey = "irodori.coreml.activeKind"
    static let useFastDecoderKey = "irodori.coreml.useFastDecoder"
    static let compactMemoryKey = "irodori.coreml.compactMemory"
    static let autoLockedWavURL = rootDirectory.appending(path: "auto_locked_coreml_voice.wav")
    static let autoLockedSignatureKey = "irodori.coreml.autoLockedSignature"

    let store: IrodoriV5ModelStore

    private var engine: IrodoriV5Engine?
    private var loadedKind: IrodoriV5ModelKind?
    private var loadedCompactMemory: Bool?
    private var preloadedDecoder: IrodoriV5Decoder?
    private var lastMetrics: IrodoriCoreMLMetricsSummary?

    init() {
        self.store = IrodoriV5ModelStore(directory: Self.rootDirectory)
    }

    static var preferredCompactMemory: Bool {
        if UserDefaults.standard.object(forKey: compactMemoryKey) == nil {
            // Devices with >= 7 GiB RAM (iPhone 15 Pro / 16 / 17 Pro) benefit from keeping both
            // 32-token and 64-token text encoders + DiT shapes resident for lower RTF.
            return ProcessInfo.processInfo.physicalMemory < 7_000_000_000
        }
        return UserDefaults.standard.bool(forKey: compactMemoryKey)
    }

    static var preferredKind: IrodoriV5ModelKind {
        if let raw = UserDefaults.standard.string(forKey: activeModelKindKey),
           let kind = IrodoriV5ModelKind(rawValue: raw) {
            return kind
        }
        return .pdd2
    }

    static var preferredUseFastDecoder: Bool {
        if UserDefaults.standard.object(forKey: useFastDecoderKey) == nil {
            return true
        }
        return UserDefaults.standard.bool(forKey: useFastDecoderKey)
    }

    nonisolated func installedModels() -> [IrodoriV5ModelKind] {
        IrodoriV5ModelKind.allCases.filter { store.installed($0) != nil }
    }

    nonisolated func isFastDecoderInstalled() -> Bool {
        store.installedDecoder(.fastANE) != nil
    }

    func loadedModelKind() -> IrodoriV5ModelKind? {
        loadedKind
    }

    func latestMetrics() -> IrodoriCoreMLMetricsSummary? {
        lastMetrics
    }

    func downloadModel(
        _ kind: IrodoriV5ModelKind,
        onProgress: @escaping @Sendable (IrodoriV5DownloadProgress) -> Void
    ) async throws {
        try FileManager.default.createDirectory(at: Self.rootDirectory, withIntermediateDirectories: true)
        _ = try await store.install(kind, progress: onProgress)
        UserDefaults.standard.set(kind.rawValue, forKey: Self.activeModelKindKey)
    }

    func downloadFastDecoder(
        onProgress: @escaping @Sendable (IrodoriV5DownloadProgress) -> Void
    ) async throws {
        try FileManager.default.createDirectory(at: Self.rootDirectory, withIntermediateDirectories: true)
        _ = try await store.installDecoder(.fastANE, progress: onProgress)
        UserDefaults.standard.set(true, forKey: Self.useFastDecoderKey)
    }

    func removeModel(_ kind: IrodoriV5ModelKind) async throws {
        if loadedKind == kind {
            await unload()
        }
        try await store.remove(kind)
    }

    func removeFastDecoder() async throws {
        if preloadedDecoder == .fastANE {
            await unload()
        }
        try await store.removeDecoder(.fastANE)
    }

    func unload() async {
        if let engine {
            await engine.unload()
        }
        engine = nil
        loadedKind = nil
        loadedCompactMemory = nil
        preloadedDecoder = nil
    }

    func loadAndWarmup(
        kind: IrodoriV5ModelKind,
        useFastDecoder: Bool,
        onStage: (@Sendable (IrodoriV5PreloadStage) -> Void)? = nil
    ) async throws {
        guard let pack = store.installed(kind) else {
            throw ConversationError.message("Irodori Core ML モデル（\(Self.displayName(for: kind))）が未インストールです")
        }
        let targetDecoder: IrodoriV5Decoder = (useFastDecoder && store.installedDecoder(.fastANE) != nil)
            ? .fastANE
            : .standard
        let compact = Self.preferredCompactMemory

        if loadedKind == kind, engine != nil, preloadedDecoder == targetDecoder, loadedCompactMemory == compact {
            return
        }

        if loadedKind != kind || engine == nil || loadedCompactMemory != compact {
            await unload()
            let distillation: IrodoriV5Distillation? = (kind == .pdd2)
                ? IrodoriV5Distillation.standalonePDD2(at: pack.directory, compactMemory: compact)
                : nil
            engine = IrodoriV5Engine(
                modelDirectory: pack.directory,
                distillation: distillation,
                decoderStore: store
            )
            loadedKind = kind
            loadedCompactMemory = compact
        }
        guard let engine else {
            throw ConversationError.message("Irodori Core ML エンジンを初期化できませんでした")
        }

        // Warm up ANE / Core ML compiled graph on the first segment so first-turn TTS stays fast.
        let config = IrodoriSynthesisConfig.load()
        var warmupRequest = IrodoriV5Request(
            text: "こんにちは。",
            style: Self.buildStyle(config: config, emotion: .neutral, hasReference: false),
            seed: UInt32(max(1, config.voiceSeed)),
            referenceURL: Self.activeReferenceURL(for: config)
        )
        warmupRequest.decoder = targetDecoder
        try await engine.preloadFirstSegment(warmupRequest) { stage in
            onStage?(stage)
        }
        preloadedDecoder = targetDecoder
    }

    /// Pre-encodes the currently active reference WAV into `IrodoriV5Engine`'s in-memory `referenceCache`
    /// right after registration/selection so the very first utterance after switching voices hits `Ref = 0ms`.
    func warmActiveReference() async {
        guard let engine else { return }
        let config = IrodoriSynthesisConfig.load()
        guard let refURL = Self.activeReferenceURL(for: config) else { return }
        var req = IrodoriV5Request(
            text: "はい。",
            style: Self.buildStyle(config: config, emotion: .neutral, hasReference: true),
            seed: UInt32(max(1, config.voiceSeed)),
            referenceURL: refURL
        )
        req.decoder = preloadedDecoder ?? ((Self.preferredUseFastDecoder && isFastDecoderInstalled()) ? .fastANE : .standard)
        _ = try? await engine.preloadFirstSegment(req) { _ in }
    }

    func synthesize(text: String, emotion: SpeechEmotion = .neutral) async throws -> Data {
        let installed = installedModels()
        let kind: IrodoriV5ModelKind
        if installed.contains(Self.preferredKind) {
            kind = Self.preferredKind
        } else if let first = installed.first {
            kind = first
        } else {
            throw ConversationError.message("「モデル」タブ → TTS から Irodori Core ML モデル（PDD2 推奨）をダウンロードしてください")
        }

        let wantFast = Self.preferredUseFastDecoder && isFastDecoderInstalled()
        try await loadAndWarmup(kind: kind, useFastDecoder: wantFast)
        guard let engine else {
            throw ConversationError.message("Irodori Core ML エンジンがロードされていません")
        }

        let config = IrodoriSynthesisConfig.load()
        let signature = Self.voiceSignature(for: config)
        let refURL = Self.activeReferenceURL(for: config)
        let shouldAutoLock = (refURL == nil)

        let hasInlineMarkup = !IrodoriV5Markup.matches(in: text).isEmpty
        var request = IrodoriV5Request(
            text: text,
            style: Self.buildStyle(
                config: config,
                emotion: hasInlineMarkup ? .neutral : emotion,
                hasReference: refURL != nil
            ),
            seed: UInt32(max(1, config.voiceSeed)),
            referenceURL: refURL
        )
        request.decoder = wantFast ? .fastANE : .standard

        let result: IrodoriV5Result
        do {
            result = try await engine.synthesize(request)
        } catch {
            // Core ML / ANE sessions can be invalidated after iOS background/lock transitions.
            // Reload once cleanly and retry before surfacing the error.
            await unload()
            try await loadAndWarmup(kind: kind, useFastDecoder: wantFast)
            guard let reloadedEngine = self.engine else { throw error }
            result = try await reloadedEngine.synthesize(request)
        }
        lastMetrics = IrodoriCoreMLMetricsSummary(
            synthesisMS: result.metrics.synthesisMS,
            loadMS: result.metrics.loadMS,
            ditMS: result.metrics.ditMS,
            decoderMS: result.metrics.decoderMS,
            textMS: result.metrics.textMS,
            styleMS: result.metrics.styleMS,
            referenceMS: result.metrics.referenceMS,
            durationMS: result.metrics.durationMS,
            rtf: result.metrics.rtf,
            audioSeconds: result.metrics.audioSeconds,
            sampleRate: result.sampleRate,
            usedFastDecoder: wantFast,
            ditComputeUnits: result.metrics.ditComputeUnits
        )

        let normalizedSamples = Self.normalizeIfNeeded(samples: result.samples, sampleRate: result.sampleRate)
        let wavData = IrodoriSpeechEngine.encodeWAV(samples: normalizedSamples, sampleRate: result.sampleRate)

        // Auto-lock the generated voice as a 48kHz reference WAV when >= 0.5s so subsequent phrases
        // and turns maintain consistent speaker identity even without an imported reference file.
        if shouldAutoLock, normalizedSamples.count >= result.sampleRate / 2 {
            Self.saveAutoLockedReference(samples: normalizedSamples, sampleRate: result.sampleRate, signature: signature)
        }

        return wavData
    }

    static func displayName(for kind: IrodoriV5ModelKind) -> String {
        switch kind {
        case .pdd2: return "DeNA PDD2（2ステップ・最速）"
        case .mfInt8: return "Small MF INT8（4ステップ）"
        case .mfFP16: return "Small MF FP16（4ステップ・高精度）"
        }
    }

    static func approximateDownloadSize(for kind: IrodoriV5ModelKind) -> String {
        switch kind {
        case .pdd2: return "約1.46 GB"
        case .mfInt8: return "約1.57 GB"
        case .mfFP16: return "約2.39 GB"
        }
    }

    private static func voiceSignature(for config: IrodoriSynthesisConfig) -> String {
        let caption = config.voiceCaption.trimmingCharacters(in: .whitespacesAndNewlines)
        return "\(caption)|\(config.voiceSeed)"
    }

    private static func activeReferenceURL(for config: IrodoriSynthesisConfig) -> URL? {
        if config.useReferenceVoice {
            let refURL = IrodoriSpeechEngine.currentReferenceWavURL
            if FileManager.default.fileExists(atPath: refURL.path) {
                return refURL
            }
        }
        let signature = voiceSignature(for: config)
        if UserDefaults.standard.string(forKey: autoLockedSignatureKey) == signature,
           FileManager.default.fileExists(atPath: autoLockedWavURL.path) {
            return autoLockedWavURL
        }
        return nil
    }

    private static func buildStyle(
        config: IrodoriSynthesisConfig,
        emotion: SpeechEmotion,
        hasReference: Bool
    ) -> String {
        var parts: [String] = []
        if !hasReference {
            let caption = config.voiceCaption.trimmingCharacters(in: .whitespacesAndNewlines)
            if !caption.isEmpty { parts.append(caption) }
        }
        let instructions = config.instructions.trimmingCharacters(in: .whitespacesAndNewlines)
        if !instructions.isEmpty { parts.append(instructions) }
        if SpeechEmotion.isProsodyEnabled, let emotionCue = emotion.irodoriInstruction {
            parts.append(emotionCue)
        }
        return parts.joined(separator: "。")
    }

    private static func normalizeIfNeeded(samples: [Float], sampleRate: Int) -> [Float] {
        guard sampleRate == 24_000 else { return samples }
        let peak = samples.reduce(Float.zero) { max($0, abs($1)) }
        guard peak > 1.0 else { return samples }
        let gain = 0.999 / peak
        return samples.map { $0 * gain }
    }

    private static func saveAutoLockedReference(samples: [Float], sampleRate: Int, signature: String) {
        do {
            try FileManager.default.createDirectory(at: rootDirectory, withIntermediateDirectories: true)
            let samples48k: [Float]
            if sampleRate == 48_000 {
                samples48k = samples
            } else {
                samples48k = resampleTo48k(samples: samples, from: sampleRate) ?? samples
            }
            let wav = IrodoriSpeechEngine.encodeWAV(samples: samples48k, sampleRate: 48_000)
            try wav.write(to: autoLockedWavURL, options: .atomic)
            UserDefaults.standard.set(signature, forKey: autoLockedSignatureKey)
        } catch {
            // Non-fatal fallback.
        }
    }

    private static func resampleTo48k(samples: [Float], from sampleRate: Int) -> [Float]? {
        guard let srcFormat = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: Double(sampleRate),
            channels: 1,
            interleaved: false
        ),
        let dstFormat = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: 48_000,
            channels: 1,
            interleaved: false
        ),
        let converter = AVAudioConverter(from: srcFormat, to: dstFormat),
        let srcBuf = AVAudioPCMBuffer(pcmFormat: srcFormat, frameCapacity: AVAudioFrameCount(samples.count)) else {
            return nil
        }
        srcBuf.frameLength = AVAudioFrameCount(samples.count)
        if let ch = srcBuf.floatChannelData?[0] {
            samples.withUnsafeBufferPointer { ptr in
                if let base = ptr.baseAddress {
                    ch.update(from: base, count: samples.count)
                }
            }
        }
        let ratio = 48_000.0 / Double(sampleRate)
        let outCap = AVAudioFrameCount(ceil(Double(samples.count) * ratio)) + 1024
        guard let dstBuf = AVAudioPCMBuffer(pcmFormat: dstFormat, frameCapacity: outCap) else { return nil }
        var consumed = false
        var convError: NSError?
        converter.convert(to: dstBuf, error: &convError) { _, outStatus in
            if consumed {
                outStatus.pointee = .endOfStream
                return nil
            }
            consumed = true
            outStatus.pointee = .haveData
            return srcBuf
        }
        guard convError == nil, let outCh = dstBuf.floatChannelData?[0], dstBuf.frameLength > 0 else { return nil }
        return Array(UnsafeBufferPointer(start: outCh, count: Int(dstBuf.frameLength)))
    }
}
