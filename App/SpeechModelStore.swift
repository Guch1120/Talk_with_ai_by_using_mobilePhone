import AVFoundation
import Combine
import FluidAudio
import Foundation
import IrodoriTTSV5
import WhisperKit

func isWhisperModelEnglishOnly(_ name: String) -> Bool {
    let lower = name.lowercased()
    return lower.contains("distil-whisper")
        || lower.hasSuffix(".en")
        || lower.contains(".en_")
        || lower.contains(".en-")
        || lower.contains("_en_")
        || lower.contains("-en-")
        || lower.contains("english")
}

struct WhisperVariant: Identifiable, Sendable, Equatable {
    let repository: String
    let folder: String
    var id: String { repository + "/" + folder }
    var isEnglishOnly: Bool { isWhisperModelEnglishOnly(folder) }
}

struct InstalledWhisperModel: Identifiable, Sendable, Equatable {
    let id: String
    let relativePath: String
    let size: Int64

    var displayName: String {
        id.split(separator: "/").last.map(String.init) ?? id
    }

    var repository: String {
        let parts = id.split(separator: "/")
        guard parts.count >= 2 else { return id }
        return parts.prefix(2).joined(separator: "/")
    }

    var isEnglishOnly: Bool {
        isWhisperModelEnglishOnly(displayName)
    }
}

enum SynthesisEngine: String, CaseIterable, Identifiable, Codable {
    case apple = "iPhone標準"
    case kokoroJapanese = "Kokoro 日本語"
    case kokoroEnglish = "Kokoro 英語"
    case pocketClone = "PocketTTS 複製音声（英語）"
    case irodoriV5 = "Irodori-TTS v5"
    case irodoriCoreML = "Irodori-TTS CoreML"

    var id: String { rawValue }

    var subtitle: String {
        switch self {
        case .apple: return "オフライン・軽量・追加ダウンロード不要"
        case .kokoroJapanese: return "高品質な日本語ニューラル音声（Core ML）"
        case .kokoroEnglish: return "高品質な英語ニューラル音声（Core ML）"
        case .pocketClone: return "参照音声から複製した声で英語合成"
        case .irodoriV5: return "高品質日本語ニューラル音声・声質指定＆ゼロショット複製対応（speech.cpp / Metal）"
        case .irodoriCoreML: return "超高速・省メモリ日本語音声（DeNA PDD2 + ANE / Fast Decoder 24kHz 対応）"
        }
    }

    var isBuiltIn: Bool { self == .apple }
}

enum CoreMLDownloadItem: Equatable, Hashable, Sendable {
    case model(IrodoriV5ModelKind)
    case fastDecoder

    var title: String {
        switch self {
        case .model(let kind): return IrodoriCoreMLEngine.displayName(for: kind)
        case .fastDecoder: return "Fast Decoder (24 kHz ANE)"
        }
    }
}

@MainActor
final class SpeechModelStore: ObservableObject {
    @Published private(set) var transcriptionModel: String? = UserDefaults.standard.string(forKey: "asr.label")
    @Published private(set) var synthesisEngine = SynthesisEngine(
        rawValue: UserDefaults.standard.string(forKey: "tts.engine") ?? ""
    ) ?? .apple
    @Published private(set) var downloadProgress: ModelDownloadProgress?
    @Published private(set) var status = ""
    @Published private(set) var isPreparing = false
    @Published private(set) var loadingOverlayTitle: String?
    @Published private(set) var loadingOverlayDetail: String?
    @Published private(set) var loadingOverlayProgress: Double?
    @Published private(set) var loadingOverlayEstimatedSeconds: Double?
    @Published private(set) var loadingOverlayStartedAt: Date?
    @Published private(set) var isASRLoaded = false
    @Published private(set) var isTTSLoaded = false
    @Published private(set) var installedWhisperModels: [InstalledWhisperModel] = []
    @Published private(set) var installedIrodoriModels: [InstalledIrodoriModel] = []
    @Published private(set) var activeIrodoriModelID: String?
    @Published private(set) var installedCoreMLModels: [IrodoriV5ModelKind] = []
    @Published private(set) var activeCoreMLModel: IrodoriV5ModelKind = IrodoriCoreMLEngine.preferredKind
    @Published private(set) var isCoreMLFastDecoderInstalled = false
    @Published private(set) var useCoreMLFastDecoder: Bool = IrodoriCoreMLEngine.preferredUseFastDecoder
    @Published private(set) var coreMLCompactMemory: Bool = IrodoriCoreMLEngine.preferredCompactMemory
    @Published private(set) var hasClonedVoice = false
    @Published private(set) var hasIrodoriReferenceVoice = false
    @Published private(set) var irodoriReferenceItems: [IrodoriReferenceItem] = []
    @Published private(set) var activeIrodoriReferenceID: UUID?
    @Published private(set) var isIrodoriLoaded = false
    @Published private(set) var isIrodoriCoreMLLoaded = false
    @Published private(set) var cachedCoreMLSpeakerCount = 0
    @Published private(set) var coreMLDownloadQueue: [CoreMLDownloadItem] = []
    @Published private(set) var activeCoreMLDownloadItem: CoreMLDownloadItem?
    @Published private(set) var lastCoreMLMetricsSummary: String?
    @Published private(set) var lastCoreMLMetricsDetail: IrodoriCoreMLMetricsSummary?
    private(set) var coreMLErrorLog: [String] = []

    private static let root = URL.applicationSupportDirectory.appending(path: "SpeechModels")
    private static let installedWhisperKey = "asr.installedMap"
    private static let voiceFile = root.appending(path: "custom_audio_prompt.bin")

    private var whisper: WhisperKit?
    private var kokoro: KokoroAneManager?
    private var pocket: PocketTtsManager?
    private var warmupAudioPlayer: AVAudioPlayer?
    private var announcementTask: Task<Void, Never>?
    private var clonedVoice: PocketTtsVoiceData?
    private let irodoriEngine = IrodoriSpeechEngine()
    private let irodoriCoreMLEngine = IrodoriCoreMLEngine()
    private var activeIrodoriDownloader: ResumableFileDownloader?

    init() {
        refreshInstalled()
    }

    var activeASRDisplayName: String {
        guard let transcriptionModel else { return "iPhone標準（オンデバイス）" }
        return transcriptionModel.split(separator: "/").last.map(String.init) ?? transcriptionModel
    }

    var activeTTSDisplayName: String {
        if synthesisEngine == .irodoriCoreML {
            let dec = (useCoreMLFastDecoder && isCoreMLFastDecoderInstalled) ? "Fast 24kHz" : "48kHz"
            return "Irodori CoreML (\(activeCoreMLModel.label) · \(dec))"
        }
        if synthesisEngine == .irodoriV5,
           let activeID = activeIrodoriModelID,
           let model = installedIrodoriModels.first(where: { $0.id == activeID }) {
            return "Irodori v5 (\(model.name))"
        }
        return synthesisEngine.rawValue
    }

