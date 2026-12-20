@preconcurrency import AVFoundation
import CoreMedia
import Darwin
import Foundation
import IrodoriSpeechCpp

struct IrodoriReferenceItem: Identifiable, Codable, Sendable, Equatable {
    enum SourceKind: String, Codable, Sendable {
        case recorded
        case imported

        var label: String {
            switch self {
            case .recorded: return "録音"
            case .imported: return "ファイル"
            }
        }
    }

    let id: UUID
    var name: String
    let fileName: String
    let sourceKind: SourceKind
    let durationSeconds: Double
    let createdAt: Date
}

struct InstalledIrodoriModel: Identifiable, Sendable, Equatable {
    let url: URL
    let size: Int64
    let addedAt: Date

    var id: String { url.lastPathComponent }
    var name: String { url.deletingPathExtension().lastPathComponent }
    var quantTag: String? { HubModelFile.extractQuantTag(from: name) }
    var isMeanFlow: Bool {
        let lower = name.lowercased()
        return lower.contains("-mf") || lower.contains("_mf") || lower.contains("meanflow")
    }
    var isPDD: Bool {
        let lower = name.lowercased()
        return lower.contains("pdd") || lower.contains("2step") || lower.contains("4step")
    }
    var isFastDistilled: Bool { isMeanFlow || isPDD }
    var isSref: Bool { name.lowercased().contains("sref") }
    var fit: ModelMemoryFit { ModelMemoryFit.estimate(sizeBytes: size) }
}

struct IrodoriVoicePreset: Identifiable, Sendable, Equatable {
    let id: String
    let name: String
    let caption: String
    let defaultSeed: Int

    static let all: [IrodoriVoicePreset] = [
        IrodoriVoicePreset(id: "bright_female", name: "明るい女性", caption: "明るくクリアな若い女性の声", defaultSeed: 101),
        IrodoriVoicePreset(id: "calm_female", name: "落ち着いた女性", caption: "落ち着いて優しい大人の女性の声", defaultSeed: 202),
        IrodoriVoicePreset(id: "energetic_girl", name: "元気な女の子", caption: "元気で可愛らしいアニメ風の若い女性の声", defaultSeed: 303),
        IrodoriVoicePreset(id: "gentle_male", name: "優しい男性", caption: "柔らかく丁寧な若い男性の声", defaultSeed: 404),
        IrodoriVoicePreset(id: "deep_narrator", name: "低音ナレーター", caption: "深みのある落ち着いた低音の男性ナレーターの声", defaultSeed: 505),
        IrodoriVoicePreset(id: "announcer", name: "アナウンサー", caption: "ハキハキとした明瞭なアナウンサー風の声", defaultSeed: 606),
        IrodoriVoicePreset(id: "whisper_soft", name: "ささやき風", caption: "少し息混じりで優しくささやくような女性の声", defaultSeed: 707),
    ]
}

struct IrodoriSynthesisConfig: Sendable, Equatable {
    static let voicePresetIDKey = "irodori.voicePresetID"
    static let voiceCaptionKey = "irodori.voiceCaption"
    static let voiceSeedKey = "irodori.voiceSeed"
    static let instructionsKey = "irodori.instructions"
    static let stepsKey = "irodori.steps"
    static let useReferenceVoiceKey = "irodori.useReferenceVoice"

    static let defaultVoicePresetID = "bright_female"
    static let defaultVoiceCaption = "明るくクリアな若い女性の声"
    static let defaultVoiceSeed = 101
    static let defaultInstructions = ""
    /// Default 16 steps gives ~2.5x faster generation on iPhone Metal while preserving natural v5 quality.
    /// 0 means "use the model's built-in default steps" (e.g. 40 for v5, 4-8 for MF).
    static let defaultSteps = 16

    let voicePresetID: String
    let voiceCaption: String
    let voiceSeed: Int
    let instructions: String
    let steps: Int
    let useReferenceVoice: Bool

    static func load(from defaults: UserDefaults = .standard) -> IrodoriSynthesisConfig {
        let presetID = defaults.string(forKey: voicePresetIDKey) ?? defaultVoicePresetID
        let caption = defaults.string(forKey: voiceCaptionKey) ?? defaultVoiceCaption
        let seed = defaults.object(forKey: voiceSeedKey) as? Int ?? defaultVoiceSeed
        let instructions = defaults.string(forKey: instructionsKey) ?? defaultInstructions
        let steps = defaults.object(forKey: stepsKey) as? Int ?? defaultSteps
        let useRef = defaults.object(forKey: useReferenceVoiceKey) as? Bool ?? false
        return IrodoriSynthesisConfig(
            voicePresetID: presetID,
            voiceCaption: caption,
            voiceSeed: max(1, min(999_999, seed)),
            instructions: instructions,
            steps: max(0, min(48, steps)),
            useReferenceVoice: useRef
        )
    }
}

