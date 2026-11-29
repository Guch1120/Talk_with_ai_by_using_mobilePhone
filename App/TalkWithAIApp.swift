import Combine
import Foundation
import Network
import Speech
import SwiftUI

@main
struct TalkWithAIApp: App {
    @StateObject private var probe = AudioProbe()

    var body: some Scene {
        WindowGroup {
            MainTabs(probe: probe)
        }
    }
}

@MainActor
final class AudioProbe: ObservableObject {
    @Published private(set) var status = "停止中"
    @Published private(set) var isRunning = false

    @Published private(set) var modelStatus = FileManager.default.fileExists(
        atPath: LocalLanguageModel.modelURL.path
    ) ? "GGUFモデルを登録済み" : "GGUFモデルが未登録"
    @Published private(set) var isPreparingModel = false
    @Published private(set) var installedModels: [InstalledLLM] = []
    @Published private(set) var activeModelID = LocalLanguageModel.modelURL.lastPathComponent
    @Published private(set) var downloadProgress: ModelDownloadProgress?
    @Published private(set) var freeStorage: Int64?
    @Published private(set) var installedModelSize: Int64?
    @Published private(set) var speechAuthorization = SFSpeechRecognizer.authorizationStatus()
    @Published private(set) var transcript = ""
    @Published private(set) var reply = ""

    private let languageModel = LocalLanguageModel()
    private let speech = ConversationSpeech()
    let speechModels = SpeechModelStore()
    private var conversation: Task<Void, Never>?
    private var history: [ConversationTurn] = []
    private var listener: NWListener?
    private var activeConnection: NWConnection?
    private let maximumBytes = 160_000

    func downloadModel(_ model: HubModelFile) async {
        guard !isPreparingModel else { return }
        isPreparingModel = true
        defer { isPreparingModel = false }
        defer {
            downloadProgress = nil
            refreshStorage()
        }
        refreshStorage()
        if let freeStorage, freeStorage < model.size {
            modelStatus = "モデルの保存に必要な空き容量が不足しています"
            return
        }
        modelStatus = "Hugging Faceからダウンロード中"
        downloadProgress = ModelDownloadProgress(received: 0, total: model.size, bytesPerSecond: nil)
        do {
            let file = try await model.download { [weak self] progress in
                Task { @MainActor in
                    guard let self, self.downloadProgress != nil else { return }
                    self.downloadProgress = progress
                    self.refreshStorage()
                }
            }
            defer { try? FileManager.default.removeItem(at: file) }
            downloadProgress = nil
            modelStatus = "モデルを登録中"
            try await languageModel.install(file, name: model.name, move: true)
            modelStatus = model.name + "を保存しました"
        } catch {
            modelStatus = error.localizedDescription
        }
    }