    var isActiveASREnglishOnly: Bool {
        guard let transcriptionModel else { return false }
        return isWhisperModelEnglishOnly(transcriptionModel)
    }

    var needsASRLoad: Bool {
        transcriptionModel != nil && !isASRLoaded
    }

    var needsTTSLoad: Bool {
        !synthesisEngine.isBuiltIn && !isTTSLoaded
    }

    /// Converts an absolute URL under `SpeechModels` into a container-independent relative path.
    private static func toRelativePath(_ url: URL) -> String {
        let rootPath = root.standardizedFileURL.path
        let targetPath = url.standardizedFileURL.path
        if targetPath.hasPrefix(rootPath + "/") {
            return String(targetPath.dropFirst(rootPath.count + 1))
        }
        if let range = targetPath.range(of: "/SpeechModels/") {
            return String(targetPath[range.upperBound...])
        }
        return targetPath
    }

    /// Resolves a stored relative path or migrates a legacy absolute sandbox path after app updates.
    private static func resolveWhisperFolder(_ stored: String?, label: String? = nil) -> URL? {
        let fm = FileManager.default
        if let stored, !stored.isEmpty {
            if !stored.hasPrefix("/") {
                let candidate = root.appending(path: stored)
                if fm.fileExists(atPath: candidate.path) {
                    return candidate
                }
            } else {
                if fm.fileExists(atPath: stored) {
                    return URL(fileURLWithPath: stored)
                }
                if let range = stored.range(of: "/SpeechModels/") {
                    let relative = String(stored[range.upperBound...])
                    let migrated = root.appending(path: relative)
                    if fm.fileExists(atPath: migrated.path) {
                        return migrated
                    }
                }
            }
        }
        if let label, !label.isEmpty {
            let conventional = root.appending(path: "models/" + label)
            if fm.fileExists(atPath: conventional.path) {
                return conventional
            }
        }
        return nil
    }

    func refreshInstalled() {
        hasClonedVoice = FileManager.default.fileExists(atPath: Self.voiceFile.path)
        installedIrodoriModels = IrodoriSpeechEngine.registeredModels()
        activeIrodoriModelID = IrodoriSpeechEngine.activeModelURL?.lastPathComponent
        installedCoreMLModels = irodoriCoreMLEngine.installedModels()
        let preferredCoreML = IrodoriCoreMLEngine.preferredKind
        activeCoreMLModel = installedCoreMLModels.contains(preferredCoreML)
            ? preferredCoreML
            : (installedCoreMLModels.first ?? preferredCoreML)
        isCoreMLFastDecoderInstalled = irodoriCoreMLEngine.isFastDecoderInstalled()
        useCoreMLFastDecoder = IrodoriCoreMLEngine.preferredUseFastDecoder
        coreMLCompactMemory = IrodoriCoreMLEngine.preferredCompactMemory
        irodoriReferenceItems = IrodoriSpeechEngine.referenceItems()
        activeIrodoriReferenceID = IrodoriSpeechEngine.activeReferenceID
        hasIrodoriReferenceVoice = !irodoriReferenceItems.isEmpty || IrodoriSpeechEngine.hasReferenceVoice

        var map = (UserDefaults.standard.dictionary(forKey: Self.installedWhisperKey) as? [String: String]) ?? [:]
        if let activeLabel = UserDefaults.standard.string(forKey: "asr.label") {
            let activeStored = UserDefaults.standard.string(forKey: "asr.path")
            if let resolved = Self.resolveWhisperFolder(activeStored, label: activeLabel) {
                let relative = Self.toRelativePath(resolved)
                UserDefaults.standard.set(relative, forKey: "asr.path")
                map[activeLabel] = relative
            }
        }

        var validMap: [String: String] = [:]
        var models: [InstalledWhisperModel] = []
        for (label, storedPath) in map {
            guard let resolved = Self.resolveWhisperFolder(storedPath, label: label) else { continue }
            let relative = Self.toRelativePath(resolved)
            validMap[label] = relative
            let size = DirectoryDownloadMonitor.directorySize(at: resolved)
            models.append(InstalledWhisperModel(id: label, relativePath: relative, size: size))
        }
        UserDefaults.standard.set(validMap, forKey: Self.installedWhisperKey)
        installedWhisperModels = models.sorted {
            $0.displayName.localizedStandardCompare($1.displayName) == .orderedAscending
        }
    }

    func useAppleRecognition() {
        whisper = nil
        isASRLoaded = false
        transcriptionModel = nil
        UserDefaults.standard.removeObject(forKey: "asr.label")
        UserDefaults.standard.removeObject(forKey: "asr.path")
        status = "iPhone標準の音声認識に切り替えました"
    }

    func unloadASR() {
        whisper = nil
        isASRLoaded = false
        status = "ASRモデルをメモリから解放しました"
    }

    func unloadTTS() {
        kokoro = nil
        pocket = nil
        isIrodoriLoaded = false
        isIrodoriCoreMLLoaded = false
        cachedCoreMLSpeakerCount = 0
        isTTSLoaded = false
        Task {
            await irodoriEngine.unload()
            await irodoriCoreMLEngine.unload()
        }
        status = "TTSモデルをメモリから解放しました"
    }

    func cancelIrodoriDownload() {
        activeIrodoriDownloader?.cancelAndDelete()
        activeIrodoriDownloader = nil
        isPreparing = false
        downloadProgress = nil
        status = "Irodori-TTS モデルのダウンロードを中止しました"
    }

    func downloadIrodoriModel(_ file: HubModelFile) async {
        guard !isPreparing else { return }
        isPreparing = true
        status = "\(file.name) をダウンロード中"
        downloadProgress = ModelDownloadProgress(
            title: file.name,
            phase: "Hugging Faceからダウンロード中",
            received: 0,
            total: file.size,
            fractionOverride: nil,
            bytesPerSecond: nil
        )
        let downloadedURL: URL? = await withCheckedContinuation { continuation in
            let downloader = ResumableFileDownloader(
                file: file,
                onProgress: { [weak self] progress in
                    Task { @MainActor in
                        guard let self, self.isPreparing else { return }
                        self.downloadProgress = progress
                    }
                },
                onComplete: { result in
                    switch result {
                    case .success(let url):
                        continuation.resume(returning: url)
                    case .failure(let error):
                        Task { @MainActor [weak self] in
                            self?.status = error.localizedDescription
                        }
                        continuation.resume(returning: nil)
                    }
                }
            )
            self.activeIrodoriDownloader = downloader
            downloader.start()
        }
        activeIrodoriDownloader = nil
        guard let tempURL = downloadedURL else {
            isPreparing = false
            downloadProgress = nil
            return
        }
        defer {
            loadingOverlayTitle = nil
            loadingOverlayDetail = nil
            isPreparing = false
            downloadProgress = nil
            refreshInstalled()
        }
        do {
            let installed = try IrodoriSpeechEngine.install(tempURL, name: file.name, move: true)
            refreshInstalled()
            try await loadIrodoriModelInternal(installed)
        } catch {
            try? FileManager.default.removeItem(at: tempURL)
            status = error.localizedDescription
        }
    }

