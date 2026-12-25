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
    /// How often a failed synthesis forced a full engine reload since launch. Each one takes many seconds.
    let engineReloads: Int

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
    static let multiSpeakerCacheEnabledKey = "irodori.coreml.multiSpeakerCacheEnabled"
    static let speakerSlotsKey = "irodori.coreml.speakerSlotIDs"
    static let autoLockedWavURL = rootDirectory.appending(path: "auto_locked_coreml_voice.wav")
    static let autoLockedSignatureKey = "irodori.coreml.autoLockedSignature"

    static var isMultiSpeakerCacheEnabled: Bool {
        UserDefaults.standard.bool(forKey: multiSpeakerCacheEnabledKey)
    }

    static func loadSpeakerSlotIDs() -> [String] {
        UserDefaults.standard.stringArray(forKey: speakerSlotsKey) ?? []
    }

    static func saveSpeakerSlotIDs(_ ids: [String]) {
        UserDefaults.standard.set(ids, forKey: speakerSlotsKey)
    }

    let store: IrodoriV5ModelStore

    /// LRU cache of `IrodoriV5Engine` instances keyed by reference voice path (`"default"` when none),
    /// allowing instant `Ref = 0ms` alternating dialogue across multiple characters (e.g. Eula <-> Furina).
    private var enginesByRefKey: [String: IrodoriV5Engine] = [:]
    private var engineLRU: [String] = []
    private var loadedKind: IrodoriV5ModelKind?
    private var loadedCompactMemory: Bool?
    private var preloadedDecoder: IrodoriV5Decoder?
    private var lastMetrics: IrodoriCoreMLMetricsSummary?
    private var engineReloads = 0
    /// Errors of failed syntheses with the memory left at that moment, for `/api/fullduplex/status`.
    private(set) var errorLog: [String] = []

    private func logError(_ error: Error, step: String, text: String) {
        let availableMB = os_proc_available_memory() / 1_048_576
        errorLog.append("\(step) chars=\(text.count) available=\(availableMB)MB: \(String(describing: error).prefix(240))")
        if errorLog.count > 10 { errorLog.removeFirst() }
    }

    static var maxCachedSpeakers: Int {
        let mem = ProcessInfo.processInfo.physicalMemory
        if mem >= 10_000_000_000 { return 3 }
        if mem >= 7_000_000_000 { return 2 }
        return 1
    }

    init() {
        self.store = IrodoriV5ModelStore(directory: Self.rootDirectory)
    }

    func cachedSpeakerCount() -> Int {
        enginesByRefKey.count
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
        for engine in enginesByRefKey.values {
            await engine.unload()
        }
        enginesByRefKey.removeAll()
        engineLRU.removeAll()
        loadedKind = nil
        loadedCompactMemory = nil
        preloadedDecoder = nil
    }

    private func touchLRU(_ key: String) {
        engineLRU.removeAll { $0 == key }
        engineLRU.append(key)
    }

    private func engineKey(for refURL: URL?) -> String {
        refURL?.standardizedFileURL.path ?? "default"
    }

    private func evictIfNeeded(keeping key: String) async {
        // Respect user's multi-speaker cache toggle; default is 1 speaker (maximum ANE/memory stability).
        // Under memory pressure (e.g. while an LLM is also resident), also cap to 1 speaker automatically.
        let availableBytes = Int64(os_proc_available_memory())
        let allowMulti = Self.isMultiSpeakerCacheEnabled && !(availableBytes > 0 && availableBytes < 2_500 * 1_048_576)
        let dynamicLimit: Int = allowMulti ? Self.maxCachedSpeakers : 1
        while enginesByRefKey.count > dynamicLimit {
            guard let oldest = engineLRU.first(where: { $0 != key }) else { break }
            engineLRU.removeAll { $0 == oldest }
            if let victim = enginesByRefKey.removeValue(forKey: oldest) {
                await victim.unload()
            }
        }
    }

    private func getOrCreateEngine(
        pack: IrodoriV5InstalledPack,
        kind: IrodoriV5ModelKind,
        compact: Bool,
        refKey: String
    ) async -> IrodoriV5Engine {
        if loadedKind != kind || loadedCompactMemory != compact {
            await unload()
            loadedKind = kind
            loadedCompactMemory = compact
        }
        if let existing = enginesByRefKey[refKey] {
            touchLRU(refKey)
            return existing
        }
        let distillation: IrodoriV5Distillation? = (kind == .pdd2)
            ? IrodoriV5Distillation.standalonePDD2(at: pack.directory, compactMemory: compact)
            : nil
        let created = IrodoriV5Engine(
            modelDirectory: pack.directory,
            distillation: distillation,
            decoderStore: store
        )
        enginesByRefKey[refKey] = created
        touchLRU(refKey)
        await evictIfNeeded(keeping: refKey)
        return created
    }

    func loadAndWarmup(
        kind: IrodoriV5ModelKind,
        useFastDecoder: Bool,
        referenceURLOverride: URL? = nil,
        onStage: (@Sendable (IrodoriV5PreloadStage) -> Void)? = nil
    ) async throws {
        guard let pack = store.installed(kind) else {
            throw ConversationError.message("Irodori Core ML モデル（\(Self.displayName(for: kind))）が未インストールです")
        }
        let targetDecoder: IrodoriV5Decoder = (useFastDecoder && store.installedDecoder(.fastANE) != nil)
            ? .fastANE
            : .standard
        let compact = Self.preferredCompactMemory
        let config = IrodoriSynthesisConfig.load()
        let refURL = referenceURLOverride ?? Self.activeReferenceURL(for: config)
        let refKey = engineKey(for: refURL)

        if loadedKind == kind,
           enginesByRefKey[refKey] != nil,
           preloadedDecoder == targetDecoder,
           loadedCompactMemory == compact {
            touchLRU(refKey)
            return
        }

        let targetEngine = await getOrCreateEngine(pack: pack, kind: kind, compact: compact, refKey: refKey)

        // Warm up ANE / Core ML compiled graph + this speaker's referenceCache so first-turn TTS stays fast.
        var warmupRequest = IrodoriV5Request(
            text: "こんにちは。",
            style: Self.buildStyle(config: config, emotion: .neutral, hasReference: refURL != nil),
            seed: UInt32(max(1, config.voiceSeed)),
            referenceURL: refURL
        )
        warmupRequest.decoder = targetDecoder
        do {
            try await targetEngine.preloadFirstSegment(warmupRequest) { stage in
                onStage?(stage)
            }
        } catch {
            // Core ML execution plan compilation (e.g. style_condition) can fail transiently under
            // ANE/memory pressure. Release all cached speaker engines and retry once cleanly.
            if Task.isCancelled || error is CancellationError { throw error }
            await unload()
            try? await Task.sleep(for: .milliseconds(150))
            let freshEngine = await getOrCreateEngine(pack: pack, kind: kind, compact: compact, refKey: refKey)
            try await freshEngine.preloadFirstSegment(warmupRequest) { stage in
                onStage?(stage)
            }
        }
        preloadedDecoder = targetDecoder
    }

    /// Pre-encodes the currently active (or overridden) reference WAV into its dedicated speaker engine's
    /// in-memory `referenceCache` so alternating between multiple characters hits `Ref = 0ms`.
    func warmActiveReference(referenceURLOverride: URL? = nil) async {
        let config = IrodoriSynthesisConfig.load()
        guard let refURL = referenceURLOverride ?? Self.activeReferenceURL(for: config) else { return }
        let kind = loadedKind ?? Self.preferredKind
        guard let pack = store.installed(kind) else { return }
        let compact = loadedCompactMemory ?? Self.preferredCompactMemory
        let refKey = engineKey(for: refURL)
        let targetEngine = await getOrCreateEngine(pack: pack, kind: kind, compact: compact, refKey: refKey)
        var req = IrodoriV5Request(
            text: "はい。",
            style: Self.buildStyle(config: config, emotion: .neutral, hasReference: true),
            seed: UInt32(max(1, config.voiceSeed)),
            referenceURL: refURL
        )
        req.decoder = preloadedDecoder ?? ((Self.preferredUseFastDecoder && isFastDecoderInstalled()) ? .fastANE : .standard)
        _ = try? await targetEngine.preloadFirstSegment(req) { _ in }
    }

    func synthesize(
        text: String,
        emotion: SpeechEmotion = .neutral,
        referenceURLOverride: URL? = nil
    ) async throws -> Data {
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
        let config = IrodoriSynthesisConfig.load()
        let signature = Self.voiceSignature(for: config)
        let refURL = referenceURLOverride ?? Self.activeReferenceURL(for: config)
        let refKey = engineKey(for: refURL)
        let shouldAutoLock = (refURL == nil)

        try await loadAndWarmup(kind: kind, useFastDecoder: wantFast, referenceURLOverride: refURL)
        guard let targetEngine = enginesByRefKey[refKey] else {
            throw ConversationError.message("Irodori Core ML エンジンがロードされていません")
        }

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
            result = try await targetEngine.synthesize(request)
        } catch {
            // Core ML / ANE execution plans (e.g. style_condition) can fail transiently under memory pressure
            // or after lock transitions. Release all cached engines and retry once cleanly.
            // A barge-in cancels the synthesis. Unloading here made the next reply reload everything.
            if Task.isCancelled || error is CancellationError { throw error }
            logError(error, step: "synthesize", text: text)
            // Reloading everything takes 3 to 9 s in the middle of a reply, so try the same engine once more first.
            try await Task.sleep(for: .milliseconds(60))
            // The style model loads when an emotion is first used and can fail while the LLM is resident ("error code
            // -14" with 2.6 GB free), even after a reload. A plain voice right away beats seconds of silence.
            var plain = IrodoriV5Request(text: request.text, seed: request.seed, referenceURL: request.referenceURL)
            plain.decoder = request.decoder
            if !request.style.isEmpty, let unstyled = try? await targetEngine.synthesize(plain) {
                result = unstyled
            } else if let second = try? await targetEngine.synthesize(request) {
                result = second
            } else {
                try Task.checkCancellation()
                engineReloads += 1
                await unload()
                try? await Task.sleep(for: .milliseconds(150))
                try await loadAndWarmup(kind: kind, useFastDecoder: wantFast, referenceURLOverride: refURL)
                guard let reloadedEngine = enginesByRefKey[refKey] else { throw error }
                do {
                    result = try await reloadedEngine.synthesize(request)
                } catch {
                    logError(error, step: "after reload", text: text)
                    throw error
                }
            }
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
            ditComputeUnits: result.metrics.ditComputeUnits,
            engineReloads: engineReloads
        )

        let cleanedSamples = Self.trimEdgeArtifactsAndFade(
            samples: Self.normalizeIfNeeded(samples: result.samples, sampleRate: result.sampleRate),
            sampleRate: result.sampleRate
        )
        let wavData = IrodoriSpeechEngine.encodeWAV(samples: cleanedSamples, sampleRate: result.sampleRate)

        // Auto-lock the generated voice as a 48kHz reference WAV when >= 0.5s so subsequent phrases
        // and turns maintain consistent speaker identity even without an imported reference file.
        if shouldAutoLock, cleanedSamples.count >= result.sampleRate / 2 {
            Self.saveAutoLockedReference(samples: cleanedSamples, sampleRate: result.sampleRate, signature: signature)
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

    /// Trims low-energy leading/trailing diffusion artifacts (breaths, clicks, trailing hum)
    /// while preserving a natural short margin, and applies smooth fade-in/fade-out ramps.
    private static func trimEdgeArtifactsAndFade(samples: [Float], sampleRate: Int) -> [Float] {
        guard sampleRate >= 8_000, samples.count > sampleRate / 10 else { return samples }

        let windowSize = max(1, sampleRate / 100) // 10ms window
        let windowCount = samples.count / windowSize
        guard windowCount >= 4 else { return samples }

        var rmsValues = [Float](repeating: 0, count: windowCount)
        var peakRMS: Float = 0
        for w in 0..<windowCount {
            let start = w * windowSize
            var sumSq: Float = 0
            for i in start..<(start + windowSize) {
                let s = samples[i]
                sumSq += s * s
            }
            let rms = sqrtf(sumSq / Float(windowSize))
            rmsValues[w] = rms
            if rms > peakRMS { peakRMS = rms }
        }
        guard peakRMS > 1e-4 else { return samples }

        // Threshold at -34 dB below peak RMS (~2%) catches leading/trailing noise & faint clicks.
        let threshold = max(0.004, peakRMS * 0.022)
        var firstActive = 0
        while firstActive < windowCount && rmsValues[firstActive] < threshold {
            firstActive += 1
        }
        var lastActive = windowCount - 1
        while lastActive > firstActive && rmsValues[lastActive] < threshold {
            lastActive -= 1
        }
        guard firstActive < lastActive else { return samples }

        // Keep 15ms lead-in and 30ms tail margin so consonants and natural decay aren't clipped.
        let leadMargin = (sampleRate * 15) / 1000
        let tailMargin = (sampleRate * 30) / 1000
        let startIdx = max(0, firstActive * windowSize - leadMargin)
        let endIdx = min(samples.count, (lastActive + 1) * windowSize + tailMargin)
        guard endIdx > startIdx + (sampleRate / 20) else { return samples }

        var trimmed = Array(samples[startIdx..<endIdx])
        let fadeInSamples = min(trimmed.count / 4, (sampleRate * 8) / 1000)
        let fadeOutSamples = min(trimmed.count / 3, (sampleRate * 18) / 1000)
        if fadeInSamples > 1 {
            for i in 0..<fadeInSamples {
                trimmed[i] *= Float(i) / Float(fadeInSamples)
            }
        }
        if fadeOutSamples > 1 {
            let base = trimmed.count - fadeOutSamples
            for i in 0..<fadeOutSamples {
                trimmed[base + i] *= Float(fadeOutSamples - i) / Float(fadeOutSamples)
            }
        }
        return trimmed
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