    func refreshStorage() {
        let root = URL(fileURLWithPath: NSHomeDirectory(), isDirectory: true)
        freeStorage = (try? root.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]))?
            .volumeAvailableCapacityForImportantUsage
        let size = (try? LocalLanguageModel.modelURL.resourceValues(forKeys: [.fileSizeKey]))?.fileSize
        installedModelSize = size.map(Int64.init)
        installedModels = LocalLanguageModel.registeredModels()
        activeModelID = LocalLanguageModel.modelURL.lastPathComponent
    }

    func importModel(_ result: Result<URL, Error>) async {
        guard !isPreparingModel else { return }
        isPreparingModel = true
        defer {
            isPreparingModel = false
            refreshStorage()
        }
        modelStatus = "モデルをコピー中"
        do {
            try await languageModel.install(result.get())
            modelStatus = "GGUFモデルを登録済み"
        } catch {
            modelStatus = error.localizedDescription
        }
    }

    func selectModel(_ model: InstalledLLM) async {
        guard !isPreparingModel else { return }
        isPreparingModel = true
        defer {
            isPreparingModel = false
            refreshStorage()
        }
        modelStatus = "モデルをロード中"
        do {
            try await languageModel.select(model)
            resetConversation()
            modelStatus = model.name + "を使用中"
        } catch {
            modelStatus = error.localizedDescription
        }
    }

    func resetConversation() {
        guard conversation == nil else { return }
        history.removeAll()
        transcript = ""
        reply = ""
    }

    func authorizeSpeech() async {
        _ = await ConversationSpeech.authorize()
        refreshSpeechAuthorization()
    }

    func refreshSpeechAuthorization() {
        speechAuthorization = SFSpeechRecognizer.authorizationStatus()
    }

    func start() {
        do {
            let parameters = NWParameters.tcp
            parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: 8765)
            let listener = try NWListener(using: parameters)
            self.listener = listener
            isRunning = true
            status = "起動中"
            listener.stateUpdateHandler = { [weak self, weak listener] state in
                MainActor.assumeIsolated {
                    guard let self, let listener, self.listener === listener else { return }
                    switch state {
                    case .ready:
                        self.status = "PCからの接続待ち"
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
                    guard let self, let listener, self.listener === listener,
                          self.activeConnection == nil else {
                        connection.cancel()
                        return
                    }
                    self.handle(connection)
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
        isRunning = false
        status = "停止中"
    }

    private func handle(_ connection: NWConnection) {
        activeConnection = connection
        connection.start(queue: .main)
        DispatchQueue.main.asyncAfter(deadline: .now() + 10) { [weak self, weak connection] in
            guard let connection else { return }
            guard let self, self.conversation == nil else { return }
            self.finish(connection, status: "通信がタイムアウトしました")
        }
        connection.receive(minimumIncompleteLength: 4, maximumLength: 4) { [weak self] data, _, _, error in
            MainActor.assumeIsolated {
                guard let self, self.activeConnection === connection else { return }
                guard error == nil, let data, data.count == 4 else {
                    self.finish(connection, status: "ヘッダーの受信に失敗しました")
                    return
                }
                let header = data.reduce(0) { ($0 << 8) | Int($1) }
                let isConversation = (header & 0x8000_0000) != 0
                let includeText = isConversation && (header & 0x4000_0000) != 0
                let byteCount = header & 0x3fff_ffff
                guard byteCount > 0, byteCount <= self.maximumBytes, byteCount.isMultiple(of: 2) else {
                    self.finish(connection, status: "音声データの長さが範囲外です")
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
        }
    }

    private func startConversation(_ audio: Data, includeText: Bool, connection: NWConnection) {
        transcript = ""
        reply = ""
        status = "音声を認識中"
        let defaults = UserDefaults.standard
        let name = defaults.string(forKey: "character.name") ?? ""
        let instruction = defaults.string(forKey: "character.systemPrompt") ?? ""
        let memory = defaults.string(forKey: "character.longTermMemory") ?? ""
        let language = defaults.string(forKey: "conversation.language") ?? "ja"
        let instructionLanguage = language == "en" ? "Answer naturally and briefly in English."
            : "日本語で短く自然に答えてください。"
        let system = instructionLanguage
            + (name.isEmpty ? "" : "\n名前: " + name)
            + (instruction.isEmpty ? "" : "\n" + instruction)
            + (memory.isEmpty ? "" : "\n長期メモリ:\n" + memory)

        conversation = Task {
            do {
                let text: String
                if let recognized = try await speechModels.recognize(audio) {
                    text = recognized
                } else {
                    guard SFSpeechRecognizer.authorizationStatus() == .authorized else {
                        throw ConversationError.message("iPhoneで音声認識を許可してください")
                    }
                    text = try await speech.recognize(audio)
                }
                try Task.checkCancellation()
                transcript = text
                status = "応答を生成中"
                let response = try await languageModel.reply(to: text, system: system, history: history)
                try Task.checkCancellation()
                reply = response
                status = "応答音声を合成中"
                let wave: Data
                if let generated = try await speechModels.synthesize(response) {
                    wave = generated
                } else {
                    wave = try await speech.synthesize(response)
                }
                try Task.checkCancellation()
                guard wave.count <= 4_000_000 else {
                    throw ConversationError.message("合成音声が長すぎます")
                }
                history = Array((history + [ConversationTurn(user: text, assistant: response)]).suffix(4))
                if includeText {
                    let event = try JSONEncoder().encode(["transcript": text, "reply": response])
                    var count = UInt32(event.count).bigEndian
                    var payload = Data(bytes: &count, count: 4)
                    payload.append(event)
                    payload.append(wave)
                    sendTurn(payload, failed: false, connection: connection)
                } else {
                    sendTurn(wave, failed: false, connection: connection)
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