    func importIrodoriModel(_ result: Result<URL, Error>) async {
        guard !isPreparing else { return }
        isPreparing = true
        defer {
            loadingOverlayTitle = nil
            loadingOverlayDetail = nil
            isPreparing = false
            downloadProgress = nil
            refreshInstalled()
        }
        do {
            let source = try result.get()
            let installed = try IrodoriSpeechEngine.install(source, move: false)
            refreshInstalled()
            try await loadIrodoriModelInternal(installed)
        } catch {
            status = error.localizedDescription
        }
    }

    func selectIrodoriModel(_ model: InstalledIrodoriModel) async {
        guard !isPreparing else { return }
        isPreparing = true
        defer {
            loadingOverlayTitle = nil
            loadingOverlayDetail = nil
            isPreparing = false
            downloadProgress = nil
            refreshInstalled()
        }
        do {
            try await loadIrodoriModelInternal(model)
        } catch {
            status = error.localizedDescription
        }
    }

    func deleteIrodoriModel(_ model: InstalledIrodoriModel) async {
        if activeIrodoriModelID == model.id {
            await irodoriEngine.unload()
            isIrodoriLoaded = false
            if synthesisEngine == .irodoriV5 {
                isTTSLoaded = false
            }
        }
        try? FileManager.default.removeItem(at: model.url)
        refreshInstalled()
        if synthesisEngine == .irodoriV5 && installedIrodoriModels.isEmpty {
            synthesisEngine = .apple
            UserDefaults.standard.set(SynthesisEngine.apple.rawValue, forKey: "tts.engine")
        }
        status = "\(model.name) を削除しました"
    }

    func importIrodoriReferenceVoice(_ result: Result<URL, Error>) async {
        do {
            let source = try result.get()
            let baseName = source.deletingPathExtension().lastPathComponent
            let displayName = baseName.isEmpty ? "インポート音声" : baseName
            await registerIrodoriReferenceVoice(
                from: source,
                displayName: displayName,
                sourceKind: .imported,
                deleteSourceAfter: false
            )
        } catch {
            status = error.localizedDescription
        }
    }

    func importIrodoriRecordedVoice(_ tempURL: URL) async {
        let formatter = DateFormatter()
        formatter.dateFormat = "MM/dd HH:mm:ss"
        let displayName = "録音 \(formatter.string(from: Date()))"
        await registerIrodoriReferenceVoice(
            from: tempURL,
            displayName: displayName,
            sourceKind: .recorded,
            deleteSourceAfter: true
        )
    }

    func importIrodoriReferenceData(_ wavData: Data, displayName: String) async throws -> IrodoriReferenceItem {
        let tempURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("irodori-api-ref-\(UUID().uuidString).wav")
        try wavData.write(to: tempURL, options: .atomic)
        defer { try? FileManager.default.removeItem(at: tempURL) }
        // Only invoke GGUF speech_voice_make when the active TTS engine is speech.cpp GGUF;
        // Core ML reads the 48kHz WAV directly and avoids competing with LLM/ANE for Metal memory.
        let ggufURL: URL? = (synthesisEngine == .irodoriV5) ? IrodoriSpeechEngine.activeModelURL : nil
        let item = try await irodoriEngine.registerReferenceVoice(
            from: tempURL,
            displayName: displayName,
            sourceKind: .imported,
            modelURL: ggufURL
        )
        if synthesisEngine == .irodoriCoreML {
            await irodoriCoreMLEngine.warmActiveReference()
        }
        refreshInstalled()
        status = "参照音声「\(item.name)」を登録しました"
        return item
    }

    func selectIrodoriReference(_ item: IrodoriReferenceItem) async {
        guard !isPreparing else { return }
        let ggufURL: URL? = (synthesisEngine == .irodoriV5) ? IrodoriSpeechEngine.activeModelURL : nil
        isPreparing = true
        loadingOverlayTitle = "参照音声を切替中"
        loadingOverlayDetail = item.name
        loadingOverlayProgress = nil
        loadingOverlayEstimatedSeconds = 1.5
        loadingOverlayStartedAt = Date()
        defer {
            loadingOverlayTitle = nil
            loadingOverlayDetail = nil
            loadingOverlayProgress = nil
            loadingOverlayEstimatedSeconds = nil
            loadingOverlayStartedAt = nil
            isPreparing = false
            refreshInstalled()
        }
        do {
            try await irodoriEngine.selectReferenceItem(item, modelURL: ggufURL)
            if synthesisEngine == .irodoriCoreML {
                await irodoriCoreMLEngine.warmActiveReference()
                cachedCoreMLSpeakerCount = await irodoriCoreMLEngine.cachedSpeakerCount()
            }
            status = "参照音声を「\(item.name)」に切り替えました"
        } catch {
            status = error.localizedDescription
        }
    }

    func deleteIrodoriReference(_ item: IrodoriReferenceItem) async {
        guard !isPreparing else { return }
        let ggufURL = IrodoriSpeechEngine.activeModelURL
        do {
            try await irodoriEngine.deleteReferenceItem(item, modelURL: ggufURL)
            refreshInstalled()
            status = "参照音声「\(item.name)」を削除しました"
        } catch {
            status = error.localizedDescription
        }
    }

    private func registerIrodoriReferenceVoice(
        from source: URL,
        displayName: String,
        sourceKind: IrodoriReferenceItem.SourceKind,
        deleteSourceAfter: Bool
    ) async {
        defer {
            if deleteSourceAfter {
                try? FileManager.default.removeItem(at: source)
            }
        }
        guard !isPreparing else { return }
        let ggufURL: URL? = (synthesisEngine == .irodoriV5) ? IrodoriSpeechEngine.activeModelURL : nil
        guard IrodoriSpeechEngine.activeModelURL != nil || !installedCoreMLModels.isEmpty else {
            status = "先に Irodori-TTS（Core ML または GGUF）モデルをインストールしてください"
            return
        }
        isPreparing = true
        loadingOverlayTitle = "参照音声を登録中"
        loadingOverlayDetail = displayName
        loadingOverlayProgress = nil
        loadingOverlayEstimatedSeconds = 2.0
        loadingOverlayStartedAt = Date()
        status = "参照音声「\(displayName)」を登録中"
        defer {
            loadingOverlayTitle = nil
            loadingOverlayDetail = nil
            loadingOverlayProgress = nil
            loadingOverlayEstimatedSeconds = nil
            loadingOverlayStartedAt = nil
            isPreparing = false
            refreshInstalled()
        }
        do {
            let item = try await irodoriEngine.registerReferenceVoice(
                from: source,
                displayName: displayName,
                sourceKind: sourceKind,
                modelURL: ggufURL
            )
            if synthesisEngine == .irodoriCoreML {
                await irodoriCoreMLEngine.warmActiveReference()
            }
            status = "参照音声「\(item.name)」を登録しました"
        } catch {
            status = error.localizedDescription
        }
    }

