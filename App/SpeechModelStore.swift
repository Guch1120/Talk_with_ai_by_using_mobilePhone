import Combine
import FluidAudio
import Foundation
import WhisperKit

struct WhisperVariant: Identifiable, Sendable, Equatable {
    let repository: String
    let folder: String
    var id: String { repository + "/" + folder }
}

struct InstalledWhisperModel: Identifiable, Sendable, Equatable {
    let id: String
    let path: String
    let size: Int64

    var displayName: String {
        id.split(separator: "/").last.map(String.init) ?? id
    }

    var repository: String {
        let parts = id.split(separator: "/")
        guard parts.count >= 2 else { return id }
        return parts.prefix(2).joined(separator: "/")
    }
}

enum SynthesisEngine: String, CaseIterable, Identifiable {
    case apple = "iPhone標準"
    case kokoroJapanese = "Kokoro 日本語"
    case kokoroEnglish = "Kokoro 英語"
    case pocketClone = "PocketTTS 複製音声（英語）"

    var id: String { rawValue }

    var subtitle: String {
        switch self {
        case .apple: return "オフライン・軽量・追加ダウンロード不要"
        case .kokoroJapanese: return "高品質な日本語ニューラル音声（Core ML）"
        case .kokoroEnglish: return "高品質な英語ニューラル音声（Core ML）"
        case .pocketClone: return "参照音声から複製した声で英語合成"
        }
    }

    var isBuiltIn: Bool { self == .apple }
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
    @Published private(set) var isASRLoaded = false
    @Published private(set) var isTTSLoaded = false
    @Published private(set) var installedWhisperModels: [InstalledWhisperModel] = []
    @Published private(set) var hasClonedVoice = false

    private static let root = URL.applicationSupportDirectory.appending(path: "SpeechModels")
    private static let installedWhisperKey = "asr.installedMap"
    private static let voiceFile = root.appending(path: "custom_audio_prompt.bin")

    private var whisper: WhisperKit?
    private var kokoro: KokoroAneManager?
    private var pocket: PocketTtsManager?
    private var clonedVoice: PocketTtsVoiceData?

    init() {
        refreshInstalled()
    }

    var activeASRDisplayName: String {
        guard let transcriptionModel else { return "iPhone標準（オンデバイス）" }
        return transcriptionModel.split(separator: "/").last.map(String.init) ?? transcriptionModel
    }

    var activeTTSDisplayName: String {
        synthesisEngine.rawValue
    }

    func refreshInstalled() {
        hasClonedVoice = FileManager.default.fileExists(atPath: Self.voiceFile.path)

        var map = (UserDefaults.standard.dictionary(forKey: Self.installedWhisperKey) as? [String: String]) ?? [:]
        if let activeLabel = UserDefaults.standard.string(forKey: "asr.label"),
           let activePath = UserDefaults.standard.string(forKey: "asr.path"),
           map[activeLabel] == nil {
            map[activeLabel] = activePath
        }

        var validMap: [String: String] = [:]
        var models: [InstalledWhisperModel] = []
        for (label, path) in map {
            guard FileManager.default.fileExists(atPath: path) else { continue }
            validMap[label] = path
            let size = DirectoryDownloadMonitor.directorySize(at: URL(fileURLWithPath: path))
            models.append(InstalledWhisperModel(id: label, path: path, size: size))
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
        isTTSLoaded = false
        status = "TTSモデルをメモリから解放しました"
    }

    func selectInstalledWhisper(_ model: InstalledWhisperModel) async {
        guard !isPreparing else { return }
        isPreparing = true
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
            isPreparing = false
            downloadProgress = nil
            refreshInstalled()
        }
        do {
            let folder = URL(fileURLWithPath: model.path)
            let prepared = try await loadWhisper(folder)
            whisper = prepared
            isASRLoaded = true
            transcriptionModel = model.id
            UserDefaults.standard.set(model.id, forKey: "asr.label")
            UserDefaults.standard.set(model.path, forKey: "asr.path")
            status = "\(model.displayName) をロードしました"
        } catch {
            status = error.localizedDescription
        }
    }

    func deleteInstalledWhisper(_ model: InstalledWhisperModel) {
        if transcriptionModel == model.id {
            useAppleRecognition()
        }
        try? FileManager.default.removeItem(atPath: model.path)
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
            UserDefaults.standard.set(model.id, forKey: "asr.label")
            UserDefaults.standard.set(folder.path, forKey: "asr.path")
            var map = (UserDefaults.standard.dictionary(forKey: Self.installedWhisperKey) as? [String: String]) ?? [:]
            map[model.id] = folder.path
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
            isTTSLoaded = false
            synthesisEngine = engine
            UserDefaults.standard.set(engine.rawValue, forKey: "tts.engine")
            status = "iPhone標準の音声合成に切り替えました"
            return
        }
        isPreparing = true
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
                    self.downloadProgress = progress
                }
            }
        }
        defer {
            monitor.stop()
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
                isTTSLoaded = true
                setSynthesis(engine)
                return
            }
            let manager = newKokoro(engine)
            try await manager.initialize()
            monitor.stop()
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
                    self.downloadProgress = progress
                }
            }
        }
        defer {
            monitor.stop()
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
        guard transcriptionModel != nil else { return nil }
        if whisper == nil {
            guard let path = UserDefaults.standard.string(forKey: "asr.path") else {
                throw ConversationError.message("WhisperKitモデルを再登録してください")
            }
            whisper = try await loadWhisper(URL(fileURLWithPath: path))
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
        let options = DecodingOptions(language: language, skipSpecialTokens: true, withoutTimestamps: true)
        let result: [TranscriptionResult] = try await whisper.transcribe(audioArray: input, decodeOptions: options)
        let text = result.map(\.text).joined().trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { throw ConversationError.message("音声を認識できませんでした") }
        return text
    }

    func synthesize(_ text: String) async throws -> Data? {
        guard synthesisEngine != .apple else { return nil }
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