extension SpeechEmotion {
    /// Native acting instruction passed directly to Irodori-TTS v5's Style Caption Encoder.
    var irodoriInstruction: String? {
        switch self {
        case .neutral: return nil
        case .happy: return "明るく嬉しそうに、軽やかなトーンで"
        case .excited: return "とても元気よく、弾むように明るく"
        case .sad: return "少し寂しそうに、落ち着いた低めの声でゆっくりと"
        case .angry: return "少し強めの口調で、はっきりと"
        case .surprised: return "驚いたように、少し高めの声で"
        case .gentle: return "優しく穏やかに、柔らかく"
        }
    }
}

private final class AudioCollectorBox {
    var samples: [Float] = []
    var cancelled = false
}

/// On-device Irodori-TTS v5 engine powered by `speech.cpp v0.20.0` (GGML + Metal).
actor IrodoriSpeechEngine {
    static let directory = URL.applicationSupportDirectory.appending(path: "IrodoriModels")
    static let activeModelKey = "irodori.activeGGUF"
    static let referenceVoiceURL = directory.appending(path: "custom_irodori.voice.gguf")
    static let referenceWavURL = directory.appending(path: "custom_irodori_ref.wav")
    static let referenceWavNameKey = "irodori.referenceWavName"
    static let referenceLibraryURL = directory.appending(path: "reference_library.json")
    static let activeReferenceIDKey = "irodori.activeReferenceID"
    static let autoLockedWavURL = directory.appending(path: "auto_locked_voice.wav")
    static let autoLockedSignatureKey = "irodori.autoLockedSignature"

    private var model: OpaquePointer?
    private var loadedModelID: String?
    private var sampleRate: Int = 48_000
    private var supportedOptions: Set<UInt32> = []
    private var supportsVoiceRecordings = false
    private var customVoiceName: String?
    private var lockedVoiceName: String?
    private var lockedVoiceSignature: String?
    private var nextVoiceSequence = 1

    static func referenceItems() -> [IrodoriReferenceItem] {
        var items: [IrodoriReferenceItem] = []
        if let data = try? Data(contentsOf: referenceLibraryURL),
           let decoded = try? JSONDecoder().decode([IrodoriReferenceItem].self, from: data) {
            items = decoded.filter { FileManager.default.fileExists(atPath: directory.appending(path: $0.fileName).path) }
        }
        // Migrate legacy single reference WAV into library automatically.
        if items.isEmpty {
            let legacy = legacyReferenceWavURL
            if FileManager.default.fileExists(atPath: legacy.path) {
                let dur = wavDurationSeconds(at: legacy)
                let migrated = IrodoriReferenceItem(
                    id: UUID(),
                    name: "登録済み参照音声",
                    fileName: legacy.lastPathComponent,
                    sourceKind: .imported,
                    durationSeconds: dur,
                    createdAt: Date()
                )
                items = [migrated]
                saveReferenceItems(items)
                UserDefaults.standard.set(migrated.id.uuidString, forKey: activeReferenceIDKey)
            }
        }
        return items.sorted { $0.createdAt > $1.createdAt }
    }

    static func saveReferenceItems(_ items: [IrodoriReferenceItem]) {
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        if let data = try? JSONEncoder().encode(items) {
            try? data.write(to: referenceLibraryURL, options: .atomic)
        }
    }

    static var activeReferenceID: UUID? {
        let items = referenceItems()
        if let raw = UserDefaults.standard.string(forKey: activeReferenceIDKey),
           let uuid = UUID(uuidString: raw),
           items.contains(where: { $0.id == uuid }) {
            return uuid
        }
        return items.first?.id
    }

    static func url(for item: IrodoriReferenceItem) -> URL {
        directory.appending(path: (item.fileName as NSString).lastPathComponent)
    }

    private static var legacyReferenceWavURL: URL {
        if let name = UserDefaults.standard.string(forKey: referenceWavNameKey), !name.isEmpty {
            let candidate = directory.appending(path: (name as NSString).lastPathComponent)
            if FileManager.default.fileExists(atPath: candidate.path) {
                return candidate
            }
        }
        return referenceWavURL
    }

    static var currentReferenceWavURL: URL {
        let items = referenceItems()
        if let activeID = activeReferenceID,
           let matched = items.first(where: { $0.id == activeID }) {
            return url(for: matched)
        }
        if let first = items.first {
            return url(for: first)
        }
        return legacyReferenceWavURL
    }

    private static func wavDurationSeconds(at url: URL) -> Double {
        if let file = try? AVAudioFile(forReading: url), file.processingFormat.sampleRate > 0 {
            return Double(file.length) / file.processingFormat.sampleRate
        }
        return 0
    }

    static var activeModelURL: URL? {
        guard let name = UserDefaults.standard.string(forKey: activeModelKey), !name.isEmpty else {
            return registeredModels().first?.url
        }
        let candidate = directory.appending(path: (name as NSString).lastPathComponent)
        if FileManager.default.fileExists(atPath: candidate.path) {
            return candidate
        }
        return registeredModels().first?.url
    }

    static var hasReferenceVoice: Bool {
        FileManager.default.fileExists(atPath: referenceVoiceURL.path)
            || FileManager.default.fileExists(atPath: currentReferenceWavURL.path)
    }

    static func registeredModels() -> [InstalledIrodoriModel] {
        let keys: [URLResourceKey] = [.fileSizeKey, .isRegularFileKey, .creationDateKey, .contentModificationDateKey]
        let files = (try? FileManager.default.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: keys,
            options: [.skipsHiddenFiles]
        )) ?? []
        return files.compactMap { url -> InstalledIrodoriModel? in
            let name = url.lastPathComponent.lowercased()
            guard name.hasSuffix(".gguf"), !name.hasSuffix(".voice.gguf"),
                  let values = try? url.resourceValues(forKeys: Set(keys)),
                  values.isRegularFile == true, let size = values.fileSize else { return nil }
            let added = values.creationDate ?? values.contentModificationDate ?? .distantPast
            return InstalledIrodoriModel(url: url, size: Int64(size), addedAt: added)
        }.sorted { $0.addedAt > $1.addedAt }
    }

    static func install(_ source: URL, name: String? = nil, move: Bool = false) throws -> InstalledIrodoriModel {
        let scoped = source.startAccessingSecurityScopedResource()
        defer { if scoped { source.stopAccessingSecurityScopedResource() } }
        let basename = ((name ?? source.lastPathComponent) as NSString).lastPathComponent
        guard (basename as NSString).pathExtension.lowercased() == "gguf", !basename.hasPrefix(".") else {
            throw ConversationError.message("Irodori-TTS用のGGUFファイルを選んでください")
        }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        var destination = directory.appending(path: basename)
        if FileManager.default.fileExists(atPath: destination.path) {
            let stem = (basename as NSString).deletingPathExtension
            destination = directory.appending(path: stem + "-" + UUID().uuidString.prefix(6) + ".gguf")
        }
        let staging = directory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: staging) }
        if move {
            try FileManager.default.moveItem(at: source, to: staging)
        } else {
            try FileManager.default.copyItem(at: source, to: staging)
        }
        let header = try FileHandle(forReadingFrom: staging)
        defer { try? header.close() }
        guard try header.read(upToCount: 4) == Data("GGUF".utf8) else {
            throw ConversationError.message("有効なGGUFファイルではありません")
        }
        try FileManager.default.moveItem(at: staging, to: destination)
        let size = (try? destination.resourceValues(forKeys: [.fileSizeKey]).fileSize).map(Int64.init) ?? 0
        UserDefaults.standard.set(destination.lastPathComponent, forKey: activeModelKey)
        return InstalledIrodoriModel(url: destination, size: size, addedAt: Date())
    }

    static func delete(_ model: InstalledIrodoriModel) throws {
        if FileManager.default.fileExists(atPath: model.url.path) {
            try FileManager.default.removeItem(at: model.url)
        }
        if UserDefaults.standard.string(forKey: activeModelKey) == model.id {
            UserDefaults.standard.removeObject(forKey: activeModelKey)
        }
    }

    func loadedModelIdentifier() -> String? {
        loadedModelID
    }

    func unload() {
        if let model {
            speech_model_free(model)
        }
        model = nil
        loadedModelID = nil
        supportedOptions.removeAll()
        supportsVoiceRecordings = false
        customVoiceName = nil
        lockedVoiceName = nil
        lockedVoiceSignature = nil
        nextVoiceSequence = 1
    }

    private static func performanceCoreCount() -> Int {
        var count: Int32 = 0
        var size = MemoryLayout<Int32>.size
        if sysctlbyname("hw.perflevel0.physicalcpu", &count, &size, nil, 0) == 0, count > 0 {
            return Int(count)
        }
        return max(2, ProcessInfo.processInfo.activeProcessorCount / 2)
    }

    func load(modelURL: URL) throws {
        if loadedModelID == modelURL.lastPathComponent, model != nil {
            return
        }
        unload()
        guard FileManager.default.fileExists(atPath: modelURL.path) else {
            throw ConversationError.message("Irodori-TTS の GGUF モデルが見つかりません")
        }

        // Query actual Apple Silicon P-core count to avoid E-core synchronization stalls with Metal.
        let pCoreThreads = Int32(max(2, min(4, Self.performanceCoreCount())))
        var params: OpaquePointer?
        if speech_load_params_new(&params) == IRODORI_SPEECH_OK, let params {
            _ = speech_load_params_set_threads(params, pCoreThreads)
            #if !targetEnvironment(simulator)
            _ = "MTL0".withCString { speech_load_params_set_device(params, $0) }
            #endif
        }
        defer { if let params { speech_load_params_free(params) } }

        var loaded: OpaquePointer?
        var status = modelURL.path.withCString { pathPtr in
            speech_model_load(pathPtr, params, &loaded)
        }
        if status != IRODORI_SPEECH_OK || loaded == nil {
            // Fallback to library default device selection if MTL0 was unavailable.
            status = modelURL.path.withCString { pathPtr in
                speech_model_load(pathPtr, nil, &loaded)
            }
        }
        guard status == IRODORI_SPEECH_OK, let loaded else {
            let reason = speech_last_error().map { String(cString: $0) } ?? "unknown error"
            throw ConversationError.message("Irodori-TTS モデルをロードできません: \(reason)")
        }

        var info: OpaquePointer?
        var detectedRate = 48_000
        var options: Set<UInt32> = []
        var canUseWavVoices = false
        if speech_model_get_info(loaded, &info) == IRODORI_SPEECH_OK, let info {
            let sr = Int(speech_model_info_sample_rate(info))
            if sr >= 8_000 { detectedRate = sr }
            canUseWavVoices = (speech_model_info_voice_recordings(info) != 0)
            let count = speech_model_info_option_count(info)
            for idx in 0..<count {
                let opt = speech_model_info_option(info, idx)
                options.insert(opt.rawValue)
            }
            speech_model_info_free(info)
        }

        self.model = loaded
        self.loadedModelID = modelURL.lastPathComponent
        self.sampleRate = detectedRate
        self.supportedOptions = options
        self.supportsVoiceRecordings = canUseWavVoices
        self.customVoiceName = nil
        self.lockedVoiceName = nil
        self.lockedVoiceSignature = nil
        self.nextVoiceSequence = 1

        // Attach pre-built custom reference voice if present, and restore auto-locked voice if matching.
        attachCustomVoiceIfAvailable()
        restoreAutoLockedVoiceIfMatching()
    }

    private static func voiceSignature(for config: IrodoriSynthesisConfig) -> String {
        let caption = config.voiceCaption.trimmingCharacters(in: .whitespacesAndNewlines)
        return "\(caption)|\(config.voiceSeed)"
    }

    private func restoreAutoLockedVoiceIfMatching() {
        guard let model, supportsVoiceRecordings else { return }
        let config = IrodoriSynthesisConfig.load()
        let expectedSig = Self.voiceSignature(for: config)
        guard UserDefaults.standard.string(forKey: Self.autoLockedSignatureKey) == expectedSig,
              FileManager.default.fileExists(atPath: Self.autoLockedWavURL.path) else {
            return
        }
        let name = "auto_\(nextVoiceSequence)"
        let status = name.withCString { namePtr in
            Self.autoLockedWavURL.path.withCString { pathPtr in
                speech_voice_add(model, namePtr, pathPtr)
            }
        }
        if status == IRODORI_SPEECH_OK {
            nextVoiceSequence += 1
            lockedVoiceName = name
            lockedVoiceSignature = expectedSig
        }
    }

    private func lockGeneratedVoice(wavData: Data, signature: String) {
        guard let model, supportsVoiceRecordings else { return }
        do {
            try FileManager.default.createDirectory(at: Self.directory, withIntermediateDirectories: true)
            try wavData.write(to: Self.autoLockedWavURL, options: .atomic)
            let name = "auto_\(nextVoiceSequence)"
            let status = name.withCString { namePtr in
                Self.autoLockedWavURL.path.withCString { pathPtr in
                    speech_voice_add(model, namePtr, pathPtr)
                }
            }
            if status == IRODORI_SPEECH_OK {
                nextVoiceSequence += 1
                lockedVoiceName = name
                lockedVoiceSignature = signature
                UserDefaults.standard.set(signature, forKey: Self.autoLockedSignatureKey)
            }
        } catch {
            // Non-fatal: continue with voice_caption fallback if disk write fails.
        }
    }

    private func attachCustomVoiceIfAvailable() {
        guard let model, customVoiceName == nil else { return }
        if FileManager.default.fileExists(atPath: Self.referenceVoiceURL.path) {
            let name = "custom_\(nextVoiceSequence)"
            let status = name.withCString { namePtr in
                Self.referenceVoiceURL.path.withCString { pathPtr in
                    speech_voice_add(model, namePtr, pathPtr)
                }
            }
            if status == IRODORI_SPEECH_OK {
                nextVoiceSequence += 1
                customVoiceName = name
            }
        }
    }

    /// Converts an arbitrary user audio or video file (WAV/M4A/MP3/MP4/MOV) into a 48kHz mono WAV
    /// stored under a unique filename in the reference library and activates it.
    @discardableResult
    static func addReferenceToLibrary(
        from sourceURL: URL,
        displayName: String,
        sourceKind: IrodoriReferenceItem.SourceKind
    ) async throws -> IrodoriReferenceItem {
        let scoped = sourceURL.startAccessingSecurityScopedResource()
        defer { if scoped { sourceURL.stopAccessingSecurityScopedResource() } }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)

        let samples: [Float]
        do {
            samples = try extractAudioSamplesViaAudioFile(from: sourceURL, targetSampleRate: 48_000, maxSeconds: 15.0)
        } catch {
            samples = try await extractAudioSamplesViaAssetReader(from: sourceURL, targetSampleRate: 48_000, maxSeconds: 15.0)
        }
        guard !samples.isEmpty else {
            throw ConversationError.message("参照音声が空です")
        }
        let wavData = encodeWAV(samples: samples, sampleRate: 48_000)
        let id = UUID()
        let newName = "ref_\(id.uuidString.prefix(8)).wav"
        let newURL = directory.appending(path: newName)
        try wavData.write(to: newURL, options: .atomic)

        let duration = Double(samples.count) / 48_000.0
        let item = IrodoriReferenceItem(
            id: id,
            name: displayName,
            fileName: newName,
            sourceKind: sourceKind,
            durationSeconds: duration,
            createdAt: Date()
        )
        var items = referenceItems()
        items.insert(item, at: 0)
        saveReferenceItems(items)
        UserDefaults.standard.set(id.uuidString, forKey: activeReferenceIDKey)
        UserDefaults.standard.set(newName, forKey: referenceWavNameKey)
        return item
    }

    /// Rebuilds the `speech.cpp` `.voice.gguf` speaker embedding from an already saved 48kHz WAV.
    func rebuildVoiceEmbedding(from wavURL: URL, modelURL: URL) throws {
        let status = modelURL.path.withCString { mPtr in
            wavURL.path.withCString { refPtr in
                Self.referenceVoiceURL.path.withCString { outPtr in
                    speech_voice_make(mPtr, refPtr, outPtr, nil)
                }
            }
        }
        guard status == IRODORI_SPEECH_OK else {
            let reason = speech_last_error().map { String(cString: $0) } ?? "unknown error"
            throw ConversationError.message("参照音声の解析に失敗しました: \(reason)")
        }
        customVoiceName = nil
        attachCustomVoiceIfAvailable()
    }

    /// Converts an arbitrary user audio or video file (WAV/M4A/MP3/MP4/MOV) into a 48kHz mono WAV and builds a
    /// `speech.cpp` `.voice.gguf` speaker embedding for zero-shot Japanese voice cloning.
    @discardableResult
    func registerReferenceVoice(
        from sourceURL: URL,
        displayName: String,
        sourceKind: IrodoriReferenceItem.SourceKind,
        modelURL: URL?
    ) async throws -> IrodoriReferenceItem {
        let item = try await Self.addReferenceToLibrary(from: sourceURL, displayName: displayName, sourceKind: sourceKind)
        if let modelURL {
            try rebuildVoiceEmbedding(from: Self.url(for: item), modelURL: modelURL)
        }
        UserDefaults.standard.set(true, forKey: IrodoriSynthesisConfig.useReferenceVoiceKey)
        return item
    }

    func deleteReferenceItem(_ item: IrodoriReferenceItem, modelURL: URL?) throws {
        var items = Self.referenceItems()
        items.removeAll { $0.id == item.id }
        try? FileManager.default.removeItem(at: Self.url(for: item))
        Self.saveReferenceItems(items)

        if let next = items.first {
            UserDefaults.standard.set(next.id.uuidString, forKey: Self.activeReferenceIDKey)
            UserDefaults.standard.set(next.fileName, forKey: Self.referenceWavNameKey)
            if let modelURL {
                try? rebuildVoiceEmbedding(from: Self.url(for: next), modelURL: modelURL)
            }
        } else {
            clearReferenceVoice()
        }
    }

    func selectReferenceItem(_ item: IrodoriReferenceItem, modelURL: URL?) throws {
        let wavURL = Self.url(for: item)
        guard FileManager.default.fileExists(atPath: wavURL.path) else {
            throw ConversationError.message("参照音声ファイルが見つかりません")
        }
        UserDefaults.standard.set(item.id.uuidString, forKey: Self.activeReferenceIDKey)
        UserDefaults.standard.set(item.fileName, forKey: Self.referenceWavNameKey)
        if let modelURL {
            try rebuildVoiceEmbedding(from: wavURL, modelURL: modelURL)
        }
        UserDefaults.standard.set(true, forKey: IrodoriSynthesisConfig.useReferenceVoiceKey)
    }

    private static func extractAudioSamplesViaAudioFile(
        from sourceURL: URL,
        targetSampleRate: Double,
        maxSeconds: Double
    ) throws -> [Float] {
        let inputFile = try AVAudioFile(forReading: sourceURL)
        guard let targetFormat = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: targetSampleRate,
            channels: 1,
            interleaved: false
        ) else {
            throw ConversationError.message("参照音声フォーマットを初期化できません")
        }
        guard let converter = AVAudioConverter(from: inputFile.processingFormat, to: targetFormat) else {
            throw ConversationError.message("参照音声の変換器を初期化できません")
        }
        let maxInputFrames = min(
            AVAudioFrameCount(inputFile.length),
            AVAudioFrameCount(inputFile.processingFormat.sampleRate * maxSeconds)
        )
        guard maxInputFrames > 0,
              let inputBuffer = AVAudioPCMBuffer(pcmFormat: inputFile.processingFormat, frameCapacity: maxInputFrames) else {
            throw ConversationError.message("参照音声が空です")
        }
        try inputFile.read(into: inputBuffer, frameCount: maxInputFrames)

        let ratio = targetFormat.sampleRate / inputFile.processingFormat.sampleRate
        let outCapacity = AVAudioFrameCount(ceil(Double(inputBuffer.frameLength) * ratio)) + 1024
        guard let outputBuffer = AVAudioPCMBuffer(pcmFormat: targetFormat, frameCapacity: outCapacity) else {
            throw ConversationError.message("参照音声バッファを確保できません")
        }
        var consumed = false
        var convError: NSError?
        converter.convert(to: outputBuffer, error: &convError) { _, outStatus in
            if consumed {
                outStatus.pointee = .endOfStream
                return nil
            }
            consumed = true
            outStatus.pointee = .haveData
            return inputBuffer
        }
        if let convError { throw convError }
        guard let chData = outputBuffer.floatChannelData?[0], outputBuffer.frameLength > 0 else {
            throw ConversationError.message("参照音声の変換に失敗しました")
        }
        return Array(UnsafeBufferPointer(start: chData, count: Int(outputBuffer.frameLength)))
    }

    private static func extractAudioSamplesViaAssetReader(
        from sourceURL: URL,
        targetSampleRate: Double,
        maxSeconds: Double
    ) async throws -> [Float] {
        let asset = AVURLAsset(url: sourceURL)
        let audioTracks = try await asset.loadTracks(withMediaType: .audio)
        guard let track = audioTracks.first else {
            throw ConversationError.message("このファイルには音声トラックが見つかりません")
        }
        let reader = try AVAssetReader(asset: asset)
        reader.timeRange = CMTimeRange(
            start: .zero,
            duration: CMTime(seconds: maxSeconds, preferredTimescale: 48_000)
        )
        let outputSettings: [String: Any] = [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVSampleRateKey: targetSampleRate,
            AVNumberOfChannelsKey: 1,
            AVLinearPCMBitDepthKey: 32,
            AVLinearPCMIsFloatKey: true,
            AVLinearPCMIsBigEndianKey: false,
            AVLinearPCMIsNonInterleaved: false,
        ]
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: outputSettings)
        output.alwaysCopiesSampleData = false
        guard reader.canAdd(output) else {
            throw ConversationError.message("動画/音声ファイルの読み込みを開始できません")
        }
        reader.add(output)
        guard reader.startReading() else {
            let reason = reader.error?.localizedDescription ?? "unknown error"
            throw ConversationError.message("参照音声の読み込みに失敗しました: \(reason)")
        }

        let maxSamples = Int(targetSampleRate * maxSeconds)
        var samples: [Float] = []
        samples.reserveCapacity(min(maxSamples, Int(targetSampleRate * 5)))

        while reader.status == .reading && samples.count < maxSamples {
            guard let sampleBuffer = output.copyNextSampleBuffer() else { break }
            defer { CMSampleBufferInvalidate(sampleBuffer) }
            guard let blockBuffer = CMSampleBufferGetDataBuffer(sampleBuffer) else { continue }
            var length = 0
            var dataPointer: UnsafeMutablePointer<CChar>?
            let status = CMBlockBufferGetDataPointer(
                blockBuffer,
                atOffset: 0,
                lengthAtOffsetOut: nil,
                totalLengthOut: &length,
                dataPointerOut: &dataPointer
            )
            guard status == kCMBlockBufferNoErr, let dataPointer, length >= MemoryLayout<Float>.size else {
                continue
            }
            let floatCount = length / MemoryLayout<Float>.size
            let remaining = maxSamples - samples.count
            let copyCount = min(floatCount, remaining)
            let rawPtr = UnsafeRawPointer(dataPointer).assumingMemoryBound(to: Float.self)
            samples.append(contentsOf: UnsafeBufferPointer(start: rawPtr, count: copyCount))
        }

        if reader.status == .failed {
            let reason = reader.error?.localizedDescription ?? "unknown error"
            throw ConversationError.message("参照音声の抽出に失敗しました: \(reason)")
        }
        return samples
    }

    func clearReferenceVoice() {
        for item in Self.referenceItems() {
            try? FileManager.default.removeItem(at: Self.url(for: item))
        }
        try? FileManager.default.removeItem(at: Self.referenceLibraryURL)
        try? FileManager.default.removeItem(at: Self.referenceVoiceURL)
        try? FileManager.default.removeItem(at: Self.referenceWavURL)
        UserDefaults.standard.removeObject(forKey: Self.activeReferenceIDKey)
        UserDefaults.standard.removeObject(forKey: Self.referenceWavNameKey)
        customVoiceName = nil
        UserDefaults.standard.set(false, forKey: IrodoriSynthesisConfig.useReferenceVoiceKey)
    }

    func synthesize(text: String, emotion: SpeechEmotion = .neutral) throws -> Data {
        guard let modelURL = Self.activeModelURL else {
            throw ConversationError.message("「モデル」タブ → TTS から Irodori-TTS v5 の GGUF モデルを取得してください")
        }
        try load(modelURL: modelURL)
        guard let model else {
            throw ConversationError.message("Irodori-TTS モデルがロードされていません")
        }
        attachCustomVoiceIfAvailable()

        let config = IrodoriSynthesisConfig.load()
        var request: OpaquePointer?
        guard speech_request_new(model, &request) == IRODORI_SPEECH_OK, let request else {
            let reason = speech_last_error().map { String(cString: $0) } ?? "unknown error"
            throw ConversationError.message("Irodori-TTS リクエストを初期化できません: \(reason)")
        }
        defer { speech_request_free(request) }

        let setTextStatus = text.withCString { speech_request_set_text(request, $0) }
        guard setTextStatus == IRODORI_SPEECH_OK else {
            let reason = speech_last_error().map { String(cString: $0) } ?? "unknown error"
            throw ConversationError.message("読み上げテキストの設定に失敗しました: \(reason)")
        }

        // Voice selection priority:
        // 1. User-imported zero-shot reference voice ("custom")
        // 2. Auto-locked speaker voice from the first generation of this (caption, seed) pair
        //    -> guarantees 100% consistent speaker timbre across all phrases, text lengths, and turns.
        // 3. Initial generation via voice_caption + fixed seed (then auto-locked for subsequent calls)
        let signature = Self.voiceSignature(for: config)
        var shouldAutoLockAfterGeneration = false

        if config.useReferenceVoice, let customVoiceName {
            if supportedOptions.contains(IRODORI_SPEECH_OPT_VOICE.rawValue) {
                _ = customVoiceName.withCString { speech_request_set_string(request, IRODORI_SPEECH_OPT_VOICE, $0) }
            }
        } else if supportsVoiceRecordings, lockedVoiceSignature == signature, let voiceName = lockedVoiceName {
            if supportedOptions.contains(IRODORI_SPEECH_OPT_VOICE.rawValue) {
                _ = voiceName.withCString { speech_request_set_string(request, IRODORI_SPEECH_OPT_VOICE, $0) }
            }
        } else {
            // Clear stale lock if user changed caption or seed.
            if lockedVoiceSignature != signature {
                lockedVoiceName = nil
                lockedVoiceSignature = nil
            }
            if supportedOptions.contains(IRODORI_SPEECH_OPT_VOICE.rawValue) {
                _ = "none".withCString { speech_request_set_string(request, IRODORI_SPEECH_OPT_VOICE, $0) }
            }
            let caption = config.voiceCaption.trimmingCharacters(in: .whitespacesAndNewlines)
            if !caption.isEmpty && supportedOptions.contains(IRODORI_SPEECH_OPT_VOICE_CAPTION.rawValue) {
                _ = caption.withCString { speech_request_set_string(request, IRODORI_SPEECH_OPT_VOICE_CAPTION, $0) }
            }
            shouldAutoLockAfterGeneration = supportsVoiceRecordings
        }

        // Acting instructions: combine user instructions + native emotion cue when emotion prosody is enabled
        var instructionParts: [String] = []
        let baseInstruction = config.instructions.trimmingCharacters(in: .whitespacesAndNewlines)
        if !baseInstruction.isEmpty { instructionParts.append(baseInstruction) }
        if SpeechEmotion.isProsodyEnabled, let emotionCue = emotion.irodoriInstruction {
            instructionParts.append(emotionCue)
        }
        let mergedInstructions = instructionParts.joined(separator: "。")
        if !mergedInstructions.isEmpty && supportedOptions.contains(IRODORI_SPEECH_OPT_INSTRUCTIONS.rawValue) {
            _ = mergedInstructions.withCString { speech_request_set_string(request, IRODORI_SPEECH_OPT_INSTRUCTIONS, $0) }
        }

        // Pin RNG seed so speaker timbre stays consistent across phrases and turns.
        if supportedOptions.contains(IRODORI_SPEECH_OPT_SEED.rawValue) {
            _ = speech_request_set_int(request, IRODORI_SPEECH_OPT_SEED, Int64(config.voiceSeed))
        }

        // Diffusion steps override (0 = model default).
        // For MeanFlow (-MF) and DeNA PDD (2step/4step) distilled models, avoid overriding with the
        // 16-step non-distilled default so they stay at their fast built-in step counts (2-8 steps).
        let loadedLower = (loadedModelID ?? "").lowercased()
        let isFastDistilledModel = loadedLower.contains("-mf")
            || loadedLower.contains("_mf")
            || loadedLower.contains("meanflow")
            || loadedLower.contains("pdd")
            || loadedLower.contains("2step")
            || loadedLower.contains("4step")
        let effectiveSteps: Int
        if isFastDistilledModel && config.steps == IrodoriSynthesisConfig.defaultSteps {
            effectiveSteps = 0
        } else {
            effectiveSteps = config.steps
        }
        if effectiveSteps > 0 && supportedOptions.contains(IRODORI_SPEECH_OPT_STEPS.rawValue) {
            _ = speech_request_set_int(request, IRODORI_SPEECH_OPT_STEPS, Int64(effectiveSteps))
        }

        let collector = AudioCollectorBox()
        let userData = Unmanaged.passUnretained(collector).toOpaque()
        let callback: irodori_speech_audio_callback = { samples, count, ptr in
            guard let ptr, let samples, count > 0 else { return 0 }
            let box = Unmanaged<AudioCollectorBox>.fromOpaque(ptr).takeUnretainedValue()
            if Task.isCancelled {
                box.cancelled = true
                return 1
            }
            box.samples.append(contentsOf: UnsafeBufferPointer(start: samples, count: count))
            return 0
        }

        let synthStatus = speech_synthesize(request, callback, userData)
        if collector.cancelled || synthStatus == IRODORI_SPEECH_CANCELLED {
            throw CancellationError()
        }
        guard synthStatus == IRODORI_SPEECH_OK, !collector.samples.isEmpty else {
            let reason = speech_last_error().map { String(cString: $0) } ?? "音声が空です"
            throw ConversationError.message("Irodori-TTS 合成に失敗しました: \(reason)")
        }
        let wavData = Self.encodeWAV(samples: collector.samples, sampleRate: sampleRate)
        // Auto-lock the generated voice as an in-memory speaker reference when >= 0.5s of audio
        // so subsequent phrases and turns keep the exact same speaker voice regardless of text length.
        if shouldAutoLockAfterGeneration, collector.samples.count >= sampleRate / 2 {
            lockGeneratedVoice(wavData: wavData, signature: signature)
        }
        return wavData
    }

    static func encodeWAV(samples: [Float], sampleRate: Int) -> Data {
        let dataBytes = samples.count * 2
        var wav = Data(capacity: 44 + dataBytes)
        func appendLE16(_ v: UInt16) {
            var le = v.littleEndian
            wav.append(Data(bytes: &le, count: 2))
        }
        func appendLE32(_ v: UInt32) {
            var le = v.littleEndian
            wav.append(Data(bytes: &le, count: 4))
        }
        wav.append(contentsOf: "RIFF".utf8)
        appendLE32(UInt32(36 + dataBytes))
        wav.append(contentsOf: "WAVE".utf8)
        wav.append(contentsOf: "fmt ".utf8)
        appendLE32(16)
        appendLE16(1) // PCM
        appendLE16(1) // mono
        appendLE32(UInt32(sampleRate))
        appendLE32(UInt32(sampleRate * 2))
        appendLE16(2)
        appendLE16(16)
        wav.append(contentsOf: "data".utf8)
        appendLE32(UInt32(dataBytes))

        var pcm16 = [Int16](repeating: 0, count: samples.count)
        for i in 0..<samples.count {
            let clamped = max(-1.0, min(1.0, samples[i]))
            pcm16[i] = Int16((clamped * 32767.0).rounded()).littleEndian
        }
        pcm16.withUnsafeBufferPointer { buf in
            wav.append(UnsafeBufferPointer(start: UnsafeRawPointer(buf.baseAddress!).assumingMemoryBound(to: UInt8.self), count: dataBytes))
        }
        return wav
    }
}