    // MARK: - Irodori Core ML (Corvelis/irodori-tts-coreml / IrodoriTTSV5)

    func enqueueCoreMLDownload(_ item: CoreMLDownloadItem) {
        if activeCoreMLDownloadItem == item || coreMLDownloadQueue.contains(item) {
            return
        }
        if isPreparing {
            coreMLDownloadQueue.append(item)
            status = "「\(item.title)」をダウンロードキューに追加しました（待機 \(coreMLDownloadQueue.count) 件）"
            return
        }
        Task { await processCoreMLDownloadQueue(startingWith: item) }
    }

    func removeFromCoreMLDownloadQueue(_ item: CoreMLDownloadItem) {
        coreMLDownloadQueue.removeAll { $0 == item }
    }

    private func processCoreMLDownloadQueue(startingWith first: CoreMLDownloadItem) async {
        var nextItem: CoreMLDownloadItem? = first
        while let current = nextItem {
            activeCoreMLDownloadItem = current
            switch current {
            case .model(let kind):
                await downloadCoreMLModelInternal(kind)
            case .fastDecoder:
                await downloadCoreMLFastDecoderInternal()
            }
            activeCoreMLDownloadItem = nil
            if !coreMLDownloadQueue.isEmpty {
                nextItem = coreMLDownloadQueue.removeFirst()
            } else {
                nextItem = nil
            }
        }
    }

    func downloadCoreMLModel(_ kind: IrodoriV5ModelKind) async {
        enqueueCoreMLDownload(.model(kind))
    }

    func downloadCoreMLFastDecoder() async {
        enqueueCoreMLDownload(.fastDecoder)
    }

    private func downloadCoreMLModelInternal(_ kind: IrodoriV5ModelKind) async {
        guard !isPreparing else { return }
        isPreparing = true
        let title = IrodoriCoreMLEngine.displayName(for: kind)
        status = "\(title) をダウンロード中"
        downloadProgress = ModelDownloadProgress(
            title: title,
            phase: "Core ML モデルをダウンロード中",
            received: 0,
            total: nil,
            fractionOverride: nil,
            bytesPerSecond: nil
        )
        defer {
            isPreparing = false
            downloadProgress = nil
            refreshInstalled()
        }
        do {
            try await irodoriCoreMLEngine.downloadModel(kind) { [weak self] progress in
                Task { @MainActor in
                    guard let self, self.isPreparing else { return }
                    self.downloadProgress = ModelDownloadProgress(
                        title: title,
                        phase: "取得中: \(progress.file)",
                        received: Int64(progress.receivedBytes),
                        total: progress.totalBytes > 0 ? Int64(progress.totalBytes) : nil,
                        fractionOverride: progress.totalBytes > 0 ? progress.fraction : nil,
                        bytesPerSecond: nil
                    )
                }
            }
            refreshInstalled()
            status = "\(title) を取得しました"
        } catch {
            status = "Core ML モデルの取得に失敗: \(error.localizedDescription)"
        }
    }

    private func downloadCoreMLFastDecoderInternal() async {
        guard !isPreparing else { return }
        isPreparing = true
        let title = "Fast Decoder (24 kHz ANE)"
        status = "\(title) をダウンロード中"
        downloadProgress = ModelDownloadProgress(
            title: title,
            phase: "約 38 MB をダウンロード中",
            received: 0,
            total: nil,
            fractionOverride: nil,
            bytesPerSecond: nil
        )
        defer {
            isPreparing = false
            downloadProgress = nil
            refreshInstalled()
        }
        do {
            try await irodoriCoreMLEngine.downloadFastDecoder { [weak self] progress in
                Task { @MainActor in
                    guard let self, self.isPreparing else { return }
                    self.downloadProgress = ModelDownloadProgress(
                        title: title,
                        phase: "取得中: \(progress.file)",
                        received: Int64(progress.receivedBytes),
                        total: progress.totalBytes > 0 ? Int64(progress.totalBytes) : nil,
                        fractionOverride: progress.totalBytes > 0 ? progress.fraction : nil,
                        bytesPerSecond: nil
                    )
                }
            }
            refreshInstalled()
            status = "Fast Decoder (24 kHz ANE) を取得しました"
        } catch {
            status = "Fast Decoder の取得に失敗: \(error.localizedDescription)"
        }
    }

