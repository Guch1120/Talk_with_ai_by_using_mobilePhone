import Combine
import Foundation
import IrodoriTTSV5
import Network
import Speech
import SwiftUI

enum MemoryManagementMode: String, CaseIterable, Identifiable, Codable {
    case fastResponse
    case highIntelligence

    var id: String { rawValue }

    var label: String {
        switch self {
        case .fastResponse: return "高速応答モード"
        case .highIntelligence: return "高知能モード"
        }
    }

    var shortBadge: String {
        switch self {
        case .fastResponse: return "全常駐・最速"
        case .highIntelligence: return "順次ロード・省メモリ"
        }
    }

    var description: String {
        switch self {
        case .fastResponse:
            return "ASR・LLM・TTSのすべてをメモリに載せたまま会話します。モデル切り替えの待ち時間がなく最速で応答しますが、3つの合計メモリが端末上限に収まる構成にする必要があります。"
        case .highIntelligence:
            return "ASR → LLM → TTSの順に1モデルずつロードし、使い終わったら即解放します。毎ターン数秒の切り替え時間がかかりますが、Gemma 4 E2Bや大型Whisperなど高性能モデル同士でもOOMで落ちずに動かせます。"
        }
    }

    static func resolve(_ raw: String?) -> MemoryManagementMode {
        switch raw {
        case MemoryManagementMode.fastResponse.rawValue, "keepResident":
            return .fastResponse
        case MemoryManagementMode.highIntelligence.rawValue, "sequential":
            return .highIntelligence
        default:
            return .fastResponse
        }
    }
}

@main
struct TalkWithAIApp: App {
    @StateObject private var probe = AudioProbe()

    var body: some Scene {
        WindowGroup {
            MainTabs(probe: probe, speechModels: probe.speechModels, fullDuplex: probe.fullDuplex)
                .task {
                    // Only a developer launch over USB can pass these (see scripts/dev/usb_launch.sh).
                    // They never start the microphone.
                    let arguments = ProcessInfo.processInfo.arguments
                    if arguments.contains("--start-server"), !probe.isRunning { probe.start() }
                    if arguments.contains("--load-models") { await probe.loadAllPendingModels() }
                }
        }
    }
}

/// Isolated high-frequency (~20 Hz) audio level store so mic/TTS meter animations
/// never trigger full-screen SwiftUI relayouts of the conversation history.
@MainActor
final class LiveAudioMeterState: ObservableObject {
    @Published var inputLevel: Float = 0
    @Published var noiseFloorDB: Float = -50
    @Published var playbackAudioLevel: Float = 0
    @Published var isPlayingTTSAudio = false

    func resetPlayback() {
        playbackAudioLevel = 0
        isPlayingTTSAudio = false
    }

    func resetAll() {
        inputLevel = 0
        playbackAudioLevel = 0
        isPlayingTTSAudio = false
    }
}

@MainActor
final class AudioProbe: ObservableObject {
    static let usbSkipDeviceTTSKey = "usb.skipDeviceTTS"
    static let allowWiFiAccessKey = "network.allowWiFiAccess"

    @Published private(set) var status = "停止中"
    @Published private(set) var standaloneStatus = "待機中"
    @Published private(set) var isRecording = false
    @Published private(set) var isStandaloneBusy = false
    @Published private(set) var isCancellingStandalone = false
    @Published var skipDeviceTTSForUSB: Bool = UserDefaults.standard.bool(forKey: usbSkipDeviceTTSKey) {
        didSet {
            UserDefaults.standard.set(skipDeviceTTSForUSB, forKey: Self.usbSkipDeviceTTSKey)
            if skipDeviceTTSForUSB {
                speechModels.unloadTTS()
            }
        }
    }
    @Published var allowWiFiAccess: Bool = UserDefaults.standard.object(forKey: allowWiFiAccessKey) as? Bool ?? true {
        didSet {
            UserDefaults.standard.set(allowWiFiAccess, forKey: Self.allowWiFiAccessKey)
            if isRunning {
                stop()
                start()
            }
        }
    }
    @Published private(set) var wifiIPAddress: String? = LocalNetworkInfo.wifiIPAddress()
    @Published private(set) var sseClientCount: Int = 0

    private let standaloneAudio = StandaloneAudio()
    private var standaloneTask: Task<Void, Never>?
    private var recordingTimer: Task<Void, Never>?
    private var prefixWarmupTask: Task<Void, Never>?
    private var isUsingLiveASR = false
    private var fillerAudioCache: [String: Data] = [:]
    @Published private(set) var isRunning = false

    // MARK: - Cascade Full-Duplex (Step 1: VoiceProcessingIO AEC + Barge-In)
    let audioMeters = LiveAudioMeterState()
    @Published private(set) var isCascadeFullDuplexActive = false
    @Published private(set) var cascadeFullDuplexState: CascadeFullDuplexState = .idle
    @Published private(set) var cascadeFullDuplexAECActive = false
    @Published private(set) var cascadeFullDuplexBargeInCount = 0
    @Published private(set) var cascadeFullDuplexASRMode = "未起動"
    @Published private(set) var cascadeFullDuplexTurnTelemetry = ""
    @Published private(set) var cascadeFullDuplexLastBackchannel: String?
    @Published private(set) var cascadeFullDuplexProactiveCount = 0
    @Published private(set) var cascadeFullDuplexLastError: String?
    @Published var cascadeFullDuplexBackchannelEnabled: Bool = {
        UserDefaults.standard.object(forKey: BackchannelEngine.enabledKey) as? Bool ?? true
    }() {
        didSet {
            UserDefaults.standard.set(cascadeFullDuplexBackchannelEnabled, forKey: BackchannelEngine.enabledKey)
        }
    }
    @Published var cascadeFullDuplexProactiveEnabled: Bool = {
        UserDefaults.standard.object(forKey: "fullDuplex.proactiveEnabled") as? Bool ?? true
    }() {
        didSet {
            UserDefaults.standard.set(cascadeFullDuplexProactiveEnabled, forKey: "fullDuplex.proactiveEnabled")
            if !cascadeFullDuplexProactiveEnabled {
                proactiveTimerTask?.cancel()
                proactiveTimerTask = nil
            } else if isCascadeFullDuplexActive && cascadeFullDuplexState == .listening {
                scheduleProactiveCheck()
            }
        }
    }
    @Published var cascadeFullDuplexProactiveIdleSeconds: Double = {
        let saved = UserDefaults.standard.double(forKey: "fullDuplex.proactiveIdleSeconds")
        return saved >= 10 ? saved : 15.0
    }() {
        didSet {
            UserDefaults.standard.set(cascadeFullDuplexProactiveIdleSeconds, forKey: "fullDuplex.proactiveIdleSeconds")
        }
    }
    private let backchannelEngine = BackchannelEngine()
    private var proactiveTimerTask: Task<Void, Never>?
    private var consecutiveProactiveCount = 0
    private var lastTTSUptime: TimeInterval = 0
    @Published var cascadeFullDuplexBargeInSensitivity: BargeInSensitivity = BargeInSensitivity.load() {
        didSet {
            UserDefaults.standard.set(cascadeFullDuplexBargeInSensitivity.rawValue, forKey: BargeInSensitivity.userDefaultsKey)
            cascadeFullDuplexEngine.updateSensitivity(cascadeFullDuplexBargeInSensitivity)
        }
    }
    @Published var cascadeFullDuplexSilenceMs: Double = {
        let saved = UserDefaults.standard.double(forKey: CascadeFullDuplexAudioEngine.endOfTurnSilenceMsKey)
        return saved >= 300 ? saved : CascadeFullDuplexAudioEngine.defaultEndOfTurnSilenceMs
    }() {
        didSet {
            UserDefaults.standard.set(cascadeFullDuplexSilenceMs, forKey: CascadeFullDuplexAudioEngine.endOfTurnSilenceMsKey)
            cascadeFullDuplexEngine.updateEndOfTurnSilenceMs(cascadeFullDuplexSilenceMs)
        }
    }
    private let cascadeFullDuplexEngine = CascadeFullDuplexAudioEngine()
    private var cascadeFullDuplexTurnTask: Task<Void, Never>?
    private var cascadeFullDuplexTurnGeneration: UInt64 = 0
    private var cascadeFullDuplexActiveUserText: String?
    private var cascadeFullDuplexSpokenSoFar = ""
    /// Per-phrase timing of recent replies, to see whether pauses come from the LLM or from TTS.
    private var chunkTimeline: [String] = []
    private var finalASRStatus = "not loaded"
    /// Live against final transcripts, for `/api/fullduplex/status`.
    private var transcriptLog: [String] = []

    @Published private(set) var modelStatus = FileManager.default.fileExists(
        atPath: LocalLanguageModel.modelURL.path
    ) ? "GGUFモデルを登録済み" : "GGUFモデルが未登録"
    @Published private(set) var isPreparingModel = false
    @Published private(set) var loadingOverlayTitle: String?
    @Published private(set) var loadingOverlayDetail: String?
    @Published private(set) var loadingOverlayEstimatedSeconds: Double?
    @Published private(set) var loadingOverlayStartedAt: Date?
    @Published private(set) var installedModels: [InstalledLLM] = []
    @Published private(set) var installedProjectors: [InstalledLLM] = []
    @Published private(set) var activeModelID = LocalLanguageModel.modelURL.lastPathComponent
    @Published private(set) var activeProjectorID = LocalLanguageModel.projectorURL?.lastPathComponent
    @Published private(set) var loadedModelID: String?
    @Published private(set) var loadedArchitecture: String?
    @Published private(set) var loadedLLMSupportsAudio = false
    @Published private(set) var loadedContextSize: Int?
    @Published private(set) var loadedToolDialect: ToolCallDialect?
    @Published private(set) var lastWebSearchOutcome: WebSearchOutcome?
    @Published private(set) var lastLatencySummary: String?
    @Published private(set) var lastDetectedEmotion: SpeechEmotion = .neutral
    @Published private(set) var downloadProgress: ModelDownloadProgress?
    @Published private(set) var activeDownloadFile: HubModelFile?
    @Published private(set) var downloadQueue: [HubModelFile] = []
    @Published private(set) var isDownloadPaused = false
    @Published private(set) var freeStorage: Int64?
    @Published private(set) var installedModelSize: Int64?
    @Published private(set) var speechAuthorization = SFSpeechRecognizer.authorizationStatus()
    @Published private(set) var transcript = ""
    @Published private(set) var reply = ""
    @Published private(set) var history: [ConversationTurn] = [] {
        didSet {
            if let last = history.last, turnAudioWAVs[last.id] == nil, !currentTurnAudioChunks.isEmpty {
                if let merged = AudioExportHelper.concatenateWAVs(currentTurnAudioChunks, gapSeconds: 0.12) {
                    turnAudioWAVs[last.id] = merged
                }
                currentTurnAudioChunks.removeAll()
            }
            let validIDs = Set(history.map(\.id))
            turnAudioWAVs = turnAudioWAVs.filter { validIDs.contains($0.key) }
        }
    }
    @Published private(set) var turnAudioWAVs: [UUID: Data] = [:]
    private var currentTurnAudioChunks: [Data] = []

    var hasAnySavedConversationAudio: Bool {
        history.contains { turnAudioWAVs[$0.id] != nil }
    }

    func allConversationAudioWAV() -> Data? {
        let clips = history.compactMap { turnAudioWAVs[$0.id] }
        return AudioExportHelper.concatenateWAVs(clips, gapSeconds: 0.35)
    }

    func replayTurnAudio(turnID: UUID) async {
        guard let wav = turnAudioWAVs[turnID], !isStandaloneBusy else { return }
        try? await standaloneAudio.play(wav, emotion: .neutral)
    }

    private let languageModel = LocalLanguageModel()
    private let speech = ConversationSpeech()
    let speechModels = SpeechModelStore()
    let fullDuplex = FullDuplexStore()
    let rosBridge = ROSBridgeClient()
    private var conversation: Task<Void, Never>?
    private var activeDownloader: ResumableFileDownloader?
    private var downloadQueueTask: Task<Void, Never>?
    private var listener: NWListener?
    private var activeConnection: NWConnection?
    private var sseConnections: [ObjectIdentifier: NWConnection] = [:]
    private var latestDialogueEvent: DialogueEventPayload?
    private var turnCounter = 0
    private let maximumBytes = 1_920_000

    var activeLLMDisplayName: String {
        if let loadedModelID, let match = installedModels.first(where: { $0.id == loadedModelID }) {
            return match.name
        }
        if let match = installedModels.first(where: { $0.id == activeModelID }) {
            return match.name
        }
        return "未設定"
    }

    var isLLMLoaded: Bool {
        loadedModelID != nil
    }

    var hasSelectedLLMFile: Bool {
        installedModels.contains { $0.id == activeModelID }
    }

    var needsLLMLoad: Bool {
        hasSelectedLLMFile && !isLLMLoaded
    }

    var hasAnyPendingModelLoad: Bool {
        let needsASR = !useDirectAudioInput && speechModels.needsASRLoad
        let needsTTS = !skipDeviceTTSForUSB && speechModels.needsTTSLoad
        return needsLLMLoad || needsASR || needsTTS
    }

    var hasAnyLoadedModel: Bool {
        isLLMLoaded || speechModels.isASRLoaded || speechModels.isTTSLoaded
    }

    var currentMemoryMode: MemoryManagementMode {
        MemoryManagementMode.resolve(UserDefaults.standard.string(forKey: "memory.managementMode"))
    }

    var shouldOffloadBetweenStages: Bool {
        currentMemoryMode == .highIntelligence
    }

    func loadActiveLLM() async {
        guard let model = installedModels.first(where: { $0.id == activeModelID }) else {
            modelStatus = "モデルタブからLLMを選択してください"
            return
        }
        await selectModel(model)
    }

    func loadAllPendingModels() async {
        // Load TTS first while RAM is maximally free so Core ML ANE initialization / e5rt caching runs fastest,
        // then ASR, and finally the large LLM. Each load announces itself through the TTS voice.
        Task { try? await MaAIVAPStreamEngine.shared.ensureDownloaded() }
        prepareFinalTranscriber()
        if !skipDeviceTTSForUSB, speechModels.needsTTSLoad {
            await speechModels.loadActiveTTS()
        }
        if !useDirectAudioInput, speechModels.needsASRLoad {
            await speechModels.loadActiveASR()
        }
        if needsLLMLoad {
            await loadActiveLLM()
        }
    }

    func unloadAllForFullDuplex() async {
        await unloadModel()
        await FinalTranscriber.shared.unload()
        finalASRStatus = await FinalTranscriber.shared.status
        speechModels.unloadASR()
        speechModels.unloadTTS()
    }

    func applyPreset(_ preset: RecommendedPreset) async {
        guard !isPreparingModel, !speechModels.isPreparing, !fullDuplex.isDownloading else { return }
        switch preset.kind {
        case .fullDuplex:
            fullDuplex.selectedEngine = preset.kind.haruEngine ?? .mlx
            UserDefaults.standard.set("Full-Duplex (Haru)", forKey: "conversation.mode")
            if !fullDuplex.isModelInstalled {
                fullDuplex.startDownload()
                modelStatus = "プリセット「\(preset.title)」: Haru-4B のダウンロードを開始しました"
            } else {
                modelStatus = "プリセット「\(preset.title)」を適用しました。会話タブから開始できます。"
            }

        case let .pipeline(spec):
            UserDefaults.standard.set("ASR+LLM+TTS", forKey: "conversation.mode")
            UserDefaults.standard.set(spec.recommendedMode.rawValue, forKey: "memory.managementMode")
            modelStatus = "プリセット「\(preset.title)」: モデル情報を取得中..."

            // 1. ASR
            if let variant = spec.whisperVariant {
                if let installed = speechModels.installedWhisperModels.first(where: { $0.id == variant.id }) {
                    await speechModels.selectInstalledWhisper(installed)
                } else {
                    await speechModels.prepare(variant)
                }
            } else {
                speechModels.useAppleRecognition()
            }

            // 2. TTS
            if spec.ttsEngine == .irodoriV5 {
                if let installed = speechModels.installedIrodoriModels.first {
                    await speechModels.selectIrodoriModel(installed)
                } else {
                    let repo = spec.irodoriRepository?.trimmingCharacters(in: .whitespacesAndNewlines)
                    let targetRepo = (repo?.isEmpty == false) ? repo! : "sakasegawa/Irodori-TTS-v5-Small-GGUF"
                    let preferredQ = (spec.irodoriPreferredQuant ?? "q4_k").lowercased()
                    do {
                        let files = try await HuggingFaceCatalog.files(in: targetRepo)
                            .filter { !$0.name.lowercased().hasSuffix(".voice.gguf") }
                        let chosen = files.first(where: { $0.name.lowercased().contains(preferredQ) })
                            ?? files.first(where: { $0.name.lowercased().contains("q4_k") })
                            ?? files.first
                        if let chosen {
                            await speechModels.downloadIrodoriModel(chosen)
                        } else {
                            modelStatus = "Irodori-TTS の GGUF が見つかりませんでした（\(targetRepo)）"
                        }
                    } catch {
                        modelStatus = "Irodori-TTS 取得エラー: \(error.localizedDescription)"
                    }
                }
            } else if speechModels.synthesisEngine != spec.ttsEngine || (!spec.ttsEngine.isBuiltIn && !speechModels.isTTSLoaded) {
                await speechModels.prepareSynthesis(spec.ttsEngine)
            }

            // 3. LLM (download preferred quant if not already installed)
            let llmRepository = spec.llmRepository.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !llmRepository.isEmpty else {
                modelStatus = "プリセット「\(preset.title)」を適用しました"
                return
            }
            let preferredQuant = spec.llmPreferredQuant.lowercased()
            do {
                let files = try await HuggingFaceCatalog.files(in: llmRepository).filter { !$0.isProjector }
                let chosen = files.first(where: { $0.name.lowercased().contains(preferredQuant) })
                    ?? files.first(where: { $0.name.lowercased().contains("q4_k") })
                    ?? files.first
                guard let chosen else {
                    modelStatus = "プリセットのGGUFが見つかりませんでした（\(llmRepository)）"
                    return
                }
                if let existing = installedModels.first(where: { $0.id == chosen.name }) {
                    if shouldOffloadBetweenStages {
                        speechModels.unloadASR()
                        speechModels.unloadTTS()
                    }
                    await selectModel(existing)
                } else {
                    await downloadModel(chosen)
                    refreshStorage()
                    if let installed = installedModels.first(where: { $0.id == chosen.name }) {
                        if shouldOffloadBetweenStages {
                            speechModels.unloadASR()
                            speechModels.unloadTTS()
                        }
                        await selectModel(installed)
                    }
                }
                modelStatus = "プリセット「\(preset.title)」を適用しました"
            } catch {
                modelStatus = "プリセット適用エラー: \(error.localizedDescription)"
            }
        }
    }

    var useDirectAudioInput: Bool {
        UserDefaults.standard.bool(forKey: "conversation.directAudioInput")
            && (loadedLLMSupportsAudio || activeProjectorID != nil)
    }

    var estimatedLLMBytes: Int64 {
        let size = installedModels.first(where: { $0.id == (loadedModelID ?? activeModelID) })?.size
            ?? installedModelSize ?? 0
        let kvQuantized = UserDefaults.standard.object(forKey: "llm.kvCacheQuantized") as? Bool ?? true
        let base = ModelMemoryEstimator.llmMemoryBytes(fileSize: size, kvQuantized: kvQuantized)
        let projSize = installedProjectors.first(where: { $0.id == activeProjectorID })?.size ?? 0
        let projMem = Int64(Double(projSize) * 1.1)
        return base + projMem
    }

    var estimatedASRBytes: Int64 {
        if useDirectAudioInput { return 0 }
        let installedSize = speechModels.installedWhisperModels
            .first(where: { $0.id == speechModels.transcriptionModel })?.size
        return ModelMemoryEstimator.asrMemoryBytes(
            modelLabel: speechModels.transcriptionModel,
            installedSize: installedSize
        )
    }

    var estimatedTTSBytes: Int64 {
        if skipDeviceTTSForUSB { return 0 }
        return ModelMemoryEstimator.ttsMemoryBytes(engine: speechModels.synthesisEngine)
    }

    var conversationBudget: ConversationBudgetEstimate {
        ConversationBudgetEstimate.estimate(systemPrompt: systemPrompt(), history: history)
    }

    func isQueuedOrDownloading(_ file: HubModelFile) -> Bool {
        if activeDownloadFile?.id == file.id { return true }
        return downloadQueue.contains(where: { $0.id == file.id })
    }

    func enqueueDownload(_ model: HubModelFile) {
        if activeDownloadFile?.id == model.id {
            modelStatus = "\(model.name) は現在ダウンロード中です"
            return
        }
        if downloadQueue.contains(where: { $0.id == model.id }) {
            modelStatus = "\(model.name) はすでにダウンロード待機中です"
            return
        }
        downloadQueue.append(model)
        if activeDownloadFile != nil {
            modelStatus = "\(model.name) をダウンロードキューに追加しました（待機 \(downloadQueue.count) 件）"
        }
        startQueueProcessorIfNeeded()
    }

