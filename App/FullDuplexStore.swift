import Combine
import Foundation
import HaruKit
import SwiftUI

enum HaruVoicePreset: String, CaseIterable, Identifiable {
    case female
    case male
    case custom

    var id: String { rawValue }

    var label: String {
        switch self {
        case .female: return "女性（プリセット）"
        case .male: return "男性（プリセット）"
        case .custom: return "登録した参照音声"
        }
    }

    static let customReferenceURL = URL.applicationSupportDirectory.appending(path: "haru-reference.wav")

    var url: URL? {
        switch self {
        case .female: return HaruReferenceVoice.female.url
        case .male: return HaruReferenceVoice.male.url
        case .custom:
            return FileManager.default.fileExists(atPath: Self.customReferenceURL.path) ? Self.customReferenceURL : nil
        }
    }
}

@MainActor
final class FullDuplexStore: ObservableObject {
    let conversation = HaruConversation()

    @Published var selectedEngine: HaruEngine = HaruEngine(
        rawValue: UserDefaults.standard.string(forKey: "haru.engine") ?? ""
    ) ?? .mlx {
        didSet {
            UserDefaults.standard.set(selectedEngine.rawValue, forKey: "haru.engine")
            refreshModelState()
        }
    }

    @Published var selectedVoice: HaruVoicePreset = HaruVoicePreset(
        rawValue: UserDefaults.standard.string(forKey: "haru.voice") ?? ""
    ) ?? .female {
        didSet {
            UserDefaults.standard.set(selectedVoice.rawValue, forKey: "haru.voice")
        }
    }

    @Published private(set) var isModelInstalled = false
    @Published private(set) var installedBytes: Int64?
    @Published private(set) var canResumeDownload = false
    @Published private(set) var hasCustomVoice = false
    @Published private(set) var isDownloading = false
    @Published private(set) var downloadProgress: ModelDownloadProgress?
    @Published private(set) var message: String?

    private var downloadTask: Task<Void, Never>?
    private var cancellables: Set<AnyCancellable> = []

    init() {
        conversation.objectWillChange
            .sink { [weak self] _ in self?.objectWillChange.send() }
            .store(in: &cancellables)
        refreshModelState()
    }

    var statusLabel: String {
        switch conversation.status {
        case .idle: return "待機中"
        case .loading: return "Haru-4Bをロード中..."
        case .connecting: return "マイク・音声を接続中..."
        case .running: return "全二重会話中"
        case .paused: return "ミュート中"
        case .closing: return "終了処理中..."
        }
    }

    var isLive: Bool {
        conversation.status == .running
    }

    var isActiveSession: Bool {
        conversation.status != .idle
    }

    func refreshModelState() {
        let installedURL = selectedEngine.downloadedModelURL
        let sharedURL = selectedEngine.sharedModelURL
        if let bytes = try? selectedEngine.modelBytes(at: installedURL), bytes > 0 {
            isModelInstalled = true
            installedBytes = Int64(bytes)
        } else if let bytes = try? selectedEngine.modelBytes(at: sharedURL), bytes > 0 {
            isModelInstalled = true
            installedBytes = Int64(bytes)
        } else {
            isModelInstalled = false
            installedBytes = nil
        }
        canResumeDownload = selectedEngine.canResumeDownload
        hasCustomVoice = FileManager.default.fileExists(atPath: HaruVoicePreset.customReferenceURL.path)
    }

    private func resolvedModelURL() -> URL? {
        let installedURL = selectedEngine.downloadedModelURL
        if (try? selectedEngine.modelBytes(at: installedURL)) != nil {
            return installedURL
        }
        let sharedURL = selectedEngine.sharedModelURL
        if (try? selectedEngine.modelBytes(at: sharedURL)) != nil {
            return sharedURL
        }
        return nil
    }