    func selectCoreMLModel(_ kind: IrodoriV5ModelKind) async {
        guard !isPreparing else { return }
        isPreparing = true
        let title = IrodoriCoreMLEngine.displayName(for: kind)
        loadingOverlayTitle = "Irodori Core ML を事前ロード中"
        loadingOverlayDetail = "\(title)（ANE 初期化中…）"
        loadingOverlayProgress = 0.08
        loadingOverlayEstimatedSeconds = (kind == .pdd2) ? 6.0 : 14.0
        loadingOverlayStartedAt = Date()
        status = "\(title) をロード中"
        defer {
            loadingOverlayTitle = nil
            loadingOverlayDetail = nil
            loadingOverlayProgress = nil
            loadingOverlayEstimatedSeconds = nil
            loadingOverlayStartedAt = nil
            isPreparing = false
            refreshInstalled()
        }
        do {
            kokoro = nil
            pocket = nil
            isIrodoriLoaded = false
            await irodoriEngine.unload()
            UserDefaults.standard.set(kind.rawValue, forKey: IrodoriCoreMLEngine.activeModelKindKey)
            let wantFast = useCoreMLFastDecoder && isCoreMLFastDecoderInstalled
            try await irodoriCoreMLEngine.loadAndWarmup(kind: kind, useFastDecoder: wantFast) { [weak self] stage in
                let (frac, label): (Double, String) = {
                    switch stage {
                    case .preparing: return (0.12, "Core ML セッションを初期化中…")
                    case .reference: return (0.26, "参照音声エンコーダを準備中…")
                    case .style: return (0.38, "スタイルエンコーダを準備中…")
                    case .text: return (0.54, "テキストエンコーダを ANE へロード中…")
                    case .generation: return (0.76, "DiT 拡散モデルを ANE へロード中…")
                    case .decoder(let n): return (min(0.92, 0.84 + Double(n) * 0.04), "デコーダを ANE へロード中…")
                    }
                }()
                Task { @MainActor in
                    guard let self, self.isPreparing else { return }
                    self.loadingOverlayProgress = frac
                    self.loadingOverlayDetail = "\(title)\n\(label)"
                }
            }
            // Run first DiT + Decoder inference right now so ANE execution pipeline is fully warmed up
            // before the user's first conversational turn, and say which model is ready.
            loadingOverlayProgress = 0.96
            loadingOverlayDetail = "\(title)\n初回推論ウォームアップ中…"
            if let readyWav = try? await irodoriCoreMLEngine.synthesize(text: LoadedModelKind.tts.readyPhrase, emotion: .neutral) {
                enqueueAnnouncement(readyWav)
            }
            // The short phrase does not touch the model variants for long sentences. Without this the first
            // long reply loads them, which can take many seconds right after an install.
            loadingOverlayDetail = "\(title)\n演技用モデルのウォームアップ中…"
            // Loads the style model now, while there is room for it; it stays cached afterwards.
            _ = try? await irodoriCoreMLEngine.synthesize(text: "うん、そうだね。", emotion: .gentle)
            coreMLErrorLog = await irodoriCoreMLEngine.errorLog
            loadingOverlayDetail = "\(title)\n長い文章用のウォームアップ中…"
            for text in ["今日はとてもいい天気なので、散歩に行きませんか？",
                         "今日はとてもいい天気なので、駅前の公園まで散歩に行って、帰りに美味しいコーヒーでも飲みませんか？"] {
                let available = DeviceMemorySnapshot.capture().availableBudget
                if available > 0, available < 1_000 * 1_048_576 { break }
                _ = try? await irodoriCoreMLEngine.synthesize(text: text, emotion: .neutral)
            }
            isIrodoriCoreMLLoaded = true
            isTTSLoaded = true
            activeCoreMLModel = kind
            setSynthesis(.irodoriCoreML)
            status = "\(title) を事前ロードしました（\(wantFast ? "Fast 24kHz" : "標準 48kHz")）"
        } catch {
            isIrodoriCoreMLLoaded = false
            isTTSLoaded = false
            status = error.localizedDescription
        }
    }

    enum LoadedModelKind {
        case tts, asr, llm

        var readyPhrase: String {
            let english = UserDefaults.standard.string(forKey: "conversation.language") == "en"
            switch self {
            case .tts: return english ? "Voice model ready!" : "音声モデル、ロード完了！"
            case .asr: return english ? "Speech recognition ready!" : "音声認識、ロード完了！"
            case .llm: return english ? "Language model ready!" : "言語モデル、ロード完了！"
            }
        }
    }

    /// Says through the loaded TTS voice which model finished loading. Silent while no TTS model is loaded.
    func announceLoaded(_ kind: LoadedModelKind) async {
        guard isTTSLoaded, AVAudioSession.sharedInstance().category != .playAndRecord else { return }
        guard let wav = try? await synthesize(kind.readyPhrase) else { return }
        enqueueAnnouncement(wav)
    }

    /// Plays announcements one after another, so a fast load does not cut off the previous one.
    private func enqueueAnnouncement(_ wavData: Data) {
        let previous = announcementTask
        announcementTask = Task { @MainActor [weak self] in
            await previous?.value
            guard let self else { return }
            self.playWarmupAnnouncementIfSafe(wavData)
            guard let player = self.warmupAudioPlayer, player.isPlaying else { return }
            try? await Task.sleep(for: .seconds(player.duration + 0.15))
        }
    }

    private func playWarmupAnnouncementIfSafe(_ wavData: Data) {
        guard wavData.count > 44 else { return }
        // Avoid disturbing an active Full-Duplex .playAndRecord session if switching mid-session.
        let session = AVAudioSession.sharedInstance()
        guard session.category != .playAndRecord else { return }
        do {
            try session.setCategory(.playback, mode: .spokenAudio, options: [.mixWithOthers])
            try session.setActive(true)
            let player = try AVAudioPlayer(data: wavData)
            warmupAudioPlayer = player
            player.play()
        } catch {
            // Non-fatal: warmup inference already succeeded even if audio playback is skipped.
        }
    }

    func setUseCoreMLFastDecoder(_ enabled: Bool) {
        useCoreMLFastDecoder = enabled
        UserDefaults.standard.set(enabled, forKey: IrodoriCoreMLEngine.useFastDecoderKey)
        if synthesisEngine == .irodoriCoreML, isIrodoriCoreMLLoaded {
            Task { await selectCoreMLModel(activeCoreMLModel) }
        }
    }

    func setCoreMLCompactMemory(_ compact: Bool) {
        coreMLCompactMemory = compact
        UserDefaults.standard.set(compact, forKey: IrodoriCoreMLEngine.compactMemoryKey)
        if synthesisEngine == .irodoriCoreML, isIrodoriCoreMLLoaded {
            Task { await selectCoreMLModel(activeCoreMLModel) }
        }
    }

    func deleteCoreMLModel(_ kind: IrodoriV5ModelKind) async {
        guard !isPreparing else { return }
        do {
            if synthesisEngine == .irodoriCoreML && activeCoreMLModel == kind {
                isIrodoriCoreMLLoaded = false
                isTTSLoaded = false
            }
            try await irodoriCoreMLEngine.removeModel(kind)
            refreshInstalled()
            if synthesisEngine == .irodoriCoreML && installedCoreMLModels.isEmpty {
                synthesisEngine = .apple
                UserDefaults.standard.set(SynthesisEngine.apple.rawValue, forKey: "tts.engine")
            }
            status = "\(IrodoriCoreMLEngine.displayName(for: kind)) を削除しました"
        } catch {
            status = error.localizedDescription
        }
    }

    func deleteCoreMLFastDecoder() async {
        guard !isPreparing else { return }
        do {
            try await irodoriCoreMLEngine.removeFastDecoder()
            useCoreMLFastDecoder = false
            UserDefaults.standard.set(false, forKey: IrodoriCoreMLEngine.useFastDecoderKey)
            refreshInstalled()
            status = "Fast Decoder を削除しました"
        } catch {
            status = error.localizedDescription
        }
    }

    func clearIrodoriReferenceVoice() async {
        await irodoriEngine.clearReferenceVoice()
        UserDefaults.standard.set(false, forKey: IrodoriSynthesisConfig.useReferenceVoiceKey)
        refreshInstalled()
        status = "Irodori-TTS 参照音声を削除しました"
    }