    func removeFromDownloadQueue(_ model: HubModelFile) {
        downloadQueue.removeAll { $0.id == model.id }
    }

    func pauseDownload() {
        guard activeDownloader != nil, !isDownloadPaused else { return }
        isDownloadPaused = true
        activeDownloader?.pause()
        if let name = activeDownloadFile?.name {
            modelStatus = "\(name) のダウンロードを一時停止しました"
        }
    }

    func resumeDownload() {
        guard activeDownloader != nil, isDownloadPaused else { return }
        isDownloadPaused = false
        activeDownloader?.resume()
        if let name = activeDownloadFile?.name {
            modelStatus = "\(name) のダウンロードを再開しました"
        }
    }

    func cancelAndDeleteDownload() {
        let name = activeDownloadFile?.name ?? "モデル"
        isDownloadPaused = false
        activeDownloader?.cancelAndDelete()
        modelStatus = "\(name) のダウンロードを中止して一時データを削除しました"
    }

    private func startQueueProcessorIfNeeded() {
        guard downloadQueueTask == nil else { return }
        downloadQueueTask = Task { [weak self] in
            defer { self?.downloadQueueTask = nil }
            while let self, !self.downloadQueue.isEmpty {
                let next = self.downloadQueue.removeFirst()
                await self.downloadModel(next)
            }
        }
    }

    func downloadModel(_ model: HubModelFile) async {
        guard activeDownloader == nil else {
            enqueueDownload(model)
            return
        }
        isPreparingModel = true
        activeDownloadFile = model
        isDownloadPaused = false
        defer {
            activeDownloader = nil
            activeDownloadFile = nil
            isDownloadPaused = false
            isPreparingModel = false
            downloadProgress = nil
            refreshStorage()
        }
        refreshStorage()
        if let freeStorage, freeStorage < model.size {
            modelStatus = "\(model.name) の保存に必要な空き容量が不足しています"
            return
        }
        modelStatus = "\(model.name) をダウンロード中"
        downloadProgress = ModelDownloadProgress(
            title: model.name,
            phase: "Hugging Faceからダウンロード中",
            received: 0,
            total: model.size,
            bytesPerSecond: nil
        )
        do {
            let file: URL = try await withCheckedThrowingContinuation { continuation in
                let downloader = ResumableFileDownloader(
                    file: model,
                    onProgress: { [weak self] progress in
                        Task { @MainActor in
                            guard let self, self.activeDownloadFile?.id == model.id else { return }
                            self.downloadProgress = progress
                            self.isDownloadPaused = progress.isPaused
                            self.refreshStorage()
                        }
                    },
                    onComplete: { result in
                        continuation.resume(with: result)
                    }
                )
                self.activeDownloader = downloader
                downloader.start()
            }
            defer { try? FileManager.default.removeItem(at: file) }
            downloadProgress = ModelDownloadProgress(
                title: model.name,
                phase: "モデルを登録中",
                received: model.size,
                total: model.size,
                fractionOverride: 1.0,
                bytesPerSecond: nil
            )
            modelStatus = "モデルを登録中"
            let installed = try await languageModel.install(file, name: model.name, move: true)
            modelStatus = "\(installed.name) を保存しました。ロードして使用できます。"
        } catch is CancellationError {
            modelStatus = "\(model.name) のダウンロードを中止しました"
        } catch {
            modelStatus = error.localizedDescription
        }
    }

