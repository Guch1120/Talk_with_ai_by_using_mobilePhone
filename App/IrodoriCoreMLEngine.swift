@preconcurrency import AVFoundation
import Foundation
import IrodoriTTSV5

struct IrodoriCoreMLMetricsSummary: Sendable, Equatable {
    let synthesisMS: Double
    let rtf: Double
    let audioSeconds: Double
    let sampleRate: Int
    let usedFastDecoder: Bool

    var formatted: String {
        let khz = sampleRate / 1000
        let decLabel = usedFastDecoder ? "Fast \(khz)kHz" : "標準 \(khz)kHz"
        return String(format: "%.0f ms (RTF %.3f · %.2fs · %@)", synthesisMS, rtf, audioSeconds, decLabel)
    }
}

/// On-device Core ML / Apple Neural Engine Irodori-TTS v5 engine powered by `Corvelis/irodori-tts-coreml` (`IrodoriTTSV5`).
/// Supports DeNA PDD2 (2-step), Small MF INT8/FP16, and Aratako Fast Decoder (24 kHz ANE).
actor IrodoriCoreMLEngine {
    static let rootDirectory = URL.applicationSupportDirectory.appending(path: "IrodoriCoreML")
    static let activeModelKindKey = "irodori.coreml.activeKind"
    static let useFastDecoderKey = "irodori.coreml.useFastDecoder"
    static let autoLockedWavURL = rootDirectory.appending(path: "auto_locked_coreml_voice.wav")
    static let autoLockedSignatureKey = "irodori.coreml.autoLockedSignature"

    let store: IrodoriV5ModelStore

    private var engine: IrodoriV5Engine?
    private var loadedKind: IrodoriV5ModelKind?
    private var preloadedDecoder: IrodoriV5Decoder?
    private var lastMetrics: IrodoriCoreMLMetricsSummary?

    init() {
        self.store = IrodoriV5ModelStore(directory: Self.rootDirectory)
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
        preloadedDecoder = nil
    }

    func loadAndWarmup(kind: IrodoriV5ModelKind, useFastDecoder: Bool) async throws {
        guard let pack = store.installed(kind) else {
            throw ConversationError.message("Irodori Core ML モデル（\(Self.displayName(for: kind))）が未インストールです")
        }
        let targetDecoder: IrodoriV5Decoder = (useFastDecoder && store.installedDecoder(.fastANE) != nil)
            ? .fastANE
            : .standard

        if loadedKind == kind, engine != nil, preloadedDecoder == targetDecoder {
            return
        }

        if loadedKind != kind || engine == nil {
            await unload()
            engine = IrodoriV5Engine(modelDirectory: pack.directory, decoderStore: store)
            loadedKind = kind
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
        try await engine.preloadFirstSegment(warmupRequest) { _ in }
        preloadedDecoder = targetDecoder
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

        var request = IrodoriV5Request(
            text: text,
            style: Self.buildStyle(config: config, emotion: emotion, hasReference: refURL != nil),
            seed: UInt32(max(1, config.voiceSeed)),
            referenceURL: refURL
        )
        request.decoder = wantFast ? .fastANE : .standard

        let result = try await engine.synthesize(request)
        lastMetrics = IrodoriCoreMLMetricsSummary(
            synthesisMS: result.metrics.synthesisMS,
            rtf: result.metrics.rtf,
            audioSeconds: result.metrics.audioSeconds,
            sampleRate: result.sampleRate,
            usedFastDecoder: wantFast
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
        if config.useReferenceVoice,
           FileManager.default.fileExists(atPath: IrodoriSpeechEngine.referenceWavURL.path) {
            return IrodoriSpeechEngine.referenceWavURL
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