    private func loadIrodoriModelInternal(_ model: InstalledIrodoriModel) async throws {
        loadingOverlayTitle = "Irodori-TTS v5 をロード中"
        loadingOverlayDetail = model.name
        loadingOverlayProgress = nil
        loadingOverlayEstimatedSeconds = 6.0
        loadingOverlayStartedAt = Date()
        status = "\(model.name) を Metal GPU にロード中"
        downloadProgress = ModelDownloadProgress(
            title: model.name,
            phase: "Irodori-TTS v5 をメモリにロード中",
            received: model.size,
            total: model.size > 0 ? model.size : nil,
            fractionOverride: 1.0,
            bytesPerSecond: nil
        )
        kokoro = nil
        pocket = nil
        isIrodoriCoreMLLoaded = false
        await irodoriCoreMLEngine.unload()
        try await irodoriEngine.load(modelURL: model.url)
        UserDefaults.standard.set(model.id, forKey: IrodoriSpeechEngine.activeModelKey)
        activeIrodoriModelID = model.id
        isIrodoriLoaded = true
        isTTSLoaded = true
        setSynthesis(.irodoriV5)
        status = "\(model.name) をロードしました"
    }

    func loadActiveASR() async {
        guard let label = transcriptionModel, !isASRLoaded else { return }
        if let installed = installedWhisperModels.first(where: { $0.id == label }) {
            await selectInstalledWhisper(installed)
            return
        }
        let storedPath = UserDefaults.standard.string(forKey: "asr.path")
        if let resolved = Self.resolveWhisperFolder(storedPath, label: label) {
            let model = InstalledWhisperModel(
                id: label,
                relativePath: Self.toRelativePath(resolved),
                size: DirectoryDownloadMonitor.directorySize(at: resolved)
            )
            await selectInstalledWhisper(model)
        } else {
            status = "WhisperKitモデルが見つかりません。モデルタブから再ダウンロードしてください。"
        }
    }

    func loadActiveTTS() async {
        guard !synthesisEngine.isBuiltIn, !isTTSLoaded else { return }
        await prepareSynthesis(synthesisEngine)
        // The Core ML engine already spoke as part of its warm-up.
        if synthesisEngine != .irodoriCoreML { await announceLoaded(.tts) }
    }

    func selectInstalledWhisper(_ model: InstalledWhisperModel) async {
        guard !isPreparing else { return }
        guard let folder = Self.resolveWhisperFolder(model.relativePath, label: model.id) else {
            status = "\(model.displayName) のファイルが見つかりません。再ダウンロードしてください。"
            refreshInstalled()
            return
        }
        isPreparing = true
        loadingOverlayTitle = "ASRモデルをロード中"
        loadingOverlayDetail = model.displayName
        loadingOverlayProgress = nil
        loadingOverlayEstimatedSeconds = 5.0
        loadingOverlayStartedAt = Date()
        status = "\(model.displayName) をロード中"
        downloadProgress = ModelDownloadProgress(
            title: model.displayName,
            phase: "WhisperKitをメモリにロード中",
            received: model.size,
            total: model.size > 0 ? model.size : nil,
            fractionOverride: nil,
            bytesPerSecond: nil
        )
        defer {
            loadingOverlayTitle = nil
            loadingOverlayDetail = nil
            isPreparing = false
            downloadProgress = nil
            refreshInstalled()
        }
        do {
            let prepared = try await loadWhisper(folder)
            whisper = prepared
            isASRLoaded = true
            transcriptionModel = model.id
            let relative = Self.toRelativePath(folder)
            UserDefaults.standard.set(model.id, forKey: "asr.label")
            UserDefaults.standard.set(relative, forKey: "asr.path")
            var map = (UserDefaults.standard.dictionary(forKey: Self.installedWhisperKey) as? [String: String]) ?? [:]
            map[model.id] = relative
            UserDefaults.standard.set(map, forKey: Self.installedWhisperKey)
            status = "\(model.displayName) をロードしました"
            await announceLoaded(.asr)
        } catch {
            status = error.localizedDescription
        }
    }

    func deleteInstalledWhisper(_ model: InstalledWhisperModel) {
        if transcriptionModel == model.id {
            useAppleRecognition()
        }
        if let folder = Self.resolveWhisperFolder(model.relativePath, label: model.id) {
            try? FileManager.default.removeItem(at: folder)
        }
        var map = (UserDefaults.standard.dictionary(forKey: Self.installedWhisperKey) as? [String: String]) ?? [:]
        map.removeValue(forKey: model.id)
        UserDefaults.standard.set(map, forKey: Self.installedWhisperKey)
        refreshInstalled()
        status = "\(model.displayName) を削除しました"
    }

    func prepare(_ model: WhisperVariant) async {
        guard !isPreparing else { return }
        isPreparing = true
        status = "\(model.folder) の容量を確認中"
        downloadProgress = ModelDownloadProgress(
            title: model.folder,
            phase: "Hugging Faceからダウンロード準備中",
            received: 0,
            total: nil,
            fractionOverride: 0,
            bytesPerSecond: nil
        )
        defer {
            loadingOverlayTitle = nil
            loadingOverlayDetail = nil
            isPreparing = false
            downloadProgress = nil
            refreshInstalled()
        }

        let expectedSize = await HuggingFaceCatalog.whisperVariantSize(in: model.repository, folder: model.folder)
        let monitor = DirectoryDownloadMonitor(
            directory: Self.root,
            title: model.folder,
            phase: "Hugging Faceからダウンロード中",
            expectedTotal: expectedSize
        )
        downloadProgress = ModelDownloadProgress(
            title: model.folder,
            phase: "Hugging Faceからダウンロード中",
            received: 0,
            total: expectedSize,
            fractionOverride: 0,
            bytesPerSecond: nil
        )
        monitor.start { [weak self] progress in
            Task { @MainActor in
                guard let self, self.isPreparing else { return }
                self.downloadProgress = progress
            }
        }
        defer { monitor.stop() }

        do {
            status = "\(model.folder) をダウンロード中"
            let folder = try await WhisperKit.download(
                variant: model.folder, downloadBase: Self.root, from: model.repository
            ) { progress in
                monitor.updateExternalFraction(progress.fractionCompleted)
            }
            monitor.stop()

            loadingOverlayTitle = "ASRモデルをロード中"
            loadingOverlayDetail = model.folder
            status = "\(model.folder) をメモリにロード中"
            downloadProgress = ModelDownloadProgress(
                title: model.folder,
                phase: "WhisperKitをメモリにロード中",
                received: expectedSize ?? 0,
                total: expectedSize,
                fractionOverride: 1.0,
                bytesPerSecond: nil
            )
            let prepared = try await loadWhisper(folder)
            whisper = prepared
            isASRLoaded = true
            transcriptionModel = model.id
            let relative = Self.toRelativePath(folder)
            UserDefaults.standard.set(model.id, forKey: "asr.label")
            UserDefaults.standard.set(relative, forKey: "asr.path")
            var map = (UserDefaults.standard.dictionary(forKey: Self.installedWhisperKey) as? [String: String]) ?? [:]
            map[model.id] = relative
            UserDefaults.standard.set(map, forKey: Self.installedWhisperKey)
            status = "\(model.folder) をロードしました"
        } catch {
            status = error.localizedDescription
        }
    }