    func refreshStorage() {
        wifiIPAddress = LocalNetworkInfo.wifiIPAddress()
        let root = URL(fileURLWithPath: NSHomeDirectory(), isDirectory: true)
        freeStorage = (try? root.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]))?
            .volumeAvailableCapacityForImportantUsage
        let size = (try? LocalLanguageModel.modelURL.resourceValues(forKeys: [.fileSizeKey]))?.fileSize
        installedModelSize = size.map(Int64.init)
        installedModels = LocalLanguageModel.registeredModels()
        installedProjectors = LocalLanguageModel.registeredProjectors()
        activeModelID = LocalLanguageModel.modelURL.lastPathComponent
        activeProjectorID = LocalLanguageModel.projectorURL?.lastPathComponent
        speechModels.refreshInstalled()
        Task { await syncLoadedLLMState() }
    }

    func syncLoadedLLMState() async {
        let state = await languageModel.loadedState()
        loadedModelID = state.modelID
        loadedArchitecture = state.architecture
        loadedLLMSupportsAudio = state.supportsAudio
        loadedContextSize = state.contextSize
        loadedToolDialect = state.toolDialect
    }

    func selectProjector(_ projector: InstalledLLM?) async {
        guard !isPreparingModel else { return }
        await languageModel.setProjector(projector)
        activeProjectorID = projector?.id
        loadedModelID = nil
        loadedArchitecture = nil
        loadedLLMSupportsAudio = false
        if let projector {
            modelStatus = "プロジェクタ \(projector.name) を設定しました。LLMをロードすると直接音声入力が使えます。"
        } else {
            UserDefaults.standard.set(false, forKey: "conversation.directAudioInput")
            modelStatus = "プロジェクタ（mmproj）を解除しました"
        }
        refreshStorage()
    }

    func importModel(_ result: Result<URL, Error>) async {
        guard !isPreparingModel else { return }
        isPreparingModel = true
        loadingOverlayTitle = "GGUFモデルを取り込み中"
        loadingOverlayDetail = "ファイルを検証して保存しています"
        loadingOverlayEstimatedSeconds = 4.0
        loadingOverlayStartedAt = Date()
        defer {
            loadingOverlayTitle = nil
            loadingOverlayDetail = nil
            loadingOverlayEstimatedSeconds = nil
            loadingOverlayStartedAt = nil
            isPreparingModel = false
            refreshStorage()
        }
        modelStatus = "モデルをコピー中"
        do {
            let installed = try await languageModel.install(result.get())
            modelStatus = "\(installed.name) を登録しました"
        } catch {
            modelStatus = error.localizedDescription
        }
    }

    func selectModel(_ model: InstalledLLM, announce: Bool = true) async {
        guard !isPreparingModel else { return }
        isPreparingModel = true
        loadingOverlayTitle = "LLMをロード中"
        loadingOverlayDetail = model.name
        loadingOverlayEstimatedSeconds = max(3.0, min(18.0, Double(model.size) / 350_000_000.0))
        loadingOverlayStartedAt = Date()
        defer {
            loadingOverlayTitle = nil
            loadingOverlayDetail = nil
            loadingOverlayEstimatedSeconds = nil
            loadingOverlayStartedAt = nil
            isPreparingModel = false
            refreshStorage()
        }
        modelStatus = "\(model.name) をロード中..."
        do {
            let result = try await languageModel.select(model)
            loadedModelID = model.id
            loadedArchitecture = result.architecture
            loadedLLMSupportsAudio = result.supportsAudio
            loadedContextSize = result.contextSize
            loadedToolDialect = result.toolDialect
            if !result.supportsAudio && UserDefaults.standard.bool(forKey: "conversation.directAudioInput") {
                UserDefaults.standard.set(false, forKey: "conversation.directAudioInput")
            }
            resetConversation()
            var notes: [String] = []
            if let arch = result.architecture, !arch.isEmpty {
                notes.append(arch)
            }
            notes.append("ctx \(result.contextSize)")
            if result.supportsAudio {
                notes.append("直接音声入力対応")
            }
            var extraNotices: [String] = []
            if result.projectorSkipped {
                extraNotices.append("設定中のmmprojは非対応のため自動スキップしました")
            }
            if result.contextDowngraded {
                extraNotices.append("空きメモリ保護のためコンテキストを \(result.requestedContextSize)→\(result.contextSize) に自動調整しました")
            }
            let baseMessage = "\(model.name)（\(notes.joined(separator: "・"))）をロードしました"
            modelStatus = extraNotices.isEmpty ? baseMessage : "\(baseMessage)。\(extraNotices.joined(separator: "。"))"
            triggerPrefixWarmup()
            if announce { Task { await speechModels.announceLoaded(.llm) } }
        } catch {
            await syncLoadedLLMState()
            modelStatus = error.localizedDescription
        }
    }

    /// The loaded LLM as the brain of `RobotPlanner`.
    func robotBrain(seed: UInt32 = .random(in: 0..<UInt32.max), maxTokens: Int = RobotPlanner.maxOutputTokens) async throws -> RobotPlanner.Think {
        try await languageModel.taskContext().brain(judges: languageModel.judges, seed: seed, maxTokens: maxTokens)
    }

    func unloadModel() async {
        guard !isPreparingModel else { return }
        await languageModel.unload()
        loadedModelID = nil
        loadedArchitecture = nil
        loadedToolDialect = nil
        modelStatus = "LLMをメモリから解放しました"
    }

    func deleteModel(_ model: InstalledLLM) async {
        guard !isPreparingModel else { return }
        do {
            try await languageModel.delete(model)
            await syncLoadedLLMState()
            refreshStorage()
            modelStatus = "\(model.name) を削除しました"
        } catch {
            modelStatus = error.localizedDescription
        }
    }

    func resetConversation() {
        guard conversation == nil else { return }
        let hadHistory = !history.isEmpty
        history.removeAll()
        turnAudioWAVs.removeAll()
        currentTurnAudioChunks.removeAll()
        transcript = ""
        reply = ""
        lastWebSearchOutcome = nil
        latestDialogueEvent = nil
        turnCounter = 0
        if hadHistory && LocalDreamingMemoryManager.shared.isAutoDreamingEnabled {
            Task { @MainActor [weak self] in
                guard let self else { return }
                if !self.isCascadeFullDuplexActive {
                    self.standaloneStatus = "記憶を整理中（Dreaming）..."
                }
                let res = await self.runDreamingNow(reason: "会話リセット")
                if !self.isCascadeFullDuplexActive {
                    self.standaloneStatus = res.message
                    try? await Task.sleep(for: .seconds(4))
                    if self.standaloneStatus == res.message {
                        self.standaloneStatus = "待機中"
                    }
                }
            }
        }
    }

    @discardableResult
    func runDreamingNow(reason: String = "手動実行") async -> DreamingRunResult {
        let result = await LocalDreamingMemoryManager.shared.runDreaming(
            using: languageModel,
            reason: reason,
            minPendingTurns: 1
        )
        if result.succeeded && (result.added > 0 || result.updated > 0 || result.deleted > 0) {
            triggerPrefixWarmup()
        }
        return result
    }

    private func broadcastDialogueEvent(transcript: String, reply: String, outcome: WebSearchOutcome?) {
        turnCounter += 1
        let detectedEmotion = SpeechTextPreprocessor.detectEmotion(in: reply)
        lastDetectedEmotion = detectedEmotion
        let payload = DialogueEventPayload.make(
            turn: turnCounter,
            transcript: transcript,
            reply: reply,
            emotion: detectedEmotion,
            outcome: outcome
        )
        latestDialogueEvent = payload
        LocalDreamingMemoryManager.shared.recordTurn(user: transcript, assistant: reply)
        rosBridge.publishDialogue(transcript: transcript, reply: reply)
        let frame = Data("data: \(payload.jsonLine())\n\n".utf8)
        for (id, conn) in sseConnections {
            conn.send(content: frame, completion: .contentProcessed { [weak self] error in
                if error != nil {
                    Task { @MainActor in
                        self?.removeSSEConnection(id)
                    }
                }
            })
        }
    }

    private func removeSSEConnection(_ id: ObjectIdentifier) {
        if let conn = sseConnections.removeValue(forKey: id) {
            conn.cancel()
        }
        sseClientCount = sseConnections.count
    }

    func authorizeSpeech() async {
        _ = await ConversationSpeech.authorize()
        refreshSpeechAuthorization()
    }

    func refreshSpeechAuthorization() {
        speechAuthorization = SFSpeechRecognizer.authorizationStatus()
    }

    private var promptWindowStartID: UUID?

    /// The recent turns given to the LLM. The window keeps its start until it is full, then drops to 8 turns:
    /// sliding by one turn each time would change the start of the prompt and throw away the whole KV cache.
    private func promptHistory() -> [ConversationTurn] {
        if let start = history.firstIndex(where: { $0.id == promptWindowStartID }) {
            let window = history[start...]
            let characters = window.reduce(0) { $0 + $1.user.count + $1.assistant.count }
            if window.count <= 8 || (window.count <= 16 && characters <= (loadedContextSize ?? 4_096) / 3) {
                return Array(window)
            }
        }
        let window = Array(history.suffix(8))
        promptWindowStartID = window.first?.id
        return window
    }

    private func triggerPrefixWarmup() {
        guard isLLMLoaded else { return }
        let system = systemPrompt()
        let currentHistory = promptHistory()
        prefixWarmupTask?.cancel()
        prefixWarmupTask = Task {
            await languageModel.warmUpPrefix(system: system, history: currentHistory)
        }
    }

    private var isFillerEnabled: Bool {
        UserDefaults.standard.object(forKey: "conversation.fillerEnabled") as? Bool ?? true
    }

    func toggleStandaloneRecording() async {
        if isRecording {
            finishStandaloneRecording()
            return
        }
        guard activeConnection == nil, !isStandaloneBusy else { return }
        isStandaloneBusy = true
        // Warm up the static system prompt + history KV cache in parallel while the user speaks.
        triggerPrefixWarmup()
        do {
            let canLiveASR = speechModels.transcriptionModel == nil
                && !useDirectAudioInput
                && speech.canUseLiveRecognition
            if canLiveASR {
                transcript = ""
                try await speech.startLiveRecognition { [weak self] partial in
                    self?.transcript = partial
                }
                isUsingLiveASR = true
                standaloneStatus = "聞き取り中 0:00"
            } else {
                isUsingLiveASR = false
                try await standaloneAudio.record()
                standaloneStatus = "録音中 0:00"
            }
            isRecording = true
            let startedAt = ProcessInfo.processInfo.systemUptime
            let prefixLabel = isUsingLiveASR ? "聞き取り中" : "録音中"
            recordingTimer = Task {
                while !Task.isCancelled {
                    try? await Task.sleep(for: .seconds(1))
                    guard !Task.isCancelled else { break }
                    let elapsed = Int(ProcessInfo.processInfo.systemUptime - startedAt)
                    standaloneStatus = String(format: "%@ %d:%02d", prefixLabel, elapsed / 60, elapsed % 60)
                }
            }
        } catch {
            isUsingLiveASR = false
            isStandaloneBusy = false
            standaloneStatus = error.localizedDescription
        }
    }

    private func finishStandaloneRecording() {
        guard isRecording else { return }
        recordingTimer?.cancel()
        recordingTimer = nil
        isRecording = false
        let usedLiveASR = isUsingLiveASR
        isUsingLiveASR = false
        standaloneTask = Task {
            defer {
                isStandaloneBusy = false
                isCancellingStandalone = false
                standaloneTask = nil
            }
            do {
                let skipTTS = isRunning && skipDeviceTTSForUSB
                let useStreamingPipeline = !shouldOffloadBetweenStages && !useDirectAudioInput && !skipTTS
                if usedLiveASR {
                    let turnStart = ProcessInfo.processInfo.systemUptime
                    standaloneStatus = "認識を確定中..."
                    let recognized = try await speech.finishLiveRecognition()
                    let asrSeconds = ProcessInfo.processInfo.systemUptime - turnStart
                    if useStreamingPipeline {
                        try await runStreamingStandaloneTurn(
                            pcm: nil,
                            preRecognizedText: recognized,
                            preAsrSeconds: asrSeconds,
                            turnStartOverride: turnStart
                        )
                    } else {
                        try await runNonStreamingWithText(recognized, skipTTS: skipTTS, turnStart: turnStart)
                    }
                } else {
                    let pcm = try standaloneAudio.endRecording(keepSessionActive: useStreamingPipeline)
                    if useStreamingPipeline {
                        try await runStreamingStandaloneTurn(pcm: pcm)
                    } else {
                        let startedAt = ProcessInfo.processInfo.systemUptime
                        let result = try await generateTurn(pcm, skipTTS: skipTTS) { self.standaloneStatus = $0 }
                        let readyAt = ProcessInfo.processInfo.systemUptime
                        if !result.wave.isEmpty {
                            lastLatencySummary = String(format: "初声 %.2f秒", readyAt - startedAt)
                            standaloneStatus = "応答を再生中"
                            try await standaloneAudio.play(result.wave, emotion: lastDetectedEmotion)
                        } else {
                            lastLatencySummary = String(format: "応答 %.2f秒（PC側TTS）", readyAt - startedAt)
                        }
                    }
                }
                standaloneStatus = "待機中"
            } catch {
                speech.cancelLiveRecognition()
                speech.stopDirectSpeech()
                standaloneAudio.endStreamingPlayback()
                let msg = Task.isCancelled ? "停止しました" : error.localizedDescription
                standaloneStatus = msg
                if !Task.isCancelled {
                    await speakLimitOrErrorNoticeIfNeeded(errorMessage: msg, useFullDuplexEngine: false)
                }
            }
        }
    }

    private func runNonStreamingWithText(_ text: String, skipTTS: Bool, turnStart: TimeInterval) async throws {
        transcript = text
        reply = ""
        lastWebSearchOutcome = nil
        let system = systemPrompt()
        standaloneStatus = "応答を生成中"
        let llmResult = try await languageModel.replyWithWebSearch(
            to: text,
            system: system,
            history: history,
            robot: RobotDemo.shared.companion,
            onStatus: { [weak self] msg in
                Task { @MainActor in self?.standaloneStatus = msg }
            },
            onPartialText: { [weak self] partial in
                let display = SpeechTextPreprocessor.cleanForDisplay(partial)
                guard !display.isEmpty else { return }
                Task { @MainActor in self?.reply = display }
            }
        )
        let displayReply = SpeechTextPreprocessor.cleanForDisplay(llmResult.reply)
        let finalReply = displayReply.isEmpty ? llmResult.reply : displayReply
        reply = finalReply
        lastWebSearchOutcome = llmResult.outcome
        await syncLoadedLLMState()
        history = Array((history + [ConversationTurn(user: text, assistant: finalReply)]).suffix(100))
        broadcastDialogueEvent(transcript: text, reply: finalReply, outcome: llmResult.outcome)
        if !skipTTS {
            if shouldOffloadBetweenStages, !speechModels.synthesisEngine.isBuiltIn {
                await unloadModel()
            }
            standaloneStatus = "応答音声を合成中"
            let wave = try await synthesizeTurn(finalReply)
            if shouldOffloadBetweenStages, !speechModels.synthesisEngine.isBuiltIn {
                speechModels.unloadTTS()
            }
            let readyAt = ProcessInfo.processInfo.systemUptime
            lastLatencySummary = String(format: "初声 %.2f秒", readyAt - turnStart)
            standaloneStatus = "応答を再生中"
            try await standaloneAudio.play(wave, emotion: lastDetectedEmotion)
        } else {
            let readyAt = ProcessInfo.processInfo.systemUptime
            lastLatencySummary = String(format: "応答 %.2f秒（PC側TTS）", readyAt - turnStart)
        }
    }

    /// 3-stage concurrent pipeline (LLM streaming || phrase TTS synthesis || audio playback)
    /// for lowest Time-To-First-Audio (TTFA) on iPhone standalone conversation.
    private func runStreamingStandaloneTurn(
        pcm: Data?,
        preRecognizedText: String? = nil,
        preAsrSeconds: Double? = nil,
        turnStartOverride: TimeInterval? = nil
    ) async throws {
        let turnStart = turnStartOverride ?? ProcessInfo.processInfo.systemUptime
        reply = ""
        lastWebSearchOutcome = nil
        lastLatencySummary = nil
        lastDetectedEmotion = .neutral

        let text: String
        let asrSeconds: Double
        if let preRecognizedText {
            text = preRecognizedText
            asrSeconds = preAsrSeconds ?? (ProcessInfo.processInfo.systemUptime - turnStart)
        } else if let pcm {
            transcript = ""
            standaloneStatus = "音声を認識中..."
            text = try await recognizeTurn(pcm)
            try Task.checkCancellation()
            asrSeconds = ProcessInfo.processInfo.systemUptime - turnStart
        } else {
            throw ConversationError.message("音声データがありません")
        }
        transcript = text

        let system = systemPrompt()
        let currentHistory = promptHistory()
        let language = UserDefaults.standard.string(forKey: "conversation.language") ?? "ja"
        let useAppleDirect = speechModels.synthesisEngine.isBuiltIn
        let allowFiller = isFillerEnabled
        let thinkingEnabled = LLMGenerationSettings.load().thinkingEnabled

        standaloneAudio.onPlaybackLevel = { [weak self] level in
            guard let self else { return }
            self.audioMeters.playbackAudioLevel = level
            self.audioMeters.isPlayingTTSAudio = level > 0.015
        }
        try standaloneAudio.beginStreamingPlayback()
        defer {
            speech.stopDirectSpeech()
            standaloneAudio.endStreamingPlayback()
            audioMeters.resetPlayback()
        }

        let (phraseStream, phraseContinuation) = AsyncStream<String>.makeStream()
        let (waveStream, waveContinuation) = AsyncStream<(wav: Data, emotion: SpeechEmotion, isFiller: Bool)>.makeStream()
        standaloneStatus = "応答を生成中..."

        var fillerPlayed = false
        let playFillerIfNeeded: @MainActor (String) -> Void = { [weak self] fillerText in
            guard let self, allowFiller, !fillerPlayed else { return }
            fillerPlayed = true
            if useAppleDirect {
                self.speech.enqueueDirectSpeech(fillerText, emotion: .gentle)
            } else {
                let cacheKey = "\(self.speechModels.synthesisEngine.rawValue):\(fillerText)"
                Task { @MainActor in
                    if let cached = self.fillerAudioCache[cacheKey] {
                        waveContinuation.yield((wav: cached, emotion: .gentle, isFiller: true))
                    } else if let synthesized = try? await self.synthesizeTurn(fillerText, emotion: .gentle) {
                        self.fillerAudioCache[cacheKey] = synthesized
                        waveContinuation.yield((wav: synthesized, emotion: .gentle, isFiller: true))
                    }
                }
            }
        }

        if thinkingEnabled {
            let thinkingFiller = language == "en" ? "Let me think." : "えっと、考えますね。"
            playFillerIfNeeded(thinkingFiller)
        }

        let llmTask = Task { () async throws -> (reply: String, outcome: WebSearchOutcome?) in
            defer { phraseContinuation.finish() }
            return try await languageModel.replyWithWebSearch(
                to: text,
                system: system,
                history: currentHistory,
                robot: RobotDemo.shared.companion,
                onStatus: { [weak self] message in
                    Task { @MainActor in
                        guard let self else { return }
                        if message.contains("DuckDuckGo で検索中") {
                            let searchFiller = language == "en" ? "Let me look that up." : "少し調べてみますね。"
                            playFillerIfNeeded(searchFiller)
                        }
                        if self.standaloneStatus != "応答を再生中" {
                            self.standaloneStatus = message
                        }
                    }
                },
                onPartialText: { [weak self] partial in
                    let display = SpeechTextPreprocessor.cleanForDisplay(partial)
                    guard !display.isEmpty else { return }
                    Task { @MainActor in
                        self?.reply = display
                    }
                },
                onPhrase: { phrase in
                    phraseContinuation.yield(phrase)
                }
            )
        }
        defer { llmTask.cancel() }

        var firstAudioSeconds: Double?
        let recordFirstAudio: @MainActor () -> Void = { [weak self] in
            guard firstAudioSeconds == nil else { return }
            let ttfa = ProcessInfo.processInfo.systemUptime - turnStart
            firstAudioSeconds = ttfa
            fillerPlayed = true
            self?.standaloneStatus = "応答を再生中"
            self?.lastLatencySummary = String(format: "ASR %.2f秒 ・ 初声 %.2f秒", asrSeconds, ttfa)
        }

        if useAppleDirect {
            // Zero-file direct AVSpeechSynthesizer queue with emotion-aware prosody.
            var activeEmotion: SpeechEmotion = .neutral
            for await phrase in phraseStream {
                try Task.checkCancellation()
                let prepared = SpeechTextPreprocessor.prepareWithEmotion(phrase, language: language)
                if prepared.emotion != .neutral {
                    activeEmotion = prepared.emotion
                    lastDetectedEmotion = activeEmotion
                }
                guard !prepared.spokenText.isEmpty else { continue }
                speech.enqueueDirectSpeech(prepared.spokenText, emotion: activeEmotion, onFirstStart: recordFirstAudio)
            }
            try Task.checkCancellation()
            await speech.waitForDirectSpeechFinished()
        } else {
            // 3-way pipeline for Kokoro / PocketTTS / Irodori-TTS v5:
            // LLM streams phrases -> synthesis task converts each chunk -> playback task plays.
            // Irodori-TTS v5 applies emotion natively via IRODORI_SPEECH_OPT_INSTRUCTIONS, so skip post pitch-shift.
            // Because diffusion TTS has fixed per-call latency (~2s), coalesce fine-grained phrases into
            // larger chunks (first complete sentence, then ~80+ chars or remainder) to eliminate inter-phrase gaps.
            let isIrodori = (speechModels.synthesisEngine == .irodoriV5)
            let isIrodoriNativeEmotion = (speechModels.synthesisEngine == .irodoriV5 || speechModels.synthesisEngine == .irodoriCoreML)
            let playbackTask = Task { @MainActor in
                for await item in waveStream {
                    try Task.checkCancellation()
                    if !item.isFiller {
                        recordFirstAudio()
                    }
                    try await standaloneAudio.playChunk(item.wav, emotion: isIrodoriNativeEmotion ? .neutral : item.emotion)
                }
            }
            defer { playbackTask.cancel() }

            var activeEmotion: SpeechEmotion = .neutral
            var pendingIrodoriText = ""
            var emittedFirstIrodoriChunk = false
            let sentenceEndings: Set<Character> = ["。", "！", "？", "!", "?", "\n"]

            func hasUnclosedIrodoriTag(_ s: String) -> Bool {
                // Check unclosed '[' ... ']'
                var bracketDepth = 0
                for ch in s {
                    if ch == "[" { bracketDepth += 1 }
                    else if ch == "]" { bracketDepth = max(0, bracketDepth - 1) }
                }
                if bracketDepth > 0 { return true }
                // Check unclosed '<scope>...</scope>'
                for scope in IrodoriV5Scope.allCases {
                    let opens = s.components(separatedBy: scope.open).count - 1
                    let closes = s.components(separatedBy: scope.close).count - 1
                    if opens > closes { return true }
                }
                return false
            }

            for await phrase in phraseStream {
                try Task.checkCancellation()
                let prepared = SpeechTextPreprocessor.prepareWithEmotion(
                    phrase,
                    language: language,
                    preserveIrodoriMarkup: isIrodoriNativeEmotion
                )
                if prepared.emotion != .neutral {
                    activeEmotion = prepared.emotion
                    lastDetectedEmotion = activeEmotion
                }
                guard !prepared.spokenText.isEmpty else { continue }

                if isIrodoriNativeEmotion {
                    pendingIrodoriText += prepared.spokenText
                    // Never send tag-only chunks (e.g. "[warm, smiling tone]") or split/unclosed tags to TTS,
                    // which otherwise cause a low-frequency "bwaan" noise artifact at utterance start.
                    let plainText = SpeechTextPreprocessor.stripIrodoriMarkup(pendingIrodoriText)
                    if plainText.isEmpty || hasUnclosedIrodoriTag(pendingIrodoriText) {
                        continue
                    }
                    let endsSentence = plainText.last.map { sentenceEndings.contains($0) } ?? false
                    let endsClause = plainText.last.map { $0 == "、" || $0 == "," } ?? false
                    let shouldFlush: Bool
                    if isIrodori {
                        // GGUF speech.cpp: coalesce larger chunks for fixed ~2s diffusion overhead.
                        if !emittedFirstIrodoriChunk {
                            shouldFlush = (endsSentence && plainText.count >= 12) || plainText.count >= 36
                        } else {
                            shouldFlush = (endsSentence && plainText.count >= 75) || plainText.count >= 110
                        }
                    } else {
                        // Core ML (35-60ms): flush the very first clause quickly to minimize TTFA.
                        if !emittedFirstIrodoriChunk {
                            shouldFlush = (endsSentence && plainText.count >= 4) || (endsClause && plainText.count >= 8) || plainText.count >= 18
                        } else {
                            shouldFlush = (endsSentence && plainText.count >= 4) || plainText.count >= 24
                        }
                    }
                    if shouldFlush {
                        let chunk = pendingIrodoriText
                        pendingIrodoriText = ""
                        emittedFirstIrodoriChunk = true
                        let wav = try await synthesizeTurn(chunk, emotion: activeEmotion)
                        try Task.checkCancellation()
                        waveContinuation.yield((wav: wav, emotion: activeEmotion, isFiller: false))
                    }
                } else {
                    let wav = try await synthesizeTurn(prepared.spokenText, emotion: activeEmotion)
                    try Task.checkCancellation()
                    waveContinuation.yield((wav: wav, emotion: activeEmotion, isFiller: false))
                }
            }
            if isIrodoriNativeEmotion, !pendingIrodoriText.isEmpty {
                let remainingPlain = SpeechTextPreprocessor.stripIrodoriMarkup(pendingIrodoriText)
                if !remainingPlain.isEmpty {
                    let safeChunk = hasUnclosedIrodoriTag(pendingIrodoriText) ? remainingPlain : pendingIrodoriText
                    try Task.checkCancellation()
                    let wav = try await synthesizeTurn(safeChunk, emotion: activeEmotion)
                    try Task.checkCancellation()
                    waveContinuation.yield((wav: wav, emotion: activeEmotion, isFiller: false))
                }
            }
            waveContinuation.finish()
            try await playbackTask.value
        }

        let llmResult = try await llmTask.value
        let displayReply = SpeechTextPreprocessor.cleanForDisplay(llmResult.reply)
        let finalReply = displayReply.isEmpty ? llmResult.reply : displayReply
        reply = finalReply
        lastWebSearchOutcome = llmResult.outcome
        await syncLoadedLLMState()
        history = Array((history + [ConversationTurn(user: text, assistant: finalReply)]).suffix(100))
        broadcastDialogueEvent(transcript: text, reply: finalReply, outcome: llmResult.outcome)

        let totalSeconds = ProcessInfo.processInfo.systemUptime - turnStart
        if let ttfa = firstAudioSeconds {
            lastLatencySummary = String(format: "ASR %.2f秒 ・ 初声 %.2f秒 ・ 全体 %.2f秒", asrSeconds, ttfa, totalSeconds)
        } else {
            lastLatencySummary = String(format: "ASR %.2f秒 ・ 全体 %.2f秒", asrSeconds, totalSeconds)
        }
    }

    func cancelStandalonePlayback() {
        if isCascadeFullDuplexActive {
            stopCascadeFullDuplex()
            return
        }
        isCancellingStandalone = true
        standaloneStatus = "中止しています（推論の区切りを待機中）..."
        standaloneTask?.cancel()
        speech.cancelLiveRecognition()
        speech.stopDirectSpeech()
        standaloneAudio.endStreamingPlayback()
        audioMeters.resetPlayback()
    }

    // MARK: - Cascade Full-Duplex (Step 1: Hardware AEC + Continuous Listening + Barge-In)

    func toggleCascadeFullDuplex() async {
        if isCascadeFullDuplexActive {
            stopCascadeFullDuplex()
        } else {
            await startCascadeFullDuplex()
        }
    }

    func startCascadeFullDuplex() async {
        guard activeConnection == nil, !isStandaloneBusy, !isCascadeFullDuplexActive else { return }
        if isRecording {
            cancelStandalonePlayback()
        }
        triggerPrefixWarmup()

        cascadeFullDuplexBargeInCount = 0
        cascadeFullDuplexProactiveCount = 0
        consecutiveProactiveCount = 0
        cascadeFullDuplexLastBackchannel = nil
        cascadeFullDuplexActiveUserText = nil
        cascadeFullDuplexSpokenSoFar = ""
        cascadeFullDuplexLastError = nil
        transcript = ""

        languageModel.judges.prepare()
        prepareFinalTranscriber()
        cascadeFullDuplexEngine.transcribeAgain = { [weak self] pcm in
            guard let self, self.finalASRStatus.hasPrefix("ready"),
                  let result = try? await FinalTranscriber.shared.transcribe(pcm16k: pcm) else { return nil }
            return result.text
        }
        cascadeFullDuplexEngine.recognitionHints = { [weak self] in
            guard let self else { return [] }
            let turns = self.history.suffix(6).filter { !$0.user.hasPrefix(Self.silenceNotePrefix) }
            return RecognitionHints.words(
                // Not the user's transcripts: a word heard wrong once would be favoured from then on.
                texts: turns.map(\.assistant) + [self.reply]
            ) + (RobotDemo.shared.joinsConversation ? RobotDemo.shared.names : [])
        }
        cascadeFullDuplexEngine.judgeReaction = { [weak self] text in
            guard let self else { return nil }
            let spoken = self.cascadeFullDuplexSpokenSoFar
            return await self.languageModel.judges.score(
                .reaction,
                prompt: LLMJudge.reactionPrompt(text: text, aiText: spoken.isEmpty ? String(self.reply.prefix(60)) : spoken),
                label: text,
                timeoutMs: 700
            )
        }
        cascadeFullDuplexEngine.onPartialTranscript = { [weak self] partial in
            guard let self, self.isCascadeFullDuplexActive else { return }
            self.transcript = partial
        }
        cascadeFullDuplexEngine.onCalibrationFinished = { [weak self] in
            guard let self, self.isCascadeFullDuplexActive, self.cascadeFullDuplexState == .calibrating else { return }
            self.cascadeFullDuplexState = .listening
            self.standaloneStatus = self.cascadeFullDuplexState.displayLabel
            self.scheduleProactiveCheck()
        }
        cascadeFullDuplexEngine.onUserSpeechStarted = { [weak self] in
            guard let self, self.isCascadeFullDuplexActive else { return }
            self.proactiveTimerTask?.cancel()
            self.proactiveTimerTask = nil
            self.warmTTSIfIdle()
            self.cascadeFullDuplexState = .userSpeaking
            self.standaloneStatus = self.cascadeFullDuplexState.displayLabel
        }
        cascadeFullDuplexEngine.onUserSpeechDiscarded = { [weak self] in
            guard let self, self.isCascadeFullDuplexActive, !self.isStandaloneBusy else { return }
            self.cascadeFullDuplexState = .listening
            self.standaloneStatus = self.cascadeFullDuplexState.displayLabel
            self.scheduleProactiveCheck()
        }
        cascadeFullDuplexEngine.onBackchannelWindow = { [weak self] in
            guard let self,
                  self.isCascadeFullDuplexActive,
                  self.cascadeFullDuplexBackchannelEnabled,
                  self.cascadeFullDuplexState == .userSpeaking,
                  !self.isStandaloneBusy else { return }
            if let clip = self.backchannelEngine.selectClip(for: self.transcript) {
                self.cascadeFullDuplexEngine.playBackchannelWAV(clip.wavData)
                self.cascadeFullDuplexLastBackchannel = clip.text
            }
        }
        cascadeFullDuplexEngine.onUserUtteranceReady = { [weak self] utterance in
            guard let self, self.isCascadeFullDuplexActive else { return }
            self.handleCascadeFullDuplexUtterance(utterance)
        }
        cascadeFullDuplexEngine.onBargeInDetected = { [weak self] in
            guard let self, self.isCascadeFullDuplexActive else { return }
            self.handleCascadeFullDuplexBargeIn()
        }
        cascadeFullDuplexEngine.onSoftPauseResumed = { [weak self] reason in
            guard let self, self.isCascadeFullDuplexActive else { return }
            self.standaloneStatus = "相槌・ノイズをスルーして発話再開（\(reason)）"
            Task { @MainActor [weak self] in
                try? await Task.sleep(for: .seconds(2))
                guard let self, self.isCascadeFullDuplexActive, self.cascadeFullDuplexState == .aiSpeaking else { return }
                self.standaloneStatus = self.cascadeFullDuplexState.displayLabel
            }
        }
        cascadeFullDuplexEngine.onInputLevel = { [weak self] level, floorDB in
            guard let self, self.isCascadeFullDuplexActive else { return }
            self.audioMeters.inputLevel = level
            self.audioMeters.noiseFloorDB = floorDB
        }
        cascadeFullDuplexEngine.onOutputLevel = { [weak self] level in
            guard let self else { return }
            self.audioMeters.playbackAudioLevel = level
            self.audioMeters.isPlayingTTSAudio = level > 0.015
        }
        cascadeFullDuplexEngine.onTurnTelemetry = { [weak self] summary in
            guard let self else { return }
            self.cascadeFullDuplexTurnTelemetry = summary
        }
        cascadeFullDuplexEngine.onWarmupProgress = { [weak self] title, detail in
            guard let self else { return }
            if let title {
                if self.loadingOverlayTitle != title {
                    self.loadingOverlayStartedAt = Date()
                    self.loadingOverlayEstimatedSeconds = 4.0
                }
                self.loadingOverlayTitle = title
                self.loadingOverlayDetail = detail
            } else if self.loadingOverlayTitle == "全二重AIモデルを準備中" {
                self.loadingOverlayTitle = nil
                self.loadingOverlayDetail = nil
                self.loadingOverlayEstimatedSeconds = nil
                self.loadingOverlayStartedAt = nil
            }
        }

        do {
            let preferAppleLiveASR = (speechModels.transcriptionModel == nil && !useDirectAudioInput)
            try await cascadeFullDuplexEngine.start(
                preferAppleLiveASR: preferAppleLiveASR,
                sensitivity: cascadeFullDuplexBargeInSensitivity,
                endOfTurnSilenceMs: cascadeFullDuplexSilenceMs
            )
            isCascadeFullDuplexActive = true
            cascadeFullDuplexAECActive = cascadeFullDuplexEngine.isVoiceProcessingActive
            cascadeFullDuplexASRMode = cascadeFullDuplexEngine.activeASRModeLabel
            cascadeFullDuplexState = .calibrating
            standaloneStatus = cascadeFullDuplexState.displayLabel

            // Hard safety timeout: never stay stuck in `.calibrating` beyond 1.0s.
            Task { @MainActor [weak self] in
                try? await Task.sleep(for: .milliseconds(1000))
                guard let self, self.isCascadeFullDuplexActive, self.cascadeFullDuplexState == .calibrating else { return }
                self.cascadeFullDuplexState = .listening
                self.standaloneStatus = self.cascadeFullDuplexState.displayLabel
                self.scheduleProactiveCheck()
            }

            warmTTSIfIdle()

            // Pre-synthesize cached backchannel clips in the active speaker's voice (~0.3s total on Irodori Core ML).
            if cascadeFullDuplexBackchannelEnabled {
                prewarmBackchannelsForCurrentVoice()
            }
        } catch {
            isCascadeFullDuplexActive = false
            cascadeFullDuplexAECActive = false
            cascadeFullDuplexASRMode = "エラー"
            cascadeFullDuplexLastError = error.localizedDescription
            cascadeFullDuplexState = .idle
            standaloneStatus = error.localizedDescription
        }
    }

    func stopCascadeFullDuplex() {
        proactiveTimerTask?.cancel()
        proactiveTimerTask = nil
        cascadeFullDuplexTurnTask?.cancel()
        cascadeFullDuplexTurnTask = nil
        cascadeFullDuplexEngine.stop()
        isCascadeFullDuplexActive = false
        cascadeFullDuplexAECActive = false
        cascadeFullDuplexASRMode = "停止中"
        cascadeFullDuplexTurnTelemetry = ""
        cascadeFullDuplexLastBackchannel = nil
        cascadeFullDuplexState = .idle
        audioMeters.resetAll()
        cascadeFullDuplexActiveUserText = nil
        cascadeFullDuplexSpokenSoFar = ""
        isStandaloneBusy = false
        standaloneStatus = "待機中"
    }

    func commitCascadeFullDuplexUtteranceNow() {
        guard isCascadeFullDuplexActive else { return }
        cascadeFullDuplexEngine.commitCurrentUtteranceNow()
    }

    private func handleCascadeFullDuplexBargeIn() {
        // Cancel ongoing LLM / TTS / proactive timer immediately and preserve what the AI had actually spoken so far.
        proactiveTimerTask?.cancel()
        proactiveTimerTask = nil
        consecutiveProactiveCount = 0
        cascadeFullDuplexTurnTask?.cancel()
        cascadeFullDuplexTurnTask = nil
        cascadeFullDuplexEngine.stopPlaybackImmediately()

        if let userText = cascadeFullDuplexActiveUserText {
            let spoken = cascadeFullDuplexSpokenSoFar.trimmingCharacters(in: .whitespacesAndNewlines)
            let fallbackPartial = reply.trimmingCharacters(in: .whitespacesAndNewlines)
            // A proactive remark that was never heard is not part of the conversation.
            let isProactive = userText.hasPrefix(Self.silenceNotePrefix)
            let preserved = !spoken.isEmpty ? spoken : (isProactive ? "" : fallbackPartial)
            if !preserved.isEmpty {
                let interruptedReply = "\(preserved)……（割り込みにより中断）"
                reply = interruptedReply
                history = Array((history + [ConversationTurn(user: userText, assistant: interruptedReply)]).suffix(100))
            }
        }
        cascadeFullDuplexActiveUserText = nil
        cascadeFullDuplexSpokenSoFar = ""
        isStandaloneBusy = false

        cascadeFullDuplexBargeInCount += 1
        cascadeFullDuplexState = .bargeIn
        standaloneStatus = cascadeFullDuplexState.displayLabel
        transcript = ""

        // Brief visual pulse for barge-in, then show active user speaking.
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(350))
            guard let self, self.isCascadeFullDuplexActive, self.cascadeFullDuplexState == .bargeIn else { return }
            self.cascadeFullDuplexState = .userSpeaking
            self.standaloneStatus = self.cascadeFullDuplexState.displayLabel
        }
    }

    private func improvedTranscript(live: String, pcm16k: Data) async -> String {
        // While the model loads, asking it would hold up the reply until it is ready.
        guard finalASRStatus.hasPrefix("ready") else { return live }
        do {
            guard let result = try await FinalTranscriber.shared.transcribe(pcm16k: pcm16k) else { return live }
            let chosen = FinalTranscriber.choose(live: live, final: result.text)
            transcriptLog.append(String(
                format: "%.0fms for %.1fs%@ | live: %@ | final: %@", result.elapsedMs, Double(pcm16k.count) / 32_000,
                chosen == live ? " kept live" : "", live, result.text
            ))
            if transcriptLog.count > 20 { transcriptLog.removeFirst() }
            return chosen
        } catch {
            transcriptLog.append("failed: \(error.localizedDescription)")
            if transcriptLog.count > 20 { transcriptLog.removeFirst() }
            return live
        }
    }

    private func handleCascadeFullDuplexUtterance(_ utterance: FullDuplexUtterance, isRemark: Bool = false) {
        guard isCascadeFullDuplexActive else { return }

        // The robot is moving: a "yes" or "thanks" does not stop it, anything else does.
        if !isRemark, RobotDemo.shared.isRunning {
            let turn = cascadeFullDuplexTurnGeneration
            cascadeFullDuplexEngine.setAIBusy(true)
            Task { @MainActor [weak self] in
                guard let self else { return }
                let live: String
                var heard = utterance
                switch utterance {
                case .text(let text, _): live = text
                case .pcm16k(let pcm):
                    live = await self.improvedTranscript(live: "", pcm16k: pcm)
                    heard = .text(live, pcm16k: pcm)
                }
                guard self.isCascadeFullDuplexActive, self.cascadeFullDuplexTurnGeneration == turn else { return }
                // A noise, or words that nobody could make out: no reason to stop.
                if live.isEmpty {
                    if !RobotDemo.shared.isRunning, !self.isStandaloneBusy {
                        self.cascadeFullDuplexEngine.setAIBusy(false)
                        self.cascadeFullDuplexState = .listening
                    }
                    return
                }
                let spoken = self.cascadeFullDuplexSpokenSoFar
                let score = await self.languageModel.judges.score(
                    .reaction, prompt: LLMJudge.reactionPrompt(text: live, aiText: spoken.isEmpty ? self.reply : spoken), label: live, timeoutMs: 700
                )
                guard self.isCascadeFullDuplexActive, self.cascadeFullDuplexTurnGeneration == turn else { return }
                if let score, score >= self.cascadeFullDuplexEngine.tuningParams.reactionMinScore {
                    if RobotDemo.shared.isRunning {
                        self.cascadeFullDuplexState = .aiThinking
                        self.standaloneStatus = "相槌と判断して、動作を続けています"
                    } else {
                        // It finished meanwhile: there is nothing left to say to a "yes".
                        self.cascadeFullDuplexEngine.setAIBusy(self.isStandaloneBusy)
                        if !self.isStandaloneBusy { self.cascadeFullDuplexState = .listening }
                    }
                    return
                }
                self.handleCascadeFullDuplexUtterance(heard, isRemark: true)
            }
            return
        }

        cascadeFullDuplexTurnTask?.cancel()
        cascadeFullDuplexTurnGeneration &+= 1
        let myGen = cascadeFullDuplexTurnGeneration
        cascadeFullDuplexEngine.setAIBusy(true)
        cascadeFullDuplexSpokenSoFar = ""
        cascadeFullDuplexLastError = nil
        isStandaloneBusy = true
        cascadeFullDuplexState = .aiThinking
        standaloneStatus = cascadeFullDuplexState.displayLabel

        cascadeFullDuplexTurnTask = Task { @MainActor [weak self] in
            guard let self else { return }
            defer {
                if self.cascadeFullDuplexTurnGeneration == myGen, self.isCascadeFullDuplexActive {
                    self.isStandaloneBusy = false
                    if self.cascadeFullDuplexState == .aiThinking || self.cascadeFullDuplexState == .aiSpeaking {
                        self.cascadeFullDuplexEngine.setAIBusy(false)
                        self.cascadeFullDuplexState = .listening
                        self.standaloneStatus = self.cascadeFullDuplexState.displayLabel
                    }
                }
            }
            do {
                let resolvedText: String
                switch utterance {
                case .text(let live, let pcm):
                    let liveText = live.trimmingCharacters(in: .whitespacesAndNewlines)
                    resolvedText = await self.improvedTranscript(live: liveText, pcm16k: pcm)
                    try Task.checkCancellation()
                case .pcm16k(let pcm):
                    self.standaloneStatus = "音声を認識中..."
                    let improved = await self.improvedTranscript(live: "", pcm16k: pcm)
                    try Task.checkCancellation()
                    if improved.isEmpty {
                        resolvedText = try await self.recognizeTurn(pcm).trimmingCharacters(in: .whitespacesAndNewlines)
                    } else {
                        resolvedText = improved
                    }
                    try Task.checkCancellation()
                }
                guard !resolvedText.isEmpty else {
                    self.isStandaloneBusy = false
                    self.cascadeFullDuplexEngine.setAIBusy(false)
                    self.cascadeFullDuplexState = .listening
                    self.standaloneStatus = self.cascadeFullDuplexState.displayLabel
                    self.scheduleProactiveCheck()
                    return
                }
                self.consecutiveProactiveCount = 0
                self.cascadeFullDuplexActiveUserText = resolvedText
                try await self.runCascadeFullDuplexTurn(userText: resolvedText)
                guard !Task.isCancelled, self.isCascadeFullDuplexActive else { return }
                self.cascadeFullDuplexActiveUserText = nil
                self.cascadeFullDuplexSpokenSoFar = ""
                self.isStandaloneBusy = false
                self.cascadeFullDuplexEngine.setAIBusy(false)
                self.cascadeFullDuplexState = .listening
                self.standaloneStatus = self.cascadeFullDuplexState.displayLabel
                self.cascadeFullDuplexEngine.resetSileroStateIfNeeded()
                self.triggerPrefixWarmup()
                self.scheduleProactiveCheck()
            } catch is CancellationError {
                // Interrupted by barge-in or user stop; state already transitioned cleanly.
            } catch {
                guard self.isCascadeFullDuplexActive else { return }
                let msg = error.localizedDescription
                let isBenignNoSpeech = msg.localizedCaseInsensitiveContains("No speech detected")
                    || msg.contains("音声が検出されませんでした")
                self.cascadeFullDuplexActiveUserText = nil
                self.cascadeFullDuplexSpokenSoFar = ""
                if isBenignNoSpeech {
                    // Keyboard taps or brief ambient noise that produced no recognizable speech:
                    // quietly return to listening and re-arm the proactive idle timer without error banner.
                    self.isStandaloneBusy = false
                    self.cascadeFullDuplexEngine.setAIBusy(false)
                    self.cascadeFullDuplexState = .listening
                    self.standaloneStatus = self.cascadeFullDuplexState.displayLabel
                    self.scheduleProactiveCheck()
                    return
                }
                self.cascadeFullDuplexLastError = msg
                self.standaloneStatus = "エラー: \(msg)"
                await self.speakLimitOrErrorNoticeIfNeeded(errorMessage: msg, useFullDuplexEngine: true)
                guard self.isCascadeFullDuplexActive else { return }
                self.isStandaloneBusy = false
                self.cascadeFullDuplexEngine.setAIBusy(false)
                self.cascadeFullDuplexState = .listening
                self.standaloneStatus = self.cascadeFullDuplexState.displayLabel
                self.scheduleProactiveCheck()
            }
        }
    }

    // MARK: - Step 3 (Backchannel Prewarm) & Step 4 (Proactive Scheduler)

    /// The first synthesis after a pause took 2.4 s on the phone against 0.2-0.6 s when warm. Run a throwaway
    /// one while the user is still talking, so the reply does not pay for it.
    private static func memorySummary() -> String {
        let memory = DeviceMemorySnapshot.capture()
        return "used=\(memory.appFootprint / 1_048_576)MB free=\(memory.availableBudget / 1_048_576)MB \(DeviceMemorySnapshot.addressSpaceSummary())"
    }

    private static let sessionLogKey = "fullDuplex.sessionLog"
    /// The log of the app's previous run, read once at launch: after a crash it is all that is left.
    private static let previousSessionLog = UserDefaults.standard.stringArray(forKey: sessionLogKey) ?? []

    private func saveSessionLog() {
        _ = Self.previousSessionLog
        var lines: [String] = Array(chunkTimeline.suffix(12))
        lines += cascadeFullDuplexEngine.audioStartLog
        lines += cascadeFullDuplexEngine.bargeInLog
        lines += cascadeFullDuplexEngine.blockedBargeInLog
        lines += cascadeFullDuplexEngine.turnEndLog
        lines += languageModel.judges.log
        lines += transcriptLog
        lines += speechModels.coreMLErrorLog
        UserDefaults.standard.set(lines, forKey: Self.sessionLogKey)
    }

    private func prepareFinalTranscriber() {
        Task {
            finalASRStatus = FinalTranscriber.file.isInstalled ? "loading" : "downloading"
            await FinalTranscriber.shared.prepare()
            finalASRStatus = await FinalTranscriber.shared.status
        }
    }

    private func warmTTSIfIdle() {
        guard ProcessInfo.processInfo.systemUptime - lastTTSUptime > 20 else { return }
        lastTTSUptime = ProcessInfo.processInfo.systemUptime
        Task { _ = try? await self.synthesizeTurn("はい。", emotion: .neutral, recordForExport: false) }
    }

    private func prewarmBackchannelsForCurrentVoice() {
        // Defer backchannel prewarm slightly and never run while an active turn is synthesizing,
        // so the very first conversational turn is never delayed behind 8 backchannel TTS jobs.
        let language = UserDefaults.standard.string(forKey: "conversation.language") ?? "ja"
        let refID = speechModels.activeIrodoriReferenceID?.uuidString ?? "default"
        let useRef = UserDefaults.standard.bool(forKey: IrodoriSynthesisConfig.useReferenceVoiceKey)
        let sig = "\(speechModels.synthesisEngine.rawValue)|\(speechModels.activeCoreMLModel.rawValue)|\(useRef)|\(refID)"
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(6))
            guard let self, self.isCascadeFullDuplexActive, !self.isStandaloneBusy else { return }
            self.backchannelEngine.prewarmIfNeeded(voiceSignature: sig, language: language) { [weak self] text in
                guard let self, self.isCascadeFullDuplexActive else { throw CancellationError() }
                guard !self.isStandaloneBusy, self.cascadeFullDuplexState == .listening else { return Data() }
                return try await self.synthesizeTurn(text, emotion: .gentle, recordForExport: false)
            }
        }
    }

    private func scheduleProactiveCheck() {
        proactiveTimerTask?.cancel()
        proactiveTimerTask = nil
        guard isCascadeFullDuplexActive,
              cascadeFullDuplexProactiveEnabled,
              cascadeFullDuplexState == .listening else {
            return
        }
        // Without an answer the gaps grow (10, 20, 40, 60 s, ... then 3 min), but the AI never goes silent for good.
        let baseSec = max(10.0, min(60.0, cascadeFullDuplexProactiveIdleSeconds))
        let delaySec = consecutiveProactiveCount >= 6
            ? 180.0
            : min(max(60.0, baseSec), baseSec * pow(2.0, Double(consecutiveProactiveCount)))
        proactiveTimerTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(delaySec))
            guard !Task.isCancelled,
                  let self,
                  self.isCascadeFullDuplexActive,
                  self.cascadeFullDuplexProactiveEnabled,
                  self.cascadeFullDuplexState == .listening else { return }
            guard !self.isStandaloneBusy else {
                self.scheduleProactiveCheck()
                return
            }
            self.triggerProactiveUtterance(idleSeconds: Int(delaySec))
        }
    }

    private func triggerProactiveUtterance(idleSeconds: Int) {
        cascadeFullDuplexTurnTask?.cancel()
        cascadeFullDuplexEngine.setAIBusy(true)
        let silenceNote = Self.silenceNote(seconds: idleSeconds)
        cascadeFullDuplexActiveUserText = silenceNote
        cascadeFullDuplexSpokenSoFar = ""
        // Otherwise a barge-in while thinking would store the previous reply a second time.
        reply = ""
        isStandaloneBusy = true
        cascadeFullDuplexState = .aiThinking
        standaloneStatus = "自発発話を検討中（割り込み可）..."
        let prompt = proactivePrompt(idleSeconds: idleSeconds)

        cascadeFullDuplexTurnTask = Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                let spoke = try await self.runCascadeFullDuplexTurn(userText: silenceNote, proactivePrompt: prompt)
                try Task.checkCancellation()
                if spoke { self.cascadeFullDuplexProactiveCount += 1 }
            } catch is CancellationError {
                // User started speaking / barge-in: yield immediately.
                return
            } catch {
                self.cascadeFullDuplexLastError = "自発発話: \(error.localizedDescription)"
            }
            guard !Task.isCancelled, self.isCascadeFullDuplexActive else { return }
            self.consecutiveProactiveCount += 1
            self.cascadeFullDuplexActiveUserText = nil
            self.cascadeFullDuplexSpokenSoFar = ""
            self.isStandaloneBusy = false
            self.cascadeFullDuplexEngine.setAIBusy(false)
            self.cascadeFullDuplexState = .listening
            self.standaloneStatus = self.cascadeFullDuplexState.displayLabel
            self.triggerPrefixWarmup()
            self.scheduleProactiveCheck()
        }
    }

    private static let silenceNotePrefix = "（無音 "

    private static func silenceNote(seconds: Int) -> String {
        "\(silenceNotePrefix)\(seconds)秒）"
    }

    /// The instruction for speaking up unprompted: the user's own prompt (or the default), then what was last said.
    private func proactivePrompt(idleSeconds: Int) -> String {
        let defaults = UserDefaults.standard
        let english = defaults.string(forKey: "conversation.language") == "en"
        let timeOfDay: String = switch Calendar.current.component(.hour, from: Date()) {
        case 5..<11: "朝"
        case 11..<17: "昼"
        case 17..<22: "夕方・夜"
        default: "深夜"
        }
        let custom = (defaults.string(forKey: CharacterSettingsView.proactivePromptKey) ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let memory = (defaults.string(forKey: "character.longTermMemory") ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)

        func short(_ text: String) -> String {
            // The model copies the opening laugh of whatever it is shown.
            let plain = text.replacingOccurrences(of: "^(ふふ|うふふ|えへへ)っ?[、！!。 ]*", with: "", options: .regularExpression)
            return plain.count > 120 ? "\(plain.prefix(120))…" : plain
        }
        // What the AI already said into the silence, and the exchange before that.
        let unanswered = Array(history.reversed().prefix(while: { $0.user.hasPrefix(Self.silenceNotePrefix) }).reversed())
        let lastExchange = history.dropLast(unanswered.count).last

        if english {
            var lines = custom.isEmpty
                ? ["(It has been quiet for about \(idleSeconds) seconds. Say one or two natural sentences in character.)"]
                : [custom
                    .replacingOccurrences(of: "{idle_seconds}", with: "\(idleSeconds)")
                    .replacingOccurrences(of: "{time_of_day}", with: timeOfDay)
                    .replacingOccurrences(of: "{long_term_memory}", with: memory)]
            if let lastExchange {
                lines.append("Last exchange - they said: \"\(short(lastExchange.user))\" You said: \"\(short(lastExchange.assistant))\"")
            }
            lines += unanswered.suffix(3).map { "You then said, without an answer: \"\(short($0.assistant))\"" }
            lines.append(unanswered.isEmpty
                ? "Continue that topic."
                : "Do not repeat yourself or ask again. Add one short remark related to the conversation.")
            lines.append("Output only [SILENT] if speaking now would clearly interrupt.")
            return lines.joined(separator: "\n")
        }

        var lines = custom.isEmpty
            ? ["（約\(idleSeconds)秒間、静かな時間が続いています。あなたから1〜2文で自然に話しかけてください。どうしても話しかけるべきでない場合だけ「[SILENT]」と出力してください。）"]
            : [custom
                .replacingOccurrences(of: "{idle_seconds}", with: "\(idleSeconds)")
                .replacingOccurrences(of: "{time_of_day}", with: timeOfDay)
                .replacingOccurrences(of: "{long_term_memory}", with: memory.isEmpty ? "（未登録）" : memory)]
        lines.append("【いまの会話の状況】")
        if let lastExchange {
            lines.append("- 最後のやり取り: 相手「\(short(lastExchange.user))」 → あなた「\(short(lastExchange.assistant))」")
        } else {
            lines.append("- まだ会話は始まっていません。今は\(timeOfDay)です。")
        }
        lines += unanswered.suffix(3).map { "- そのあとあなたがかけた言葉（返事なし）: 「\(short($0.assistant))」" }
        lines.append("【今回の話し方】")
        switch unanswered.count {
        case 0 where lastExchange != nil:
            lines.append("- 最後のやり取りの続きとして話す。関係のない新しい話題は出さない。")
        case 0:
            lines.append("- 軽いあいさつか、答えやすい質問をひとつ。")
        case 1:
            lines.append("- 上の「返事なし」の言葉と同じ題材・同じ質問は使わず、最後のやり取りの別の部分に触れる。")
        default:
            lines.append("- 上の「返事なし」の言葉に出てきた題材はもう話さない。少し離れた別の題材に移る。")
            lines.append("- 返事を求める質問はしない。独り言のように1文だけ。")
        }
        if !unanswered.isEmpty { lines.append("- 前と同じ言い出し（「ふふ」など）で始めない。") }
        lines.append("- 長期メモリの「（推測）」は確かではないので、会話に出ていなければ話題にしない。")
        lines.append("- この指示や無音の秒数には触れない。")
        return lines.joined(separator: "\n")
    }

    /// Speaks a short, clear TTS notice when generation stops due to token/context limits
    /// so users never mistake a limit error for slow inference.
    private func speakLimitOrErrorNoticeIfNeeded(errorMessage: String, useFullDuplexEngine: Bool) async {
        let spokenNotice: String?
        if errorMessage.contains("出力トークン") || errorMessage.contains("思考が長すぎて") {
            spokenNotice = "出力トークン数の上限に達したため、応答を完了できませんでした。設定から上限を増やすか、思考モードをオフにしてみてください。"
        } else if errorMessage.contains("入力が長すぎ") {
            spokenNotice = "入力が長すぎて応答できませんでした。システムプロンプトや履歴を短くしてみてください。"
        } else {
            spokenNotice = nil
        }
        guard let spokenNotice else { return }
        reply = "⚠️ \(errorMessage)"
        do {
            let wav = try await synthesizeTurn(spokenNotice, emotion: .gentle)
            if useFullDuplexEngine, isCascadeFullDuplexActive {
                try await cascadeFullDuplexEngine.playWAVChunk(wav, emotion: .neutral)
            } else {
                try await standaloneAudio.play(wav, emotion: .neutral)
            }
        } catch {
            // If TTS also fails, the visual error banner remains visible.
        }
    }

    /// Generates, synthesizes and plays one reply. With `proactivePrompt` the AI speaks up by itself: `userText` is
    /// then only the note kept in the history. Returns false when it chose to stay silent.
    @discardableResult
    private func runCascadeFullDuplexTurn(userText: String, proactivePrompt: String? = nil) async throws -> Bool {
        let turnStart = ProcessInfo.processInfo.systemUptime
        if proactivePrompt == nil { transcript = userText }
        reply = ""
        lastWebSearchOutcome = nil
        lastLatencySummary = nil
        lastDetectedEmotion = .neutral

        let system = systemPrompt()
        let currentHistory = promptHistory()
        let language = UserDefaults.standard.string(forKey: "conversation.language") ?? "ja"
        let isIrodoriGGUF = (speechModels.synthesisEngine == .irodoriV5)
        let isIrodoriNativeEmotion = (speechModels.synthesisEngine == .irodoriV5 || speechModels.synthesisEngine == .irodoriCoreML)

        let (phraseStream, phraseContinuation) = AsyncStream<String>.makeStream()
        let (waveStream, waveContinuation) = AsyncStream<(wav: Data, emotion: SpeechEmotion, displayChunk: String)>.makeStream()

        let llmTask = Task { () async throws -> (reply: String, outcome: WebSearchOutcome?) in
            defer { phraseContinuation.finish() }
            return try await languageModel.replyWithWebSearch(
                to: proactivePrompt ?? userText,
                system: system,
                history: currentHistory,
                allowSearch: proactivePrompt == nil,
                robot: RobotDemo.shared.companion,
                onStatus: { [weak self] message in
                    Task { @MainActor in
                        guard let self, self.isCascadeFullDuplexActive, self.cascadeFullDuplexState == .aiThinking else { return }
                        self.standaloneStatus = "\(message)（割り込み可）"
                    }
                },
                onPartialText: { [weak self] partial in
                    let display = SpeechTextPreprocessor.cleanForDisplay(partial)
                    guard !display.isEmpty, !(proactivePrompt != nil && partial.contains("[S")) else { return }
                    Task { @MainActor in
                        guard let self, !Task.isCancelled else { return }
                        self.reply = display
                    }
                },
                onPhrase: { phrase in
                    phraseContinuation.yield(phrase)
                }
            )
        }
        defer { llmTask.cancel() }

        let turnPlaybackEpoch = cascadeFullDuplexEngine.currentPlaybackEpoch
        var firstAudioSeconds: Double?
        var firstLLMPhraseSeconds: Double?
        var firstTTSSynthesisSeconds: Double?
        let playbackTask = Task { @MainActor in
            var lastPlayEnd: TimeInterval?
            for await item in waveStream {
                try Task.checkCancellation()
                guard self.cascadeFullDuplexEngine.currentPlaybackEpoch == turnPlaybackEpoch else {
                    throw CancellationError()
                }
                if firstAudioSeconds == nil {
                    let ttfa = ProcessInfo.processInfo.systemUptime - turnStart
                    firstAudioSeconds = ttfa
                    if let llmSec = firstLLMPhraseSeconds, let ttsSec = firstTTSSynthesisSeconds {
                        self.lastLatencySummary = String(format: "LLM %.2fs ・ TTS %.2fs ・ 初声 %.2fs（全二重）", llmSec, ttsSec, ttfa)
                    } else {
                        self.lastLatencySummary = String(format: "初声 %.2f秒（全二重）", ttfa)
                    }
                }
                self.cascadeFullDuplexState = .aiSpeaking
                self.standaloneStatus = self.cascadeFullDuplexState.displayLabel
                if !item.displayChunk.isEmpty {
                    self.cascadeFullDuplexSpokenSoFar += item.displayChunk
                }
                let playStart = ProcessInfo.processInfo.systemUptime
                self.chunkTimeline.append(String(
                    format: "play@%.2fs gap=%.2fs", playStart - turnStart, lastPlayEnd.map { playStart - $0 } ?? 0
                ))
                defer { lastPlayEnd = ProcessInfo.processInfo.systemUptime }
                try await self.cascadeFullDuplexEngine.playWAVChunk(
                    item.wav,
                    emotion: isIrodoriNativeEmotion ? .neutral : item.emotion,
                    expectedEpoch: turnPlaybackEpoch
                )
            }
        }
        defer {
            waveContinuation.finish()
            playbackTask.cancel()
        }

        var activeEmotion: SpeechEmotion = .neutral
        var pendingIrodoriText = ""
        var emittedFirstIrodoriChunk = false
        let sentenceEndings: Set<Character> = ["。", "！", "？", "!", "?", "\n"]

        func hasUnclosedIrodoriTag(_ s: String) -> Bool {
            var bracketDepth = 0
            for ch in s {
                if ch == "[" { bracketDepth += 1 }
                else if ch == "]" { bracketDepth = max(0, bracketDepth - 1) }
            }
            if bracketDepth > 0 { return true }
            for scope in IrodoriV5Scope.allCases {
                let opens = s.components(separatedBy: scope.open).count - 1
                let closes = s.components(separatedBy: scope.close).count - 1
                if opens > closes { return true }
            }
            return false
        }

        var choseSilence = false
        for await phrase in phraseStream {
            try Task.checkCancellation()
            if proactivePrompt != nil, choseSilence || phrase.uppercased().contains("SILENT") {
                choseSilence = true
                continue
            }
            let prepared = SpeechTextPreprocessor.prepareWithEmotion(
                phrase,
                language: language,
                preserveIrodoriMarkup: isIrodoriNativeEmotion
            )
            if prepared.emotion != .neutral {
                activeEmotion = prepared.emotion
                lastDetectedEmotion = activeEmotion
            }
            guard !prepared.spokenText.isEmpty else { continue }

            if isIrodoriNativeEmotion {
                pendingIrodoriText += prepared.spokenText
                let plainText = SpeechTextPreprocessor.stripIrodoriMarkup(pendingIrodoriText)
                if plainText.isEmpty || hasUnclosedIrodoriTag(pendingIrodoriText) {
                    continue
                }
                let endsSentence = plainText.last.map { sentenceEndings.contains($0) } ?? false
                let endsClause = plainText.last.map { $0 == "、" || $0 == "," } ?? false
                let shouldFlush: Bool
                if isIrodoriGGUF {
                    if !emittedFirstIrodoriChunk {
                        shouldFlush = (endsSentence && plainText.count >= 12) || plainText.count >= 36
                    } else {
                        shouldFlush = (endsSentence && plainText.count >= 75) || plainText.count >= 110
                    }
                } else {
                    if !emittedFirstIrodoriChunk {
                        shouldFlush = (endsSentence && plainText.count >= 4) || (endsClause && plainText.count >= 8) || plainText.count >= 18
                    } else {
                        shouldFlush = (endsSentence && plainText.count >= 6) || plainText.count >= 26
                    }
                }
                if shouldFlush {
                    let chunk = pendingIrodoriText
                    pendingIrodoriText = ""
                    emittedFirstIrodoriChunk = true
                    if firstLLMPhraseSeconds == nil {
                        firstLLMPhraseSeconds = ProcessInfo.processInfo.systemUptime - turnStart
                    }
                    let ttsStart = ProcessInfo.processInfo.systemUptime
                    let wav = try await synthesizeTurn(chunk, emotion: activeEmotion)
                    let ttsEnd = ProcessInfo.processInfo.systemUptime
                    chunkTimeline.append(String(
                        format: "text@%.2fs tts=%.2fs ready@%.2fs audio=%.2fs chars=%d model_load=%.2fs reloads=%d %@",
                        ttsStart - turnStart, ttsEnd - ttsStart, ttsEnd - turnStart,
                        Self.wavSeconds(wav), plainText.count,
                        (speechModels.lastCoreMLMetricsDetail?.loadMS ?? 0) / 1000,
                        speechModels.lastCoreMLMetricsDetail?.engineReloads ?? 0,
                        Self.memorySummary()
                    ))
                    saveSessionLog()
                    if chunkTimeline.count > 60 { chunkTimeline.removeFirst() }
                    if firstTTSSynthesisSeconds == nil {
                        firstTTSSynthesisSeconds = ProcessInfo.processInfo.systemUptime - ttsStart
                    }
                    try Task.checkCancellation()
                    let displayChunk = SpeechTextPreprocessor.cleanForDisplay(chunk)
                    waveContinuation.yield((wav: wav, emotion: activeEmotion, displayChunk: displayChunk))
                }
            } else {
                // Route all TTS engines (including built-in Apple TTS) through WAV -> VoiceProcessingIO
                // so hardware AEC cancels AI speech cleanly for barge-in.
                let wav = try await synthesizeTurn(prepared.spokenText, emotion: activeEmotion)
                try Task.checkCancellation()
                waveContinuation.yield((wav: wav, emotion: activeEmotion, displayChunk: prepared.spokenText))
            }
        }

        if isIrodoriNativeEmotion, !pendingIrodoriText.isEmpty {
            let remainingPlain = SpeechTextPreprocessor.stripIrodoriMarkup(pendingIrodoriText)
            if !remainingPlain.isEmpty {
                let safeChunk = hasUnclosedIrodoriTag(pendingIrodoriText) ? remainingPlain : pendingIrodoriText
                try Task.checkCancellation()
                let wav = try await synthesizeTurn(safeChunk, emotion: activeEmotion)
                try Task.checkCancellation()
                let displayChunk = SpeechTextPreprocessor.cleanForDisplay(safeChunk)
                waveContinuation.yield((wav: wav, emotion: activeEmotion, displayChunk: displayChunk))
            }
        }
        waveContinuation.finish()
        try await playbackTask.value

        let llmResult = try await llmTask.value
        try Task.checkCancellation()
        if proactivePrompt != nil, choseSilence || llmResult.reply.uppercased().contains("[SILENT]") {
            // Keep what was already said aloud, if the marker came after some speech.
            let spoken = cascadeFullDuplexSpokenSoFar.trimmingCharacters(in: .whitespacesAndNewlines)
            reply = spoken
            guard !spoken.isEmpty else { return false }
            history = Array((history + [ConversationTurn(user: userText, assistant: spoken)]).suffix(100))
            return true
        }
        let displayReply = SpeechTextPreprocessor.cleanForDisplay(llmResult.reply)
        let finalReply = displayReply.isEmpty ? llmResult.reply : displayReply
        reply = finalReply
        lastWebSearchOutcome = llmResult.outcome
        await syncLoadedLLMState()
        history = Array((history + [ConversationTurn(user: userText, assistant: finalReply)]).suffix(100))
        if proactivePrompt == nil {
            broadcastDialogueEvent(transcript: userText, reply: finalReply, outcome: llmResult.outcome)
        }

        let totalSeconds = ProcessInfo.processInfo.systemUptime - turnStart
        if let ttfa = firstAudioSeconds {
            if let llmSec = firstLLMPhraseSeconds, let ttsSec = firstTTSSynthesisSeconds {
                lastLatencySummary = String(format: "LLM %.2fs ・ TTS %.2fs ・ 初声 %.2fs ・ 全体 %.2fs", llmSec, ttsSec, ttfa, totalSeconds)
            } else {
                lastLatencySummary = String(format: "初声 %.2f秒 ・ 全体 %.2f秒（全二重）", ttfa, totalSeconds)
            }
        } else {
            lastLatencySummary = String(format: "全体 %.2f秒（全二重）", totalSeconds)
        }
        return true
    }

    func start() {
        guard !isStandaloneBusy else { return }
        wifiIPAddress = LocalNetworkInfo.wifiIPAddress()
        if skipDeviceTTSForUSB {
            speechModels.unloadTTS()
        }
        do {
            let parameters = NWParameters.tcp
            let listener: NWListener
            if allowWiFiAccess {
                listener = try NWListener(using: parameters, on: 8765)
            } else {
                parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: 8765)
                listener = try NWListener(using: parameters)
            }
            self.listener = listener
            isRunning = true
            status = "起動中"
            listener.stateUpdateHandler = { [weak self, weak listener] state in
                MainActor.assumeIsolated {
                    guard let self, let listener, self.listener === listener else { return }
                    switch state {
                    case .ready:
                        self.wifiIPAddress = LocalNetworkInfo.wifiIPAddress()
                        self.status = self.allowWiFiAccess ? "USB / Wi-Fi 接続待ち (8765)" : "USB 接続待ち (127.0.0.1:8765)"
                    case .failed(let error):
                        self.stop()
                        self.status = "起動エラー: \(error)"
                    default:
                        break
                    }
                }
            }
            listener.newConnectionHandler = { [weak self, weak listener] connection in
                MainActor.assumeIsolated {
                    guard let self, let listener, self.listener === listener else {
                        connection.cancel()
                        return
                    }
                    self.routeIncomingConnection(connection)
                }
            }
            listener.start(queue: .main)
        } catch {
            status = "起動エラー: \(error)"
        }
    }

    func stop() {
        listener?.cancel()
        listener = nil
        conversation?.cancel()
        conversation = nil
        activeConnection?.cancel()
        activeConnection = nil
        for conn in sseConnections.values {
            conn.cancel()
        }
        sseConnections.removeAll()
        sseClientCount = 0
        isRunning = false
        status = "停止中"
    }

    private func routeIncomingConnection(_ connection: NWConnection) {
        connection.start(queue: .main)
        connection.receive(minimumIncompleteLength: 4, maximumLength: 4) { [weak self] data, _, _, error in
            MainActor.assumeIsolated {
                guard let self, self.isRunning else {
                    connection.cancel()
                    return
                }
                guard error == nil, let data, data.count == 4 else {
                    connection.cancel()
                    return
                }
                if LocalHTTPBridge.isHTTPPrefix(data) {
                    self.readHTTPRequest(connection, buffer: data)
                    return
                }
                guard self.activeConnection == nil else {
                    connection.cancel()
                    return
                }
                self.handleBinaryConnection(connection, headerData: data)
            }
        }
    }

    private func readHTTPRequest(_ connection: NWConnection, buffer: Data) {
        let separator = Data("\r\n\r\n".utf8)
        if let headerRange = buffer.range(of: separator) {
            let parsed = LocalHTTPBridge.parseRequest(buffer)
            let contentLength = parsed?.headers["content-length"].flatMap(Int.init) ?? 0
            let bodyCount = buffer.count - buffer.distance(from: buffer.startIndex, to: headerRange.upperBound)
            if bodyCount >= contentLength {
                if let request = parsed {
                    handleHTTPRequest(request, on: connection)
                } else {
                    sendHTTPAndClose(
                        LocalHTTPBridge.makeResponse(status: "400 Bad Request", contentType: "text/plain; charset=utf-8", body: Data("Bad Request".utf8)),
                        on: connection
                    )
                }
                return
            }
        }
        guard buffer.count < 8_388_608 else {
            connection.cancel()
            return
        }
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { [weak self] chunk, _, isComplete, error in
            MainActor.assumeIsolated {
                guard let self else {
                    connection.cancel()
                    return
                }
                if let error {
                    _ = error
                    connection.cancel()
                    return
                }
                var updated = buffer
                if let chunk { updated.append(chunk) }
                if isComplete {
                    if let request = LocalHTTPBridge.parseRequest(updated) {
                        self.handleHTTPRequest(request, on: connection)
                    } else {
                        connection.cancel()
                    }
                    return
                }
                self.readHTTPRequest(connection, buffer: updated)
            }
        }
    }

    private static func wavSeconds(_ wav: Data) -> Double {
        guard wav.count > 44 else { return 0 }
        let start = wav.startIndex
        let byteRate = (0..<4).reduce(0) { $0 | Int(wav[start + 28 + $1]) << (8 * $1) }
        return byteRate > 0 ? Double(wav.count - 44) / Double(byteRate) : 0
    }

    private static func isLoopback(_ connection: NWConnection) -> Bool {
        guard case .hostPort(let host, _) = connection.endpoint else { return false }
        switch host {
        case .ipv4(let address): return address.isLoopback
        case .ipv6(let address): return address.isLoopback || (address.asIPv4?.isLoopback ?? false)
        default: return false
        }
    }

    private func sendJSON(_ payload: [String: Any], status: String = "200 OK", on connection: NWConnection) {
        let body = (try? JSONSerialization.data(withJSONObject: payload)) ?? Data("{}".utf8)
        sendHTTPAndClose(
            LocalHTTPBridge.makeResponse(status: status, contentType: "application/json; charset=utf-8", body: body),
            on: connection
        )
    }

    private func respond(
        on connection: NWConnection, to request: LocalHTTPRequest, _ work: @escaping @MainActor ([String: Any]) async throws -> [String: Any]
    ) {
        Task { @MainActor in
            do {
                let json = (try? JSONSerialization.jsonObject(with: request.body) as? [String: Any]) ?? [:]
                self.sendJSON(try await work(json), on: connection)
            } catch {
                self.sendJSON(["ok": false, "error": error.localizedDescription], status: "500 Internal Server Error", on: connection)
            }
        }
    }

    private func handleHTTPRequest(_ request: LocalHTTPRequest, on connection: NWConnection) {
        if request.method == "OPTIONS" {
            sendHTTPAndClose(
                LocalHTTPBridge.makeResponse(status: "204 No Content", contentType: "text/plain", body: Data()),
                on: connection
            )
            return
        }

        switch (request.method, request.path) {
        case ("GET", "/"), ("GET", "/index.html"):
            let html = Data(LocalHTTPBridge.webUIHTML().utf8)
            sendHTTPAndClose(
                LocalHTTPBridge.makeResponse(contentType: "text/html; charset=utf-8", body: html),
                on: connection
            )

        case ("GET", "/latest.json"):
            let body = Data((latestDialogueEvent?.jsonLine() ?? "{}").utf8)
            sendHTTPAndClose(
                LocalHTTPBridge.makeResponse(contentType: "application/json; charset=utf-8", body: body),
                on: connection
            )

        case ("GET", "/history.json"):
            let body = Data(LocalHTTPBridge.exportHistoryJSON(history).utf8)
            sendHTTPAndClose(
                LocalHTTPBridge.makeResponse(contentType: "application/json; charset=utf-8", body: body),
                on: connection
            )

        case ("GET", "/bridge.py"):
            let body = Data(LocalHTTPBridge.bridgePythonScript.utf8)
            sendHTTPAndClose(
                LocalHTTPBridge.makeResponse(
                    contentType: "text/x-python; charset=utf-8",
                    body: body,
                    extraHeaders: ["Content-Disposition": "attachment; filename=\"bridge.py\""]
                ),
                on: connection
            )

        case ("GET", "/events"):
            let id = ObjectIdentifier(connection)
            sseConnections[id] = connection
            sseClientCount = sseConnections.count
            connection.send(content: LocalHTTPBridge.makeSSEHeader(), completion: .contentProcessed { [weak self] error in
                Task { @MainActor in
                    guard let self else { return }
                    if error != nil {
                        self.removeSSEConnection(id)
                        return
                    }
                    // Watch for client disconnect
                    connection.receive(minimumIncompleteLength: 1, maximumLength: 64) { [weak self] _, _, isComplete, err in
                        Task { @MainActor in
                            if isComplete || err != nil {
                                self?.removeSSEConnection(id)
                            }
                        }
                    }
                }
            })

        case ("POST", "/api/chat"):
            Task {
                await handleHTTPChat(body: request.body, on: connection)
            }

        case ("POST", "/api/irodori/reference"):
            Task {
                await handleHTTPIrodoriReference(body: request.body, on: connection)
            }

        case ("GET", "/api/tts_models"):
            let installedKinds = speechModels.installedCoreMLModels.map(\.rawValue)
            let payload: [String: Any] = [
                "engine": speechModels.synthesisEngine.rawValue,
                "active_coreml_model": speechModels.activeCoreMLModel.rawValue,
                "installed_coreml_models": installedKinds,
                "fast_decoder_installed": speechModels.isCoreMLFastDecoderInstalled,
                "use_fast_decoder": speechModels.useCoreMLFastDecoder,
                "cached_speakers": speechModels.cachedCoreMLSpeakerCount,
                "max_cached_speakers": IrodoriCoreMLEngine.maxCachedSpeakers,
                "references": speechModels.irodoriReferenceItems.map { ["name": $0.name, "duration_seconds": $0.durationSeconds] },
            ]
            let body = (try? JSONSerialization.data(withJSONObject: payload)) ?? Data("{}".utf8)
            sendHTTPAndClose(
                LocalHTTPBridge.makeResponse(contentType: "application/json; charset=utf-8", body: body),
                on: connection
            )

        case ("GET", "/api/tuning"):
            var payload = cascadeFullDuplexEngine.tuningParams.toDictionary(sensitivity: cascadeFullDuplexBargeInSensitivity)
            payload["barge_in_sensitivity"] = cascadeFullDuplexBargeInSensitivity.rawValue
            payload["end_of_turn_silence_ms"] = cascadeFullDuplexSilenceMs
            payload["backchannel_enabled"] = cascadeFullDuplexBackchannelEnabled
            payload["proactive_enabled"] = cascadeFullDuplexProactiveEnabled
            payload["proactive_idle_seconds"] = cascadeFullDuplexProactiveIdleSeconds
            payload["thinking_enabled"] = UserDefaults.standard.bool(forKey: LLMGenerationSettings.thinkingEnabledKey)
            payload["system_prompt"] = UserDefaults.standard.string(forKey: "character.systemPrompt") ?? ""
            payload["long_term_memory"] = UserDefaults.standard.string(forKey: "character.longTermMemory") ?? ""
            payload["proactive_prompt"] = UserDefaults.standard.string(forKey: CharacterSettingsView.proactivePromptKey) ?? ""
            let body = (try? JSONSerialization.data(withJSONObject: payload)) ?? Data("{}".utf8)
            sendHTTPAndClose(
                LocalHTTPBridge.makeResponse(contentType: "application/json; charset=utf-8", body: body),
                on: connection
            )

        case ("POST", "/api/tuning"):
            if let json = (try? JSONSerialization.jsonObject(with: request.body)) as? [String: Any] {
                var params = cascadeFullDuplexEngine.tuningParams
                if let reset = json["reset_overrides"] as? Bool, reset {
                    params = FullDuplexTuningParams()
                }
                if let v = json["echo_model_barge_in"] as? Bool { params.echoModelBargeIn = v }
                if let v = (json["near_end_evidence_ms"] as? NSNumber)?.doubleValue { params.nearEndEvidenceMsOverride = max(30, min(390, v)) }
                if let v = json["linear_aec"] as? Bool { params.linearAEC = v }
                if let v = json["debug_tape"] as? Bool { params.debugTape = v }
                if let v = (json["barge_in_hold_ms"] as? NSNumber)?.doubleValue { params.bargeInHoldMsOverride = v }
                if let v = (json["barge_in_vad_threshold"] as? NSNumber)?.floatValue { params.bargeInVadThresholdOverride = v }
                if let v = (json["barge_in_echo_delta_db"] as? NSNumber)?.floatValue { params.bargeInEchoDeltaDBOverride = v }
                if let v = (json["barge_in_user_level_ratio"] as? NSNumber)?.floatValue { params.bargeInUserLevelRatioOverride = v }
                if let v = (json["ai_playback_echo_guard_ms"] as? NSNumber)?.doubleValue { params.aiPlaybackEchoGuardMs = max(0, min(1500, v)) }
                if let v = (json["playback_envelope_scale"] as? NSNumber)?.floatValue { params.playbackEnvelopeScale = max(0.0, min(1.5, v)) }
                if let v = (json["barge_in_pre_roll_ms"] as? NSNumber)?.doubleValue { params.bargeInPreRollMs = max(80, min(450, v)) }
                if let v = json["allow_energy_only_barge_in"] as? Bool { params.allowEnergyOnlyBargeIn = v }
                if let v = json["soft_pause_enabled"] as? Bool { params.softPauseEnabled = v }
                if let v = (json["voiceprint_reject_threshold"] as? NSNumber)?.floatValue { params.voiceprintRejectThreshold = max(0.70, min(0.99, v)) }
                if let v = json["vap_assist_enabled"] as? Bool { params.vapAssistEnabled = v }
                if let v = (json["vap_commit_threshold"] as? NSNumber)?.floatValue { params.vapCommitThreshold = max(0.5, min(0.99, v)) }
                if let v = (json["reaction_min_score"] as? NSNumber)?.floatValue { params.reactionMinScore = max(-5, min(20, v)) }
                if let v = (json["reaction_max_vap_user"] as? NSNumber)?.floatValue { params.reactionMaxVAPUser = max(0, min(1.01, v)) }
                if let v = (json["smart_turn_min_vap"] as? NSNumber)?.floatValue { params.smartTurnMinVAP = max(0, min(0.95, v)) }
                if json["retry_voice_processing"] as? Bool == true { CascadeFullDuplexAudioEngine.retryVoiceProcessing() }
                if let v = json["final_asr"] as? Bool { UserDefaults.standard.set(v, forKey: FinalTranscriber.enabledKey) }
                if let v = json["final_asr_device"] as? String, ["gpu", "cpu"].contains(v) {
                    UserDefaults.standard.set(v, forKey: FinalTranscriber.deviceKey)
                }
                if let v = json["vap_use_gpu"] as? Bool { UserDefaults.standard.set(v, forKey: MaAIVAPStreamEngine.useGPUKey) }
                if let v = (json["vad_speech_threshold"] as? NSNumber)?.floatValue { params.vadSpeechThreshold = max(0.1, min(0.95, v)) }
                if let v = (json["vad_silence_threshold"] as? NSNumber)?.floatValue { params.vadSilenceThreshold = max(0.05, min(0.85, v)) }
                if let v = (json["silero_boost_max_gain"] as? NSNumber)?.floatValue { params.sileroBoostMaxGain = max(1.0, min(16.0, v)) }
                if let v = (json["smart_turn_complete_threshold"] as? NSNumber)?.floatValue { params.smartTurnCompleteThreshold = max(0.2, min(0.95, v)) }
                if let v = (json["smart_turn_pause_ms"] as? NSNumber)?.doubleValue { params.smartTurnPauseMs = max(120, min(1200, v)) }
                if let v = (json["backchannel_max_turn_prob"] as? NSNumber)?.floatValue { params.backchannelMaxTurnProb = max(0.1, min(0.9, v)) }
                if let v = (json["backchannel_min_speech_ms"] as? NSNumber)?.doubleValue { params.backchannelMinSpeechMs = max(400, min(5000, v)) }
                cascadeFullDuplexEngine.updateTuning(params)

                if let s = json["barge_in_sensitivity"] as? String, let sens = BargeInSensitivity(rawValue: s) {
                    cascadeFullDuplexBargeInSensitivity = sens
                }
                if let v = (json["end_of_turn_silence_ms"] as? NSNumber)?.doubleValue {
                    cascadeFullDuplexSilenceMs = max(300, min(2500, v))
                }
                if let v = json["backchannel_enabled"] as? Bool {
                    cascadeFullDuplexBackchannelEnabled = v
                }
                if let v = json["proactive_enabled"] as? Bool {
                    cascadeFullDuplexProactiveEnabled = v
                }
                if let v = (json["proactive_idle_seconds"] as? NSNumber)?.doubleValue {
                    cascadeFullDuplexProactiveIdleSeconds = max(10, min(60, v))
                }
                if let v = json["thinking_enabled"] as? Bool {
                    UserDefaults.standard.set(v, forKey: LLMGenerationSettings.thinkingEnabledKey)
                }
                if let v = json["system_prompt"] as? String {
                    UserDefaults.standard.set(v, forKey: "character.systemPrompt")
                }
                if let v = json["long_term_memory"] as? String {
                    UserDefaults.standard.set(v, forKey: "character.longTermMemory")
                }
                if let v = json["proactive_prompt"] as? String {
                    UserDefaults.standard.set(v, forKey: CharacterSettingsView.proactivePromptKey)
                }
                var updated = cascadeFullDuplexEngine.tuningParams.toDictionary(sensitivity: cascadeFullDuplexBargeInSensitivity)
                updated["ok"] = true
                let body = (try? JSONSerialization.data(withJSONObject: updated)) ?? Data("{\"ok\":true}".utf8)
                sendHTTPAndClose(
                    LocalHTTPBridge.makeResponse(contentType: "application/json; charset=utf-8", body: body),
                    on: connection
                )
            } else {
                sendHTTPAndClose(
                    LocalHTTPBridge.makeResponse(
                        status: "400 Bad Request",
                        contentType: "application/json; charset=utf-8",
                        body: Data("{\"error\":\"invalid_json\"}".utf8)
                    ),
                    on: connection
                )
            }

        case ("GET", "/api/fullduplex/status"):
            let vpDiag = AIVoiceprintGuard.shared.diagnosticsSnapshot
            let nearEnd = cascadeFullDuplexEngine.nearEndDiagnostics
            let payload: [String: Any] = [
                "active": isCascadeFullDuplexActive,
                "state": cascadeFullDuplexState.rawValue,
                "aec_active": cascadeFullDuplexEngine.isVoiceProcessingActive,
                "asr_mode": cascadeFullDuplexASRMode,
                "turn_telemetry": cascadeFullDuplexTurnTelemetry,
                "silero_vad_active": cascadeFullDuplexEngine.isSileroVADActive,
                "vad_init_error": cascadeFullDuplexEngine.vadInitError,
                "smart_turn_active": cascadeFullDuplexEngine.isSmartTurnActive,
                "tap_callback_count": cascadeFullDuplexEngine.tapCallbackCount,
                "latest_rms_db": cascadeFullDuplexEngine.debugDiagnostics.rmsDB,
                "latest_silero_prob": cascadeFullDuplexEngine.debugDiagnostics.sileroProb,
                "ai_echo_floor_db": cascadeFullDuplexEngine.debugDiagnostics.echoFloorDB,
                "user_speech_ref_db": cascadeFullDuplexEngine.debugDiagnostics.userSpeechDB,
                "playback_envelope_db": cascadeFullDuplexEngine.debugDiagnostics.playbackEnvelopeDB,
                "is_playback_active": cascadeFullDuplexEngine.debugDiagnostics.isPlaybackActive,
                "last_barge_in_event": cascadeFullDuplexEngine.lastBargeInEvent,
                "audio_start_log": cascadeFullDuplexEngine.audioStartLog,
                "linear_aec_reduction_db": nearEnd.linearAECReductionDB,
                "chunk_timeline": chunkTimeline,
                "barge_in_log": cascadeFullDuplexEngine.bargeInLog,
                "barge_in_blocked": cascadeFullDuplexEngine.blockedBargeInLog,
                "turn_end_log": cascadeFullDuplexEngine.turnEndLog,
                "judge_log": languageModel.judges.log,
                "recognition_log": cascadeFullDuplexEngine.recognitionLog,
                "transcript_log": transcriptLog,
                "final_asr": finalASRStatus,
                "tts_error_log": speechModels.coreMLErrorLog,
                "memory": Self.memorySummary(),
                "previous_session": Self.previousSessionLog,
                "near_end_evidence_ms": nearEnd.evidenceMs,
                "near_end_score": nearEnd.score,
                "echo_leak_db": nearEnd.meanLeakDB,
                "echo_model_converged": nearEnd.converged,
                "echo_false_alarm_count": nearEnd.falseAlarmCount,
                "neural_vad_in_use": nearEnd.neuralVADInUse,
                "soft_pause_resumed_count": cascadeFullDuplexEngine.softPauseResumedCount,
                "voiceprint_enrolled": vpDiag.enrolled,
                "last_voiceprint_similarity": vpDiag.lastSimilarity,
                "last_voiceprint_decision": vpDiag.lastDecision,
                "vap_active": cascadeFullDuplexEngine.isVAPActive,
                "vap_init_error": cascadeFullDuplexEngine.vapInitError,
                "vap_backend": cascadeFullDuplexEngine.vapBackend,
                "vap_max_frame_ms": cascadeFullDuplexEngine.vapMaxFrameMs,
                "vap_v3_installed": MaAIVAPStreamEngine.isInstalled,
                "vap_last_summary": cascadeFullDuplexEngine.lastVAPResult?.summary ?? "",
                "vap_elapsed_ms": cascadeFullDuplexEngine.lastVAPResult?.elapsedMs ?? 0,
                "vap_p_now_user": cascadeFullDuplexEngine.lastVAPResult?.pNowUser ?? 0,
                "vap_p_now_ai": cascadeFullDuplexEngine.lastVAPResult?.pNowAI ?? 0,
                "vap_vad_user": cascadeFullDuplexEngine.lastVAPResult?.vadUser ?? 0,
                "vap_vad_ai": cascadeFullDuplexEngine.lastVAPResult?.vadAI ?? 0,
                "backchannel_ready_clips": backchannelEngine.cachedClipCount,
                "last_backchannel": cascadeFullDuplexLastBackchannel ?? "",
                "proactive_count": cascadeFullDuplexProactiveCount,
                "input_level": audioMeters.inputLevel,
                "noise_floor_db": audioMeters.noiseFloorDB,
                "barge_in_count": cascadeFullDuplexBargeInCount,
                "standalone_status": standaloneStatus,
                "last_error": cascadeFullDuplexLastError ?? "",
                "transcript": transcript,
                "reply": reply,
                "loaded_context_size": loadedContextSize ?? 0,
                "recommended_context_size": LLMGenerationSettings.recommendedContextSize(),
            ]
            let body = (try? JSONSerialization.data(withJSONObject: payload)) ?? Data("{}".utf8)
            sendHTTPAndClose(
                LocalHTTPBridge.makeResponse(contentType: "application/json; charset=utf-8", body: body),
                on: connection
            )

        case ("GET", "/api/duplex/tape"):
            // Raw microphone audio: never serve it to the network, only over USB (which arrives as loopback).
            let response: Data
            if !Self.isLoopback(connection) {
                response = LocalHTTPBridge.makeResponse(status: "403 Forbidden", contentType: "text/plain; charset=utf-8", body: Data("USB only".utf8))
            } else if let wav = cascadeFullDuplexEngine.debugTapeWAV() {
                response = LocalHTTPBridge.makeResponse(contentType: "audio/wav", body: wav)
            } else {
                response = LocalHTTPBridge.makeResponse(status: "404 Not Found", contentType: "text/plain; charset=utf-8", body: Data("Enable debug_tape first".utf8))
            }
            sendHTTPAndClose(response, on: connection)

        case ("POST", "/api/vap/bench"):
            Task { @MainActor in
                do {
                    let loadStart = ProcessInfo.processInfo.systemUptime
                    try await MaAIVAPCoreMLEngine.shared.ensureLoaded()
                    let loadMs = (ProcessInfo.processInfo.systemUptime - loadStart) * 1000.0
                    let dummy = [Float](repeating: 0, count: MaAIVAPCoreMLEngine.windowSamples)
                    var times: [Double] = []
                    var lastRes: MaAIVAPResult?
                    for _ in 0..<8 {
                        let r = try await MaAIVAPCoreMLEngine.shared.predict(userSamples16k: dummy, aiSamples16k: dummy)
                        times.append(r.elapsedMs)
                        lastRes = r
                    }
                    let avgMs = times.reduce(0, +) / Double(max(1, times.count))
                    let minMs = times.min() ?? 0
                    let maxMs = times.max() ?? 0
                    var v3: [[String: Any]] = []
                    if MaAIVAPStreamEngine.isInstalled {
                        for (device, threads) in [("cpu", Int32(1)), ("cpu", 2), ("cpu", 4), ("gpu", 2)] {
                            do {
                                v3.append(try await MaAIVAPStreamEngine.shared.benchmark(device: device, threads: threads).dictionary)
                            } catch {
                                v3.append(["device": device, "threads": Int(threads), "error": error.localizedDescription])
                            }
                        }
                    }
                    var asr: [[String: Any]] = []
                    if FinalTranscriber.file.isInstalled {
                        for (device, threads) in [("gpu", Int32(2)), ("cpu", 2), ("cpu", 4)] {
                            var entry: [String: Any] = ["device": device, "threads": Int(threads)]
                            do {
                                entry.merge(try await FinalTranscriber.shared.benchmark(device: device, threads: threads)) { $1 }
                            } catch {
                                entry["error"] = error.localizedDescription
                            }
                            asr.append(entry)
                        }
                    }
                    let payload: [String: Any] = [
                        "ok": true,
                        "asr_3s": asr,
                        "v3": v3,
                        "load_ms": loadMs,
                        "runs": times.count,
                        "min_ms": minMs,
                        "avg_ms": avgMs,
                        "max_ms": maxMs,
                        "last_summary": lastRes?.summary ?? "",
                    ]
                    let body = (try? JSONSerialization.data(withJSONObject: payload)) ?? Data("{\"ok\":true}".utf8)
                    self.sendHTTPAndClose(
                        LocalHTTPBridge.makeResponse(contentType: "application/json; charset=utf-8", body: body),
                        on: connection
                    )
                } catch {
                    let payload: [String: Any] = ["ok": false, "error": error.localizedDescription]
                    let body = (try? JSONSerialization.data(withJSONObject: payload)) ?? Data("{\"ok\":false}".utf8)
                    self.sendHTTPAndClose(
                        LocalHTTPBridge.makeResponse(status: "500 Internal Server Error", contentType: "application/json; charset=utf-8", body: body),
                        on: connection
                    )
                }
            }

        case ("GET", "/api/llm/models"):
            refreshStorage()
            let memory = DeviceMemorySnapshot.capture()
            sendJSON([
                "models": installedModels.map { ["name": $0.id, "bytes": $0.size] as [String: Any] },
                "loaded": loadedModelID ?? "", "context": loadedContextSize ?? 0, "status": modelStatus,
                "footprint_mb": memory.appFootprint / 1_048_576, "available_mb": memory.availableBudget / 1_048_576,
            ], on: connection)

        // Loads without the spoken announcement. An empty name unloads. `plan_adapter`: use what was learned for planning.
        case ("POST", "/api/llm/select"):
            Task { @MainActor in
                let json = (try? JSONSerialization.jsonObject(with: request.body) as? [String: Any]) ?? [:]
                let name = json["name"] as? String ?? ""
                let start = ProcessInfo.processInfo.systemUptime
                self.refreshStorage()
                if self.isCascadeFullDuplexActive {
                    self.sendJSON(["ok": false, "error": "conversation_running"], on: connection)
                    return
                }
                if let use = json["plan_adapter"] as? Bool { UserDefaults.standard.set(use, forKey: "llm.planAdapterEnabled") }
                if name.isEmpty {
                    await self.unloadModel()
                } else if let model = self.installedModels.first(where: { $0.id == name }) {
                    await self.selectModel(model, announce: false)
                }
                self.sendJSON([
                    "ok": (self.loadedModelID ?? "") == name, "status": self.modelStatus,
                    "plan_adapter": (try? await self.languageModel.taskContext().adapterName) ?? "",
                    "seconds": ProcessInfo.processInfo.systemUptime - start,
                    "available_mb": DeviceMemorySnapshot.capture().availableBudget / 1_048_576,
                ], on: connection)
            }

        // One answer of the loaded LLM next to the conversation, with timings: system, user, grammar, max_tokens, seed.
        case ("POST", "/api/llm/complete"):
            respond(on: connection, to: request) { json in
                let out = try await self.languageModel.taskContext().generate(
                    system: json["system"] as? String ?? "", user: json["user"] as? String ?? "", grammar: json["grammar"] as? String,
                    maxTokens: min(1024, json["max_tokens"] as? Int ?? 256), temperature: (json["temperature"] as? NSNumber)?.floatValue ?? 0.3,
                    seed: UInt32(clamping: json["seed"] as? Int ?? 0)
                )
                return [
                    "text": out.text, "prompt_tokens": out.promptTokens, "cached_tokens": out.cachedTokens, "output_tokens": out.outputTokens,
                    "prompt_ms": out.promptMs, "generate_ms": out.generateMs, "stopped_at_limit": out.stoppedAtLimit,
                    "evaluations": out.evaluations, "accepted_guesses": out.acceptedGuesses,
                    "sample_ms": out.sampleMs, "guess_ms": out.guessMs, "evaluate_ms": out.evaluateMs,
                    "available_mb": DeviceMemorySnapshot.capture().availableBudget / 1_048_576,
                ]
            }

        // The loaded LLM looks at a picture: image (base64 of a JPEG or PNG) and either question, grammar, max_tokens or `things`, a list to check. `close` frees the projector.
        case ("POST", "/api/llm/look"):
            respond(on: connection, to: request) { json in
                let eyes = try await self.languageModel.eyes()
                if json["close"] as? Bool == true { await eyes.close(); return ["available_mb": DeviceMemorySnapshot.capture().availableBudget / 1_048_576] }
                guard let picture = Data(base64Encoded: json["image"] as? String ?? "") else { throw ConversationError.message("image がありません") }
                let things = json["things"] as? [String] ?? []
                let out = things.isEmpty ? try await eyes.look(
                    at: picture, question: json["question"] as? String ?? "", grammar: json["grammar"] as? String, maxTokens: min(512, json["max_tokens"] as? Int ?? 160)
                ) : try await eyes.check(picture, for: Array(things.prefix(40)))
                return [
                    "text": out.text, "picture_tokens": out.pictureTokens, "prompt_tokens": out.promptTokens, "output_tokens": out.outputTokens,
                    "load_ms": out.loadMs, "see_ms": out.seeMs, "generate_ms": out.generateMs,
                    "available_mb": DeviceMemorySnapshot.capture().availableBudget / 1_048_576,
                ]
            }

        // Plans and carries out a request in the simulated home, all on the iPhone (see robot_sim/phone.py).
        case ("POST", "/api/robot/run"):
            respond(on: connection, to: request) { json in
                let think = try await self.robotBrain(seed: UInt32(clamping: json["seed"] as? Int ?? 0))
                return try await RobotRunJSON.run(json, think: think)
            }

        // The voice conversation without sound: judge, reply, plan and act. Body: `text`, `history` ([[user, AI]]),
        // `reset` (put the home back first), `mishap` (the name in the robot tab). The conversation on the screen stays as it is.
        case ("POST", "/api/robot/talk"):
            respond(on: connection, to: request) { json in
                let demo = RobotDemo.shared
                guard !self.isCascadeFullDuplexActive, !self.isStandaloneBusy else { return ["error": "conversation_running"] }
                let wasOn = demo.joinsConversation
                demo.joinsConversation = true
                defer { demo.joinsConversation = wasOn }
                if json["reset"] as? Bool == true { demo.resetHome() }
                if let name = json["mishap"] as? String, let mishap = RobotDemo.Mishap(rawValue: name) { demo.mishap = mishap }
                let turns = (json["history"] as? [[String]] ?? []).filter { $0.count == 2 }.map { ConversationTurn(user: $0[0], assistant: $0[1]) }
                let start = ProcessInfo.processInfo.systemUptime
                let phrases = TimedPhrases(start: start)
                demo.clearLog()
                let out = try await self.languageModel.replyWithWebSearch(
                    to: json["text"] as? String ?? "", system: self.systemPrompt(), history: turns, robot: demo.companion,
                    onPhrase: { phrases.add($0) }
                )
                return [
                    "reply": out.reply, "searched": out.outcome?.didSearch ?? false, "phrases": phrases.all,
                    "seconds": ProcessInfo.processInfo.systemUptime - start,
                    "steps": demo.entries.map(\.text), "judge": self.languageModel.judges.log.last { $0.hasPrefix("action") } ?? "",
                    "available_mb": DeviceMemorySnapshot.capture().availableBudget / 1_048_576,
                ]
            }

        case ("POST", "/api/robot/athome"):
            respond(on: connection, to: request) { json in
                let think = try await self.robotBrain(seed: UInt32(clamping: json["seed"] as? Int ?? 0), maxTokens: AtHomePlanner.maxOutputTokens)
                return try await AtHomeRunJSON.run(json, think: think)
            }

        case ("GET", "/api/transcripts"):
            let entries = LocalDreamingMemoryManager.shared.recentTranscripts(limit: 60)
            let payload: [[String: Any]] = entries.map {
                [
                    "id": $0.id,
                    "date": $0.dateString,
                    "timestamp": $0.timestamp,
                    "user": $0.user,
                    "assistant": $0.assistant,
                ]
            }
            let body = (try? JSONSerialization.data(withJSONObject: payload)) ?? Data("[]".utf8)
            sendHTTPAndClose(
                LocalHTTPBridge.makeResponse(contentType: "application/json; charset=utf-8", body: body),
                on: connection
            )

        case ("GET", "/api/dreaming"):
            let dm = LocalDreamingMemoryManager.shared
            let payload: [String: Any] = [
                "auto_enabled": dm.isAutoDreamingEnabled,
                "is_dreaming": dm.isDreaming,
                "pending_turns": dm.pendingTranscriptCount,
                "active_notes_count": dm.activeNotes.count,
                "backup_count": dm.backupCount,
                "last_status": dm.lastDreamStatus,
                "active_notes": dm.activeNotes.map { [
                    "id": $0.id,
                    "category": $0.category.rawValue,
                    "durability": $0.durability.rawValue,
                    "source": $0.source.rawValue,
                    "content": $0.content,
                    "observed_at": $0.observedAt,
                    "review_after": $0.reviewAfter ?? "",
                ] },
                "rendered_markdown": dm.renderInjectedMarkdown(),
            ]
            let body = (try? JSONSerialization.data(withJSONObject: payload)) ?? Data("{}".utf8)
            sendHTTPAndClose(
                LocalHTTPBridge.makeResponse(contentType: "application/json; charset=utf-8", body: body),
                on: connection
            )

        case ("POST", "/api/dreaming"):
            Task { @MainActor in
                let result = await self.runDreamingNow(reason: "HTTP API実行")
                let payload: [String: Any] = [
                    "ok": result.succeeded,
                    "added": result.added,
                    "updated": result.updated,
                    "deleted": result.deleted,
                    "processed_turns": result.processedTurns,
                    "message": result.message,
                    "rendered_markdown": LocalDreamingMemoryManager.shared.renderInjectedMarkdown(),
                ]
                let body = (try? JSONSerialization.data(withJSONObject: payload)) ?? Data("{}".utf8)
                self.sendHTTPAndClose(
                    LocalHTTPBridge.makeResponse(contentType: "application/json; charset=utf-8", body: body),
                    on: connection
                )
            }

        case ("POST", "/api/tts_bench"):
            Task {
                await handleHTTPTTSBench(body: request.body, on: connection)
            }

        case ("POST", "/api/tts_dialogue"):
            Task {
                await handleHTTPTTSDialogue(body: request.body, on: connection)
            }

        default:
            sendHTTPAndClose(
                LocalHTTPBridge.makeResponse(
                    status: "404 Not Found",
                    contentType: "application/json; charset=utf-8",
                    body: Data("{\"error\":\"not_found\"}".utf8)
                ),
                on: connection
            )
        }
    }

    private func handleHTTPChat(body: Data, on connection: NWConnection) async {
        guard let json = try? JSONSerialization.jsonObject(with: body) as? [String: Any],
              let text = (json["text"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
              !text.isEmpty else {
            sendHTTPAndClose(
                LocalHTTPBridge.makeResponse(
                    status: "400 Bad Request",
                    contentType: "application/json; charset=utf-8",
                    body: Data("{\"error\":\"text is required\"}".utf8)
                ),
                on: connection
            )
            return
        }
        guard !isStandaloneBusy else {
            sendHTTPAndClose(
                LocalHTTPBridge.makeResponse(
                    status: "409 Conflict",
                    contentType: "application/json; charset=utf-8",
                    body: Data("{\"error\":\"iPhone is busy\"}".utf8)
                ),
                on: connection
            )
            return
        }
        isStandaloneBusy = true
        defer { isStandaloneBusy = false }
        do {
            transcript = text
            let system = systemPrompt()
            let llmResult = try await languageModel.replyWithWebSearch(
                to: text,
                system: system,
                history: history
            )
            reply = llmResult.reply
            lastWebSearchOutcome = llmResult.outcome
            history = Array((history + [ConversationTurn(user: text, assistant: llmResult.reply)]).suffix(100))
            await syncLoadedLLMState()
            broadcastDialogueEvent(transcript: text, reply: llmResult.reply, outcome: llmResult.outcome)
            let responseBody = Data((latestDialogueEvent?.jsonLine() ?? "{}").utf8)
            sendHTTPAndClose(
                LocalHTTPBridge.makeResponse(contentType: "application/json; charset=utf-8", body: responseBody),
                on: connection
            )
        } catch {
            let errObj = ["error": error.localizedDescription]
            let errData = (try? JSONSerialization.data(withJSONObject: errObj)) ?? Data("{\"error\":\"failed\"}".utf8)
            sendHTTPAndClose(
                LocalHTTPBridge.makeResponse(
                    status: "500 Internal Server Error",
                    contentType: "application/json; charset=utf-8",
                    body: errData
                ),
                on: connection
            )
        }
    }

    private func handleHTTPIrodoriReference(body: Data, on connection: NWConnection) async {
        guard let json = try? JSONSerialization.jsonObject(with: body) as? [String: Any],
              let wavBase64 = json["wav_base64"] as? String,
              let wavData = Data(base64Encoded: wavBase64), !wavData.isEmpty else {
            sendHTTPAndClose(
                LocalHTTPBridge.makeResponse(
                    status: "400 Bad Request",
                    contentType: "application/json; charset=utf-8",
                    body: Data("{\"error\":\"wav_base64 is required\"}".utf8)
                ),
                on: connection
            )
            return
        }
        let name = (json["name"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let displayName = (name?.isEmpty == false) ? name! : "API参照音声"
        do {
            let item = try await speechModels.importIrodoriReferenceData(wavData, displayName: displayName)
            let payload: [String: Any] = [
                "id": item.id.uuidString,
                "name": item.name,
                "file_name": item.fileName,
                "duration_seconds": item.durationSeconds,
            ]
            let responseBody = (try? JSONSerialization.data(withJSONObject: payload)) ?? Data("{}".utf8)
            sendHTTPAndClose(
                LocalHTTPBridge.makeResponse(contentType: "application/json; charset=utf-8", body: responseBody),
                on: connection
            )
        } catch {
            let errObj = ["error": error.localizedDescription]
            let errData = (try? JSONSerialization.data(withJSONObject: errObj)) ?? Data("{\"error\":\"failed\"}".utf8)
            sendHTTPAndClose(
                LocalHTTPBridge.makeResponse(
                    status: "500 Internal Server Error",
                    contentType: "application/json; charset=utf-8",
                    body: errData
                ),
                on: connection
            )
        }
    }

    private func handleHTTPTTSBench(body: Data, on connection: NWConnection) async {
        guard let json = try? JSONSerialization.jsonObject(with: body) as? [String: Any],
              let text = (json["text"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
              !text.isEmpty else {
            sendHTTPAndClose(
                LocalHTTPBridge.makeResponse(
                    status: "400 Bad Request",
                    contentType: "application/json; charset=utf-8",
                    body: Data("{\"error\":\"text is required\"}".utf8)
                ),
                on: connection
            )
            return
        }
        guard !isStandaloneBusy else {
            sendHTTPAndClose(
                LocalHTTPBridge.makeResponse(
                    status: "409 Conflict",
                    contentType: "application/json; charset=utf-8",
                    body: Data("{\"error\":\"iPhone is busy\"}".utf8)
                ),
                on: connection
            )
            return
        }
        isStandaloneBusy = true
        defer { isStandaloneBusy = false }

        if let modelKindRaw = json["model_kind"] as? String, !modelKindRaw.isEmpty {
            UserDefaults.standard.set(modelKindRaw, forKey: IrodoriCoreMLEngine.activeModelKindKey)
        }
        if let useRef = json["use_reference"] as? Bool {
            UserDefaults.standard.set(useRef, forKey: IrodoriSynthesisConfig.useReferenceVoiceKey)
        }
        if let fastDec = json["fast_decoder"] as? Bool {
            UserDefaults.standard.set(fastDec, forKey: IrodoriCoreMLEngine.useFastDecoderKey)
        }
        if let compact = json["compact_memory"] as? Bool {
            UserDefaults.standard.set(compact, forKey: IrodoriCoreMLEngine.compactMemoryKey)
        }
        let playAudio = (json["play"] as? Bool) ?? false
        let returnWAV = (json["return_wav"] as? Bool) ?? false
        let refOverrideURL: URL? = (json["reference_name"] as? String).flatMap { speechModels.referenceURL(named: $0) }

        do {
            let started = ProcessInfo.processInfo.systemUptime
            let wave: Data
            if let generated = try await speechModels.synthesize(text, emotion: .neutral, referenceURLOverride: refOverrideURL) {
                wave = generated
            } else {
                wave = try await speech.synthesize(text, emotion: .neutral)
            }
            let elapsedMs = (ProcessInfo.processInfo.systemUptime - started) * 1000.0
            if playAudio {
                try await standaloneAudio.play(wave, emotion: .neutral)
            }
            var payload: [String: Any] = [
                "engine": speechModels.activeTTSDisplayName,
                "elapsed_ms": elapsedMs,
                "wav_bytes": wave.count,
                "playback_rate": Double(StandaloneAudio.playbackRate),
                "cached_speakers": speechModels.cachedCoreMLSpeakerCount,
            ]
            if let detail = speechModels.lastCoreMLMetricsDetail {
                payload["metrics"] = detail.toDictionary()
            }
            if returnWAV {
                payload["wav_base64"] = wave.base64EncodedString()
            }
            let responseBody = (try? JSONSerialization.data(withJSONObject: payload)) ?? Data("{}".utf8)
            sendHTTPAndClose(
                LocalHTTPBridge.makeResponse(contentType: "application/json; charset=utf-8", body: responseBody),
                on: connection
            )
        } catch {
            let errObj = ["error": error.localizedDescription]
            let errData = (try? JSONSerialization.data(withJSONObject: errObj)) ?? Data("{\"error\":\"failed\"}".utf8)
            sendHTTPAndClose(
                LocalHTTPBridge.makeResponse(
                    status: "500 Internal Server Error",
                    contentType: "application/json; charset=utf-8",
                    body: errData
                ),
                on: connection
            )
        }
    }

    private func handleHTTPTTSDialogue(body: Data, on connection: NWConnection) async {
        guard let json = try? JSONSerialization.jsonObject(with: body) as? [String: Any],
              let lines = json["lines"] as? [[String: Any]], !lines.isEmpty else {
            sendHTTPAndClose(
                LocalHTTPBridge.makeResponse(
                    status: "400 Bad Request",
                    contentType: "application/json; charset=utf-8",
                    body: Data("{\"error\":\"lines array is required\"}".utf8)
                ),
                on: connection
            )
            return
        }
        guard !isStandaloneBusy else {
            sendHTTPAndClose(
                LocalHTTPBridge.makeResponse(
                    status: "409 Conflict",
                    contentType: "application/json; charset=utf-8",
                    body: Data("{\"error\":\"iPhone is busy\"}".utf8)
                ),
                on: connection
            )
            return
        }
        isStandaloneBusy = true
        defer { isStandaloneBusy = false }

        let playAudio = (json["play"] as? Bool) ?? false
        var results: [[String: Any]] = []
        var waves: [Data] = []
        do {
            let totalStart = ProcessInfo.processInfo.systemUptime
            for entry in lines {
                guard let text = (entry["text"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
                      !text.isEmpty else { continue }
                let speaker = (entry["speaker"] as? String) ?? ""
                let refURL = speechModels.referenceURL(named: speaker)
                let started = ProcessInfo.processInfo.systemUptime
                let wave: Data
                if let generated = try await speechModels.synthesize(text, emotion: .neutral, referenceURLOverride: refURL) {
                    wave = generated
                } else {
                    wave = try await speech.synthesize(text, emotion: .neutral)
                }
                let elapsedMs = (ProcessInfo.processInfo.systemUptime - started) * 1000.0
                waves.append(wave)
                var item: [String: Any] = [
                    "speaker": speaker,
                    "text": text,
                    "elapsed_ms": elapsedMs,
                    "wav_bytes": wave.count,
                ]
                if let detail = speechModels.lastCoreMLMetricsDetail {
                    item["metrics"] = detail.toDictionary()
                }
                results.append(item)
            }
            let totalSynthMs = (ProcessInfo.processInfo.systemUptime - totalStart) * 1000.0
            if playAudio {
                for wave in waves {
                    try await standaloneAudio.play(wave, emotion: .neutral)
                }
            }
            let payload: [String: Any] = [
                "total_synth_ms": totalSynthMs,
                "cached_speakers": speechModels.cachedCoreMLSpeakerCount,
                "max_cached_speakers": IrodoriCoreMLEngine.maxCachedSpeakers,
                "results": results,
            ]
            let responseBody = (try? JSONSerialization.data(withJSONObject: payload)) ?? Data("{}".utf8)
            sendHTTPAndClose(
                LocalHTTPBridge.makeResponse(contentType: "application/json; charset=utf-8", body: responseBody),
                on: connection
            )
        } catch {
            let errObj = ["error": error.localizedDescription]
            let errData = (try? JSONSerialization.data(withJSONObject: errObj)) ?? Data("{\"error\":\"failed\"}".utf8)
            sendHTTPAndClose(
                LocalHTTPBridge.makeResponse(
                    status: "500 Internal Server Error",
                    contentType: "application/json; charset=utf-8",
                    body: errData
                ),
                on: connection
            )
        }
    }

    private func sendHTTPAndClose(_ data: Data, on connection: NWConnection) {
        connection.send(content: data, completion: .contentProcessed { _ in
            connection.cancel()
        })
    }

    private func handleBinaryConnection(_ connection: NWConnection, headerData data: Data) {
        activeConnection = connection
        DispatchQueue.main.asyncAfter(deadline: .now() + 10) { [weak self, weak connection] in
            guard let connection else { return }
            guard let self, self.conversation == nil else { return }
            self.finish(connection, status: "通信がタイムアウトしました")
        }
        let header = data.reduce(0) { ($0 << 8) | Int($1) }
        if header == 0x2000_0000 {
            startStreaming(connection)
            return
        }
        let isConversation = (header & 0x8000_0000) != 0
        let includeText = isConversation && (header & 0x4000_0000) != 0
        let byteCount = header & 0x3fff_ffff
        guard byteCount > 0, byteCount <= maximumBytes, byteCount.isMultiple(of: 2) else {
            finish(connection, status: "音声データの長さが範囲外です")
            return
        }
        connection.receive(minimumIncompleteLength: byteCount, maximumLength: byteCount) {
            [weak self] audio, _, _, error in
            MainActor.assumeIsolated {
                guard let self, self.activeConnection === connection else { return }
                guard error == nil, let audio, audio.count == byteCount else {
                    self.finish(connection, status: "音声データの受信に失敗しました")
                    return
                }
                if isConversation {
                    self.startConversation(audio, includeText: includeText, connection: connection)
                    return
                }

                var response = data
                response.append(audio)
                connection.send(content: response, completion: .contentProcessed { [weak self] error in
                    MainActor.assumeIsolated {
                        self?.finish(connection, status: error == nil ? "\(byteCount) バイトを返送しました" : "返送に失敗しました")
                    }
                })
            }
        }
    }

    private func startConversation(_ audio: Data, includeText: Bool, connection: NWConnection) {
        let skipTTS = skipDeviceTTSForUSB
        if skipTTS && !includeText {
            sendTurn(
                Data("PC側TTSモードが有効です。PC側で --events または --stream を指定してください".utf8),
                failed: true,
                connection: connection
            )
            return
        }
        conversation = Task {
            do {
                let result = try await generateTurn(audio, skipTTS: skipTTS) { self.status = $0 }
                if includeText {
                    let event = try JSONEncoder().encode(["transcript": result.text, "reply": result.response])
                    var count = UInt32(event.count).bigEndian
                    var payload = Data(bytes: &count, count: 4)
                    payload.append(event)
                    payload.append(result.wave)
                    sendTurn(payload, failed: false, connection: connection)
                } else {
                    sendTurn(result.wave, failed: false, connection: connection)
                }
            } catch {
                guard !Task.isCancelled else { return }
                sendTurn(Data(error.localizedDescription.utf8), failed: true, connection: connection)
            }
        }
        // The PC closes this connection when speech interrupts the current turn.
        connection.receive(minimumIncompleteLength: 1, maximumLength: 1) { [weak self, weak connection] _, _, _, _ in
            MainActor.assumeIsolated {
                guard let connection else { return }
                self?.finish(connection, status: "PCとの会話接続を終了しました")
            }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 60) { [weak self, weak connection] in
            guard let connection else { return }
            self?.finish(connection, status: "会話処理がタイムアウトしました")
        }
    }

    private func generateTurn(_ audio: Data, skipTTS: Bool = false, report: @escaping @MainActor (String) -> Void) async throws
        -> (text: String, response: String, wave: Data) {
        let offload = shouldOffloadBetweenStages
        let directAudio = useDirectAudioInput
        transcript = ""
        reply = ""
        lastWebSearchOutcome = nil
        let system = systemPrompt()
        let text: String
        let response: String

        if directAudio {
            if offload {
                speechModels.unloadASR()
                speechModels.unloadTTS()
            }
            let seconds = Double(audio.count) / 32_000.0
            text = String(format: "（直接音声入力・%.1f秒）", seconds)
            transcript = text
            report("LLMへ音声を直接入力して生成中")
            response = try await languageModel.replyToAudio(audio, system: system, history: history)
            await syncLoadedLLMState()
            try Task.checkCancellation()
        } else {
            if offload, speechModels.transcriptionModel != nil {
                await unloadModel()
                speechModels.unloadTTS()
            }
            report("音声を認識中")
            text = try await recognizeTurn(audio)
            if offload, speechModels.transcriptionModel != nil {
                speechModels.unloadASR()
            }
            try Task.checkCancellation()
            transcript = text
            report("応答を生成中")
            let llmResult = try await languageModel.replyWithWebSearch(
                to: text,
                system: system,
                history: history,
                onStatus: { message in
                    Task { @MainActor in report(message) }
                },
                onPartialText: { [weak self] partial in
                    let display = SpeechTextPreprocessor.cleanForDisplay(partial)
                    guard !display.isEmpty else { return }
                    Task { @MainActor in self?.reply = display }
                }
            )
            let cleanedReply = SpeechTextPreprocessor.cleanForDisplay(llmResult.reply)
            response = cleanedReply.isEmpty ? llmResult.reply : cleanedReply
            lastWebSearchOutcome = llmResult.outcome
            await syncLoadedLLMState()
            try Task.checkCancellation()
        }

        reply = response
        let wave: Data
        if skipTTS {
            wave = Data()
        } else {
            if offload, !speechModels.synthesisEngine.isBuiltIn {
                await unloadModel()
            }
            report("応答音声を合成中")
            wave = try await synthesizeTurn(response)
            if offload, !speechModels.synthesisEngine.isBuiltIn {
                speechModels.unloadTTS()
            }
            try Task.checkCancellation()
            guard wave.count <= 4_000_000 else {
                throw ConversationError.message("合成音声が長すぎます")
            }
        }
        history = Array((history + [ConversationTurn(user: text, assistant: response)]).suffix(100))
        broadcastDialogueEvent(transcript: text, reply: response, outcome: lastWebSearchOutcome)
        return (text, response, wave)
    }

    private func systemPrompt() -> String {
        let defaults = UserDefaults.standard
        let name = defaults.string(forKey: "character.name") ?? ""
        let instruction = defaults.string(forKey: "character.systemPrompt") ?? ""
        let memory = defaults.string(forKey: "character.longTermMemory") ?? ""
        let language = defaults.string(forKey: "conversation.language") ?? "ja"
        let isIrodoriEngine = (speechModels.synthesisEngine == .irodoriV5 || speechModels.synthesisEngine == .irodoriCoreML)
        let directionEnabled = (language == "ja" && isIrodoriEngine && SpeechTextPreprocessor.isLLMDirectionPromptEnabled)
        let instructionLanguage = language == "en"
            ? "Answer naturally and briefly in spoken English matching the user's language. Never mix unrelated scripts or use markdown symbols like **, ###, or bullet lists."
            : (directionEnabled
                ? "ユーザーの入力言語に合わせて話し言葉で短く自然に答えてください（関係のない他言語の文字は混ぜないでください）。音声読み上げ用なので、**太字**・###見出し・箇条書きなどのマークダウン記法は一切使わず、本文中の英単語は自然なカタカナで書いてください（ただし下記の英語演技タグだけはカタカナにせず半角英語のまま使用してください）。"
                : "ユーザーの入力言語に合わせて話し言葉で短く自然に答えてください（関係のない他言語の文字は混ぜないでください）。音声読み上げ用なので、**太字**・###見出し・箇条書きなどのマークダウン記法は一切使わず、英単語は自然なカタカナで書いてください。")
        let directionRule = directionEnabled
            ? "\n" + SpeechTextPreprocessor.irodoriDirectionSystemPrompt
            : ""
        // Without it, Gemma 4 E4B promised things it cannot do (send a message, go somewhere) in 13 of 36 replies, with it in none.
        let abilities = language == "ja" && RobotDemo.shared.joinsConversation
            ? "\nあなたは家にいるロボットで、家の中を動き、物を運んだり、家にいる人に話しかけたりできます。外へ出ることや、その場にいない人へ連絡を送ることはできません。"
            : language == "ja"
            ? "\nあなたは相手のスマホの中にいて、声で話すことしかできません。その場にいる人へ声をかけることはできますが、その場にいない人へ連絡を送ることはできません。"
            : ""
        return instructionLanguage + abilities
            + (name.isEmpty ? "" : "\n名前: " + name)
            + (instruction.isEmpty ? "" : "\n" + instruction)
            + directionRule
            + (memory.isEmpty ? "" : "\n長期メモリ:\n" + memory)

    }

    private func recognizeTurn(_ audio: Data) async throws -> String {
        let text: String
        if let recognized = try await speechModels.recognize(audio) {
            text = recognized
        } else {
            guard SFSpeechRecognizer.authorizationStatus() == .authorized else {
                throw ConversationError.message("iPhoneで音声認識を許可してください")
            }
            text = try await speech.recognize(audio)
        }
        return text
    }

    private func synthesizeTurn(_ response: String, emotion: SpeechEmotion? = nil, recordForExport: Bool = true) async throws -> Data {
        let language = UserDefaults.standard.string(forKey: "conversation.language") ?? "ja"
        let isIrodori = (speechModels.synthesisEngine == .irodoriV5 || speechModels.synthesisEngine == .irodoriCoreML)
        let prepared = SpeechTextPreprocessor.prepareWithEmotion(response, language: language, preserveIrodoriMarkup: isIrodori)
        let target = prepared.spokenText.isEmpty ? response : prepared.spokenText
        let effectiveEmotion = emotion ?? prepared.emotion
        let wav: Data
        if let generated = try await speechModels.synthesize(target, emotion: effectiveEmotion) {
            wav = generated
        } else {
            wav = try await speech.synthesize(target, emotion: effectiveEmotion)
        }
        lastTTSUptime = ProcessInfo.processInfo.systemUptime
        if recordForExport && wav.count > 44 {
            currentTurnAudioChunks.append(wav)
            AIVoiceprintGuard.shared.enrollAITTSWav(wav)
        }
        return wav
    }

    // MARK: - Component Standalone Benchmarks (ASR / LLM / TTS)

    func startBenchmarkRecording() async throws {
        guard !isRunning, !isStandaloneBusy else {
            throw ConversationError.message("他の音声処理が実行中です")
        }
        try await standaloneAudio.record()
    }

    func stopBenchmarkRecording() throws -> Data {
        try standaloneAudio.endRecording()
    }

    func runASRBenchmark(pcm: Data) async throws -> (text: String, elapsedMs: Double) {
        let started = ProcessInfo.processInfo.systemUptime
        let recognized = try await recognizeTurn(pcm)
        let elapsedMs = (ProcessInfo.processInfo.systemUptime - started) * 1000.0
        return (recognized, elapsedMs)
    }

    func retryLastTurnWithWebSearch() async {
        guard !isStandaloneBusy, !isRunning, let lastTurn = history.last else { return }
        isStandaloneBusy = true
        defer { isStandaloneBusy = false }
        let priorHistory = Array(history.dropLast())
        let queryOverride = lastWebSearchOutcome?.query
        let system = systemPrompt()
        do {
            standaloneStatus = "Web検索を再実行中..."
            let llmResult = try await languageModel.replyWithWebSearch(
                to: lastTurn.user,
                system: system,
                history: priorHistory,
                forceSearch: true,
                overrideQuery: queryOverride,
                onStatus: { [weak self] message in
                    Task { @MainActor in self?.standaloneStatus = message }
                }
            )
            lastWebSearchOutcome = llmResult.outcome
            reply = llmResult.reply
            history = Array((priorHistory + [ConversationTurn(user: lastTurn.user, assistant: llmResult.reply)]).suffix(100))
            broadcastDialogueEvent(transcript: lastTurn.user, reply: llmResult.reply, outcome: llmResult.outcome)
            await syncLoadedLLMState()
            standaloneStatus = "応答を再生中"
            let wave = try await synthesizeTurn(llmResult.reply)
            try await standaloneAudio.play(wave)
            standaloneStatus = "待機中"
        } catch {
            standaloneStatus = Task.isCancelled ? "停止しました" : error.localizedDescription
        }
    }

    func runLLMBenchmark(
        prompt: String,
        includeSystemPrompt: Bool,
        history: [ConversationTurn] = [],
        forceSearch: Bool = false,
        overrideQuery: String? = nil,
        onStatus: (@Sendable (String) -> Void)? = nil
    ) async throws -> (reply: String, elapsedMs: Double, webSearchOutcome: WebSearchOutcome?) {
        let trimmed = prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw ConversationError.message("入力テキストを入力してください")
        }
        let system = includeSystemPrompt ? systemPrompt() : "日本語で短く自然に答えてください。"
        let started = ProcessInfo.processInfo.systemUptime
        let result = try await languageModel.replyWithWebSearch(
            to: trimmed,
            system: system,
            history: history,
            forceSearch: forceSearch,
            overrideQuery: overrideQuery,
            onStatus: onStatus
        )
        let elapsedMs = (ProcessInfo.processInfo.systemUptime - started) * 1000.0
        lastWebSearchOutcome = result.outcome
        await syncLoadedLLMState()
        return (result.reply, elapsedMs, result.outcome)
    }

    func runLLMDirectAudioBenchmark(
        pcm: Data,
        history: [ConversationTurn] = []
    ) async throws -> (reply: String, elapsedMs: Double) {
        let system = systemPrompt()
        let started = ProcessInfo.processInfo.systemUptime
        let generated = try await languageModel.replyToAudio(pcm, system: system, history: history)
        let elapsedMs = (ProcessInfo.processInfo.systemUptime - started) * 1000.0
        await syncLoadedLLMState()
        return (generated, elapsedMs)
    }

    func runTTSPreset(
        _ preset: TTSBenchmarkPreset,
        onPhase: (@MainActor (String) -> Void)? = nil
    ) async throws -> TTSPresetRunResult {
        let language = UserDefaults.standard.string(forKey: "conversation.language") ?? "ja"
        let totalStart = ProcessInfo.processInfo.systemUptime
        let targetKind = IrodoriV5ModelKind(rawValue: preset.modelKind) ?? .pdd2

        UserDefaults.standard.set(preset.useReferenceVoice, forKey: IrodoriSynthesisConfig.useReferenceVoiceKey)
        speechModels.refreshInstalled()

        let stageText: (IrodoriV5PreloadStage) -> String = { stage in
            switch stage {
            case .preparing: return "モデルロード中…（セッション初期化）"
            case .reference: return "モデルロード中…（参照音声エンコード）"
            case .style: return "モデルロード中…（スタイル準備）"
            case .text: return "モデルロード中…（テキスト ANE 準備）"
            case .generation: return "モデルロード中…（DiT 拡散モデル準備）"
            case .decoder: return "モデルロード中…（デコーダ準備）"
            }
        }

        var loadMs = 0.0
        var refMs = 0.0
        var ditMs = 0.0
        var decMs = 0.0
        var synthMs = 0.0
        var audioSeconds = 0.0
        var waves: [Data] = []
        let spokenSummary: String

        if preset.mode == .single {
            let trimmed = preset.singleText.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else {
                throw ConversationError.message("プリセットのテキストが空です")
            }
            let prepared = SpeechTextPreprocessor.prepareWithEmotion(trimmed, language: language, preserveIrodoriMarkup: true)
            let target = prepared.spokenText.isEmpty ? trimmed : prepared.spokenText
            let refURL = preset.useReferenceVoice ? speechModels.referenceURL(named: preset.singleSpeakerName) : nil

            // Phase 1: Actual model / decoder load & ANE warmup
            onPhase?("モデルロード中…")
            let loadStart = ProcessInfo.processInfo.systemUptime
            try await speechModels.ensureCoreMLLoaded(
                kind: targetKind,
                useFastDecoder: preset.useFastDecoder,
                referenceURLOverride: refURL
            ) { stage in
                let label = stageText(stage)
                Task { @MainActor in onPhase?(label) }
            }
            loadMs += (ProcessInfo.processInfo.systemUptime - loadStart) * 1000.0

            // Phase 2: Pure speech synthesis only
            onPhase?("音声合成中…")
            let callStart = ProcessInfo.processInfo.systemUptime
            guard let wave = try await speechModels.synthesize(target, emotion: prepared.emotion, referenceURLOverride: refURL) else {
                throw ConversationError.message("Core ML 音声の合成に失敗しました")
            }
            let callMs = (ProcessInfo.processInfo.systemUptime - callStart) * 1000.0
            waves.append(wave)
            if let detail = speechModels.lastCoreMLMetricsDetail {
                loadMs += detail.loadMS
                refMs += detail.referenceMS
                ditMs += detail.ditMS
                decMs += detail.decoderMS
                synthMs += detail.synthesisMS
                audioSeconds += detail.audioSeconds
            } else {
                synthMs += callMs
            }
            spokenSummary = target
        } else {
            let validLines = preset.dialogueLines.filter { !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
            guard !validLines.isEmpty else {
                throw ConversationError.message("掛け合い台本にセリフを追加してください")
            }

            // Batch synthesis by speaker so each speaker's reference/style cache stays hot without thrashing,
            // then reassemble clips in original dialogue order.
            var speakerOrder: [String] = []
            var indicesBySpeaker: [String: [Int]] = [:]
            for (idx, line) in validLines.enumerated() {
                let key = line.speakerName
                if indicesBySpeaker[key] == nil {
                    speakerOrder.append(key)
                    indicesBySpeaker[key] = []
                }
                indicesBySpeaker[key]?.append(idx)
            }

            var wavesByIndex = [Data?](repeating: nil, count: validLines.count)
            var partsByIndex = [String](repeating: "", count: validLines.count)
            var completedCount = 0

            for speakerKey in speakerOrder {
                guard let indices = indicesBySpeaker[speakerKey], !indices.isEmpty else { continue }
                let spLabel = speakerKey.isEmpty ? "話者" : speakerKey
                let refURL = preset.useReferenceVoice ? speechModels.referenceURL(named: speakerKey) : nil

                onPhase?("モデルロード中… (\(spLabel))")
                let loadStart = ProcessInfo.processInfo.systemUptime
                try await speechModels.ensureCoreMLLoaded(
                    kind: targetKind,
                    useFastDecoder: preset.useFastDecoder,
                    referenceURLOverride: refURL
                ) { stage in
                    let label = "\(stageText(stage)) (\(spLabel))"
                    Task { @MainActor in onPhase?(label) }
                }
                loadMs += (ProcessInfo.processInfo.systemUptime - loadStart) * 1000.0

                for (localPos, origIdx) in indices.enumerated() {
                    let line = validLines[origIdx]
                    let prepared = SpeechTextPreprocessor.prepareWithEmotion(line.text, language: language, preserveIrodoriMarkup: true)
                    let target = prepared.spokenText.isEmpty ? line.text : prepared.spokenText
                    completedCount += 1
                    onPhase?("話者バッチ合成中… (\(spLabel) \(localPos + 1)/\(indices.count) · 全体 \(completedCount)/\(validLines.count))")
                    let callStart = ProcessInfo.processInfo.systemUptime
                    guard let wave = try await speechModels.synthesize(target, emotion: prepared.emotion, referenceURLOverride: refURL) else {
                        throw ConversationError.message("掛け合い音声の合成に失敗しました")
                    }
                    let callMs = (ProcessInfo.processInfo.systemUptime - callStart) * 1000.0
                    wavesByIndex[origIdx] = wave
                    partsByIndex[origIdx] = "\(spLabel): \(target)"
                    if let detail = speechModels.lastCoreMLMetricsDetail {
                        loadMs += detail.loadMS
                        refMs += detail.referenceMS
                        ditMs += detail.ditMS
                        decMs += detail.decoderMS
                        synthMs += detail.synthesisMS
                        audioSeconds += detail.audioSeconds
                    } else {
                        synthMs += callMs
                    }
                }
            }
            waves = wavesByIndex.compactMap { $0 }
            spokenSummary = partsByIndex.joined(separator: "\n")
        }

        let totalMs = max(loadMs + synthMs, (ProcessInfo.processInfo.systemUptime - totalStart) * 1000.0)
        let waveform = TTSWaveformExtractor.extractBars(from: waves)
        let mergedWAV = AudioExportHelper.concatenateWAVs(waves, gapSeconds: 0.25)
        onPhase?("再生中…")
        for wave in waves {
            try await standaloneAudio.play(wave, emotion: .neutral)
        }
        return TTSPresetRunResult(
            modelSummary: preset.summaryBadge,
            spokenText: spokenSummary,
            loadMs: loadMs,
            refMs: refMs,
            ditMs: ditMs,
            decMs: decMs,
            synthMs: synthMs,
            totalMs: totalMs,
            audioSeconds: audioSeconds,
            waveform: waveform,
            wavData: mergedWAV
        )
    }

    func runTTSDialogueBenchmark(
        lines: [TTSBenchmarkPreset.DialogueLine],
        playAudio: Bool = true
    ) async throws -> (summaryText: String, wavBytes: Int, elapsedMs: Double, waveform: [Float], wavData: Data) {
        let validLines = lines.filter { !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
        guard !validLines.isEmpty else {
            throw ConversationError.message("掛け合い台本にセリフを入力してください")
        }
        let language = UserDefaults.standard.string(forKey: "conversation.language") ?? "ja"
        let isIrodori = (speechModels.synthesisEngine == .irodoriV5 || speechModels.synthesisEngine == .irodoriCoreML)
        let started = ProcessInfo.processInfo.systemUptime

        // Group lines by speaker so reference/style cache stays hot, then restore original dialogue order.
        var speakerOrder: [String] = []
        var indicesBySpeaker: [String: [Int]] = [:]
        for (idx, line) in validLines.enumerated() {
            let key = line.speakerName
            if indicesBySpeaker[key] == nil {
                speakerOrder.append(key)
                indicesBySpeaker[key] = []
            }
            indicesBySpeaker[key]?.append(idx)
        }

        var wavesByIndex = [Data?](repeating: nil, count: validLines.count)
        var summaryByIndex = [String](repeating: "", count: validLines.count)
        var totalBytes = 0

        for speakerKey in speakerOrder {
            guard let indices = indicesBySpeaker[speakerKey] else { continue }
            let refURL = speechModels.referenceURL(named: speakerKey)
            let speakerLabel = speakerKey.isEmpty ? "現在話者" : speakerKey
            for origIdx in indices {
                let line = validLines[origIdx]
                let prepared = SpeechTextPreprocessor.prepareWithEmotion(line.text, language: language, preserveIrodoriMarkup: isIrodori)
                let target = prepared.spokenText.isEmpty ? line.text : prepared.spokenText
                let wave: Data
                if let generated = try await speechModels.synthesize(target, emotion: prepared.emotion, referenceURLOverride: refURL) {
                    wave = generated
                } else {
                    wave = try await speech.synthesize(target, emotion: prepared.emotion)
                }
                wavesByIndex[origIdx] = wave
                totalBytes += wave.count
                summaryByIndex[origIdx] = "\(speakerLabel): \(target)"
            }
        }
        let waves = wavesByIndex.compactMap { $0 }
        let elapsedMs = (ProcessInfo.processInfo.systemUptime - started) * 1000.0
        let waveform = TTSWaveformExtractor.extractBars(from: waves)
        let mergedWAV = AudioExportHelper.concatenateWAVs(waves, gapSeconds: 0.25) ?? Data()
        if playAudio {
            for wave in waves {
                try await standaloneAudio.play(wave, emotion: .neutral)
            }
        }
        return (summaryByIndex.joined(separator: "\n"), totalBytes, elapsedMs, waveform, mergedWAV)
    }

    func runTTSBenchmark(text: String, playAudio: Bool = true) async throws -> (spokenText: String, wavBytes: Int, elapsedMs: Double, waveform: [Float], wavData: Data) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw ConversationError.message("読み上げるテキストを入力してください")
        }
        let language = UserDefaults.standard.string(forKey: "conversation.language") ?? "ja"
        let isIrodori = (speechModels.synthesisEngine == .irodoriV5 || speechModels.synthesisEngine == .irodoriCoreML)
        let prepared = SpeechTextPreprocessor.prepareWithEmotion(trimmed, language: language, preserveIrodoriMarkup: isIrodori)
        let target = prepared.spokenText.isEmpty ? trimmed : prepared.spokenText
        let started = ProcessInfo.processInfo.systemUptime
        let wave: Data
        if let generated = try await speechModels.synthesize(target, emotion: prepared.emotion) {
            wave = generated
        } else {
            wave = try await speech.synthesize(target, emotion: prepared.emotion)
        }
        let elapsedMs = (ProcessInfo.processInfo.systemUptime - started) * 1000.0
        let waveform = TTSWaveformExtractor.extractBars(from: [wave])
        if playAudio {
            let isIrodoriNativeEmotion = (speechModels.synthesisEngine == .irodoriV5 || speechModels.synthesisEngine == .irodoriCoreML)
            let playEmotion: SpeechEmotion = isIrodoriNativeEmotion ? .neutral : prepared.emotion
            try await standaloneAudio.play(wave, emotion: playEmotion)
        }
        return (target, wave.count, elapsedMs, waveform, wave)
    }

    private func startStreaming(_ connection: NWConnection) {
        conversation = Task {
            do {
                status = "音声を受信中"
                let stream = StreamingConnection(connection)
                let pcm = try await stream.readUtterance(maximumBytes: maximumBytes)
                monitorStreamingDisconnect(connection)
                try await streamReply(pcm, stream: stream)
                finish(connection, status: "応答音声を返送しました")
            } catch {
                guard !Task.isCancelled else { return }
                try? await StreamingConnection(connection).send(kind: 2, data: Data(error.localizedDescription.utf8))
                finish(connection, status: error.localizedDescription)
            }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 65) { [weak self, weak connection] in
            guard let connection else { return }
            self?.finish(connection, status: "ストリーミングがタイムアウトしました")
        }
    }

    private func monitorStreamingDisconnect(_ connection: NWConnection) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 1) { [weak self, weak connection] _, _, _, _ in
            MainActor.assumeIsolated {
                guard let connection else { return }
                self?.finish(connection, status: "PCとの音声接続を終了しました")
            }
        }
    }

    private enum ReplyPart: Sendable {
        case phrase(String)
        case finished(String, WebSearchOutcome?)
    }

    private func streamReply(_ pcm: Data, stream: StreamingConnection) async throws {
        transcript = ""
        reply = ""
        lastWebSearchOutcome = nil
        status = "音声を認識中"
        let text = try await recognizeTurn(pcm)
        try Task.checkCancellation()
        transcript = text
        let skipTTS = skipDeviceTTSForUSB
        status = skipTTS ? "応答テキストを生成中（PC側TTS）" : "応答音声を配信中"
        let system = systemPrompt()
        let context = history
        let (segments, output) = AsyncThrowingStream<ReplyPart, Error>.makeStream()
        let generation = Task {
            do {
                let result = try await languageModel.replyWithWebSearch(
                    to: text,
                    system: system,
                    history: context,
                    onStatus: { [weak self] message in
                        Task { @MainActor in self?.status = message }
                    },
                    onPhrase: {
                        if !skipTTS {
                            output.yield(.phrase($0))
                        }
                    }
                )
                output.yield(.finished(result.reply, result.outcome))
                output.finish()
            } catch {
                output.finish(throwing: error)
            }
        }
        defer { generation.cancel() }
        for try await segment in segments {
            try Task.checkCancellation()
            switch segment {
            case let .phrase(phrase):
                guard !skipTTS else { continue }
                let trimmed = phrase.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !trimmed.isEmpty else { continue }
                let audio = try await synthesizeTurn(trimmed)
                try Task.checkCancellation()
                try await stream.send(kind: 0, data: audio)
            case let .finished(final, outcome):
                await syncLoadedLLMState()
                lastWebSearchOutcome = outcome
                reply = final
                let event = try JSONEncoder().encode(["transcript": text, "reply": final])
                try await stream.send(kind: 1, data: event)
                history = Array((history + [ConversationTurn(user: text, assistant: final)]).suffix(100))
                broadcastDialogueEvent(transcript: text, reply: final, outcome: outcome)
            }
        }
        try Task.checkCancellation()
    }

    private func sendTurn(_ data: Data, failed: Bool, connection: NWConnection) {
        guard activeConnection === connection else { return }
        var length = UInt32(data.count + 1).bigEndian
        var frame = Data(bytes: &length, count: 4)
        frame.append(failed ? 1 : 0)
        frame.append(data)
        connection.send(content: frame, completion: .contentProcessed { [weak self] error in
            MainActor.assumeIsolated {
                let status = failed ? String(decoding: data, as: UTF8.self) : "応答音声を返送しました"
                self?.finish(connection, status: error == nil ? status : "返送に失敗しました")
            }
        })
    }

    private func finish(_ connection: NWConnection, status: String) {
        guard activeConnection === connection else { return }
        conversation?.cancel()
        conversation = nil
        connection.cancel()
        activeConnection = nil
        self.status = status
    }
}