    func startDownload() {
        guard !isDownloading, conversation.status == .idle else { return }
        let engine = selectedEngine
        let totalExpected = Int64(engine.downloadBytes)
        isDownloading = true
        message = nil
        downloadProgress = ModelDownloadProgress(
            title: "Haru-4B (\(engine.label))",
            phase: "ダウンロードを準備中",
            received: 0,
            total: totalExpected,
            fractionOverride: 0,
            bytesPerSecond: nil
        )

        var lastTime = ProcessInfo.processInfo.systemUptime
        var lastBytes: Int64 = 0
        var rate: Double?

        downloadTask = Task { [weak self] in
            defer {
                Task { @MainActor in
                    self?.isDownloading = false
                    self?.downloadProgress = nil
                    self?.downloadTask = nil
                    self?.refreshModelState()
                }
            }
            do {
                _ = try await engine.prepareModel { progress in
                    let received = Int64(progress.sourceBytesRead)
                    let phaseText: String
                    switch progress.phase {
                    case .downloading: phaseText = "Hugging Faceからダウンロード中"
                    case .converting: phaseText = "MLX形式へ変換・量子化中"
                    case .checking: phaseText = "モデルを検証中"
                    }
                    let now = ProcessInfo.processInfo.systemUptime
                    let elapsed = now - lastTime
                    if elapsed >= 0.5 {
                        let delta = max(0, received - lastBytes)
                        if delta > 0 {
                            let current = Double(delta) / elapsed
                            rate = rate.map { $0 * 0.7 + current * 0.3 } ?? current
                        }
                        lastTime = now
                        lastBytes = received
                    }
                    let snapshot = ModelDownloadProgress(
                        title: "Haru-4B (\(engine.label))",
                        phase: phaseText,
                        received: received,
                        total: totalExpected,
                        bytesPerSecond: rate
                    )
                    await MainActor.run {
                        self?.downloadProgress = snapshot
                    }
                }
                await MainActor.run {
                    self?.message = "Haru-4B (\(engine.label)) の準備が完了しました"
                }
            } catch {
                await MainActor.run {
                    if !Task.isCancelled {
                        self?.message = error.localizedDescription
                    } else {
                        self?.message = "ダウンロードを一時停止しました（続きから再開できます）"
                    }
                }
            }
        }
    }

    func cancelDownload() {
        downloadTask?.cancel()
    }

    func deleteDownloadedModel() {
        guard conversation.status == .idle, !isDownloading else { return }
        let url = selectedEngine.downloadedModelURL
        do {
            if FileManager.default.fileExists(atPath: url.path) {
                try FileManager.default.removeItem(at: url)
            }
            try? selectedEngine.discardPartialDownload()
            message = "Haru-4B (\(selectedEngine.label)) を削除しました"
        } catch {
            message = error.localizedDescription
        }
        refreshModelState()
    }

    func importReferenceVoice(_ result: Result<URL, Error>) {
        do {
            let source = try result.get()
            let scoped = source.startAccessingSecurityScopedResource()
            defer { if scoped { source.stopAccessingSecurityScopedResource() } }
            try FileManager.default.createDirectory(
                at: HaruVoicePreset.customReferenceURL.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            try HaruReferenceVoice.importFile(from: source, to: HaruVoicePreset.customReferenceURL)
            selectedVoice = .custom
            message = "参照音声を登録しました"
            refreshModelState()
        } catch {
            message = error.localizedDescription
        }
    }

    func startConversation(unloadPipelineModels: () async -> Void) async {
        guard conversation.status == .idle, !isDownloading else { return }
        guard let modelURL = resolvedModelURL() else {
            message = "先に Haru-4B モデルをダウンロードしてください"
            return
        }
        guard let voiceURL = selectedVoice.url ?? HaruReferenceVoice.female.url else {
            message = "参照音声が見つかりません"
            return
        }
        message = nil
        // Free ASR/LLM/TTS memory before loading Haru-4B (~6 GB).
        await unloadPipelineModels()

        let defaults = UserDefaults.standard
        let name = defaults.string(forKey: "character.name") ?? ""
        let prompt = defaults.string(forKey: "character.systemPrompt") ?? ""
        let memory = defaults.string(forKey: "character.longTermMemory") ?? ""
        var parts: [String] = []
        if !name.isEmpty { parts.append("名前: \(name)") }
        if !prompt.isEmpty { parts.append(prompt) }
        if !memory.isEmpty { parts.append("長期メモリ: \(memory)") }
        let instructions = parts.isEmpty ? nil : parts.joined(separator: "\n")

        do {
            try conversation.start(
                engine: selectedEngine,
                model: modelURL,
                reference: voiceURL,
                instructions: instructions
            )
        } catch {
            message = error.localizedDescription
        }
    }

    func toggleMute() {
        switch conversation.status {
        case .running, .connecting:
            conversation.mute()
        case .paused:
            conversation.resume()
        default:
            break
        }
    }

    func stopConversation() {
        conversation.stop()
    }
}