    func prepareSynthesis(_ engine: SynthesisEngine) async {
        guard !isPreparing else { return }
        if engine == .apple {
            kokoro = nil
            pocket = nil
            isIrodoriLoaded = false
            isIrodoriCoreMLLoaded = false
            isTTSLoaded = false
            Task {
                await irodoriEngine.unload()
                await irodoriCoreMLEngine.unload()
            }
            synthesisEngine = engine
            UserDefaults.standard.set(engine.rawValue, forKey: "tts.engine")
            status = "iPhone標準の音声合成に切り替えました"
            return
        }
        if engine == .irodoriCoreML {
            guard let kind = installedCoreMLModels.contains(activeCoreMLModel) ? activeCoreMLModel : installedCoreMLModels.first else {
                status = "Irodori-TTS Core ML モデルが未インストールです。下の「Irodori-TTS Core ML」セクションから PDD2 をダウンロードしてください。"
                return
            }
            await selectCoreMLModel(kind)
            return
        }
        if engine == .irodoriV5 {
            guard let modelURL = IrodoriSpeechEngine.activeModelURL,
                  let model = installedIrodoriModels.first(where: { $0.url == modelURL }) ?? installedIrodoriModels.first else {
                status = "Irodori-TTS v5 の GGUF モデルが未インストールです。TTSタブからダウンロードしてください。"
                return
            }
            await selectIrodoriModel(model)
            return
        }
        isPreparing = true
        loadingOverlayTitle = "TTSモデルを準備中"
        loadingOverlayDetail = engine.rawValue
        status = "\(engine.rawValue) を取得・ロード中"
        downloadProgress = ModelDownloadProgress(
            title: engine.rawValue,
            phase: "音声モデル・辞書を取得・準備中",
            received: 0,
            total: nil,
            fractionOverride: nil,
            bytesPerSecond: nil
        )
        let monitor = DirectoryDownloadMonitor(
            directory: Self.root,
            title: engine.rawValue,
            phase: "音声モデル・辞書をダウンロード中",
            expectedTotal: nil
        )
        monitor.start { [weak self] progress in
            Task { @MainActor in
                guard let self, self.isPreparing else { return }
                if progress.received > 0 {
                    // Hide full-screen blocking overlay while actively downloading over the network.
                    self.loadingOverlayTitle = nil
                    self.loadingOverlayDetail = nil
                    self.downloadProgress = progress
                }
            }
        }
        defer {
            monitor.stop()
            loadingOverlayTitle = nil
            loadingOverlayDetail = nil
            isPreparing = false
            downloadProgress = nil
            refreshInstalled()
        }
        do {
            if engine == .pocketClone {
                let manager = newPocket()
                let voice = try manager.loadClonedVoice(from: Self.voiceFile)
                try await manager.initialize()
                pocket = manager
                clonedVoice = voice
                kokoro = nil
                isIrodoriLoaded = false
                Task { await irodoriEngine.unload() }
                isTTSLoaded = true
                setSynthesis(engine)
                return
            }
            let manager = newKokoro(engine)
            try await manager.initialize()
            monitor.stop()
            loadingOverlayTitle = "TTSモデルをロード中"
            loadingOverlayDetail = "\(engine.rawValue)（ウォームアップ中）"
            loadingOverlayProgress = nil
            loadingOverlayEstimatedSeconds = 5.0
            loadingOverlayStartedAt = Date()
            downloadProgress = ModelDownloadProgress(
                title: engine.rawValue,
                phase: "音声モデルをウォームアップ中",
                received: downloadProgress?.received ?? 0,
                total: nil,
                fractionOverride: nil,
                bytesPerSecond: nil
            )
            let sample = engine == .kokoroJapanese ? "こんにちは。" : "Hello."
            _ = try await manager.synthesize(text: sample)
            kokoro = manager
            pocket = nil
            isIrodoriLoaded = false
            Task { await irodoriEngine.unload() }
            isTTSLoaded = true
            setSynthesis(engine)
        } catch {
            status = error.localizedDescription
        }
    }

    func importClonedVoice(_ result: Result<URL, Error>) async {
        guard !isPreparing else { return }
        isPreparing = true
        status = "複製音声を準備中"
        downloadProgress = ModelDownloadProgress(
            title: "PocketTTS 複製音声",
            phase: "音声モデルを取得・複製音声を解析中",
            received: 0,
            total: nil,
            fractionOverride: nil,
            bytesPerSecond: nil
        )
        let monitor = DirectoryDownloadMonitor(
            directory: Self.root,
            title: "PocketTTS 複製音声",
            phase: "PocketTTSモデルをダウンロード中",
            expectedTotal: nil
        )
        monitor.start { [weak self] progress in
            Task { @MainActor in
                guard let self, self.isPreparing else { return }
                if progress.received > 0 {
                    // Hide full-screen blocking overlay while actively downloading over the network.
                    self.loadingOverlayTitle = nil
                    self.loadingOverlayDetail = nil
                    self.downloadProgress = progress
                }
            }
        }
        defer {
            monitor.stop()
            loadingOverlayTitle = nil
            loadingOverlayDetail = nil
            isPreparing = false
            downloadProgress = nil
            refreshInstalled()
        }
        do {
            let source = try result.get()
            let scoped = source.startAccessingSecurityScopedResource()
            defer { if scoped { source.stopAccessingSecurityScopedResource() } }
            let manager = newPocket()
            try await manager.initialize()
            monitor.stop()
            downloadProgress = ModelDownloadProgress(
                title: "PocketTTS 複製音声",
                phase: "声の特徴を抽出中",
                received: downloadProgress?.received ?? 0,
                total: nil,
                fractionOverride: nil,
                bytesPerSecond: nil
            )
            let voice: PocketTtsVoiceData
            if source.pathExtension.lowercased() == "bin" {
                voice = try manager.loadClonedVoice(from: source)
            } else {
                voice = try await manager.cloneVoice(from: source)
            }
            _ = try await manager.synthesize(text: "Hello. This is a voice test.", voiceData: voice)
            try FileManager.default.createDirectory(at: Self.root, withIntermediateDirectories: true)
            let staging = Self.root.appending(path: UUID().uuidString + "_audio_prompt.bin")
            defer { try? FileManager.default.removeItem(at: staging) }
            try manager.saveClonedVoice(voice, to: staging)
            if FileManager.default.fileExists(atPath: Self.voiceFile.path) {
                _ = try FileManager.default.replaceItemAt(Self.voiceFile, withItemAt: staging)
            } else {
                try FileManager.default.moveItem(at: staging, to: Self.voiceFile)
            }
            pocket = manager
            clonedVoice = voice
            kokoro = nil
            isTTSLoaded = true
            setSynthesis(.pocketClone)
        } catch {
            status = error.localizedDescription
        }
    }

    private func setSynthesis(_ engine: SynthesisEngine) {
        synthesisEngine = engine
        UserDefaults.standard.set(engine.rawValue, forKey: "tts.engine")
        status = "\(engine.rawValue) をロードしました"
    }

    func recognize(_ pcm: Data) async throws -> String? {
        guard let label = transcriptionModel else { return nil }
        if whisper == nil {
            let storedPath = UserDefaults.standard.string(forKey: "asr.path")
            guard let folder = Self.resolveWhisperFolder(storedPath, label: label) else {
                throw ConversationError.message("WhisperKitモデルが見つかりません。モデルタブから再ダウンロードしてください")
            }
            UserDefaults.standard.set(Self.toRelativePath(folder), forKey: "asr.path")
            whisper = try await loadWhisper(folder)
            isASRLoaded = true
        }
        guard let whisper else { throw ConversationError.message("WhisperKitをロードできません") }
        let input = pcm.withUnsafeBytes { bytes in
            (0..<(bytes.count / 2)).map { offset in
                let bits = bytes.loadUnaligned(fromByteOffset: offset * 2, as: Int16.self)
                return Float(Int16(littleEndian: bits)) / 32768
            }
        }
        let language = UserDefaults.standard.string(forKey: "conversation.language") ?? "ja"
        let options = DecodingOptions(
            task: .transcribe,
            language: language,
            detectLanguage: false,
            skipSpecialTokens: true,
            withoutTimestamps: true
        )
        let result: [TranscriptionResult] = try await whisper.transcribe(audioArray: input, decodeOptions: options)
        let text = result.map(\.text).joined().trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { throw ConversationError.message("音声を認識できませんでした") }
        return text
    }

    func referenceURL(named name: String) -> URL? {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if let item = irodoriReferenceItems.first(where: { $0.name == trimmed }) {
            let url = IrodoriSpeechEngine.url(for: item)
            if FileManager.default.fileExists(atPath: url.path) { return url }
        }
        return nil
    }

    /// Ensures the specified Core ML model & decoder are loaded and warmed up before synthesis,
    /// reporting stage progress so UI accurately distinguishes "model loading" from "synthesizing".
    func ensureCoreMLLoaded(
        kind: IrodoriV5ModelKind,
        useFastDecoder: Bool,
        referenceURLOverride: URL? = nil,
        onStage: (@Sendable (IrodoriV5PreloadStage) -> Void)? = nil
    ) async throws {
        UserDefaults.standard.set(kind.rawValue, forKey: IrodoriCoreMLEngine.activeModelKindKey)
        UserDefaults.standard.set(useFastDecoder, forKey: IrodoriCoreMLEngine.useFastDecoderKey)
        activeCoreMLModel = kind
        useCoreMLFastDecoder = useFastDecoder
        synthesisEngine = .irodoriCoreML
        UserDefaults.standard.set(SynthesisEngine.irodoriCoreML.rawValue, forKey: "tts.engine")
        let wantFast = useFastDecoder && isCoreMLFastDecoderInstalled
        try await irodoriCoreMLEngine.loadAndWarmup(
            kind: kind,
            useFastDecoder: wantFast,
            referenceURLOverride: referenceURLOverride,
            onStage: onStage
        )
        isIrodoriCoreMLLoaded = true
        isTTSLoaded = true
        cachedCoreMLSpeakerCount = await irodoriCoreMLEngine.cachedSpeakerCount()
    }

    func synthesize(
        _ text: String,
        emotion: SpeechEmotion = .neutral,
        referenceURLOverride: URL? = nil
    ) async throws -> Data? {
        guard synthesisEngine != .apple else { return nil }
        if synthesisEngine == .irodoriCoreML {
            let wav: Data
            do {
                wav = try await irodoriCoreMLEngine.synthesize(
                    text: text,
                    emotion: emotion,
                    referenceURLOverride: referenceURLOverride
                )
            } catch {
                coreMLErrorLog = await irodoriCoreMLEngine.errorLog
                throw error
            }
            coreMLErrorLog = await irodoriCoreMLEngine.errorLog
            isIrodoriCoreMLLoaded = true
            isTTSLoaded = true
            cachedCoreMLSpeakerCount = await irodoriCoreMLEngine.cachedSpeakerCount()
            if let summary = await irodoriCoreMLEngine.latestMetrics() {
                lastCoreMLMetricsSummary = summary.formatted
                lastCoreMLMetricsDetail = summary
            }
            return wav
        }
        if synthesisEngine == .irodoriV5 {
            if !isIrodoriLoaded {
                guard let url = IrodoriSpeechEngine.activeModelURL else {
                    throw ConversationError.message("Irodori-TTS v5 の GGUF モデルをTTSタブからインストールしてください")
                }
                try await irodoriEngine.load(modelURL: url)
                isIrodoriLoaded = true
                isTTSLoaded = true
            }
            return try await irodoriEngine.synthesize(text: text, emotion: emotion)
        }
        if synthesisEngine == .pocketClone {
            if pocket == nil {
                let manager = newPocket()
                clonedVoice = try manager.loadClonedVoice(from: Self.voiceFile)
                try await manager.initialize()
                pocket = manager
                isTTSLoaded = true
            }
            guard let pocket, let clonedVoice else {
                throw ConversationError.message("複製音声を登録してください")
            }
            return try await pocket.synthesize(text: text, voiceData: clonedVoice)
        }
        if kokoro == nil {
            let manager = newKokoro(synthesisEngine)
            try await manager.initialize()
            kokoro = manager
            isTTSLoaded = true
        }
        return try await kokoro?.synthesize(text: text)
    }

    private func loadWhisper(_ folder: URL) async throws -> WhisperKit {
        try await WhisperKit(WhisperKitConfig(modelFolder: folder.path, load: true, download: false))
    }

    private func newPocket() -> PocketTtsManager {
        PocketTtsManager(language: .english2026Apr, directory: Self.root)
    }

    private func newKokoro(_ engine: SynthesisEngine) -> KokoroAneManager {
        KokoroAneManager(variant: engine == .kokoroJapanese ? .japanese : .english,
                         directory: Self.root, version: .v3)
    }
}
