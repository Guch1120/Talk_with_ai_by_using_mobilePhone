import Combine
import Foundation
import Network
import Speech
import SwiftUI
import UniformTypeIdentifiers

@main
struct TalkWithAIApp: App {
    @StateObject private var probe = AudioProbe()

    @State private var importingModel = false

    var body: some Scene {
        WindowGroup {
            NavigationStack {
                probeForm
                    .navigationTitle("Talk with AI")
                    .fileImporter(isPresented: $importingModel, allowedContentTypes: [.data]) { result in
                        Task { await probe.importModel(result) }
                    }
            }
        }
    }

    private var probeForm: some View {
        Form {
            Section("USB音声テスト") {
                Text(probe.status)
                Button(probe.isRunning ? "停止" : "開始") {
                    if probe.isRunning {
                        probe.stop()
                    } else {
                        probe.start()
                    }
                }
                Text("PCで録音した音声をそのままPCへ返します。テスト中はこの画面を開いてください。")
            }
            Section("端末内の会話") {
                Button("Qwen2.5 0.5Bをダウンロード") {
                    Task { await probe.downloadStarterModel() }
                }
                .disabled(probe.isPreparingModel)
                Button("GGUFモデルを読み込む") { importingModel = true }
                    .disabled(probe.isPreparingModel)
                Text(probe.modelStatus)
                Button("日本語の音声認識を許可") {
                    Task { await probe.authorizeSpeech() }
                }
                if !probe.transcript.isEmpty { Text(probe.transcript) }
                if !probe.reply.isEmpty { Text(probe.reply) }
            }
            NavigationLink("キャラクター設定") {
                CharacterSettingsView()
            }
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
    @Published private(set) var transcript = ""
    @Published private(set) var reply = ""

    private let languageModel = LocalLanguageModel()
    private let speech = ConversationSpeech()
    private var conversation: Task<Void, Never>?
    private var listener: NWListener?
    private var activeConnection: NWConnection?
    private let maximumBytes = 160_000

    func downloadStarterModel() async {
        guard !isPreparingModel else { return }
        isPreparingModel = true
        defer { isPreparingModel = false }
        modelStatus = "Hugging Faceからダウンロード中"
        let address = "https://huggingface.co/Qwen/Qwen2.5-0.5B-Instruct-GGUF/resolve/"
            + "9217f5db79a29953eb74d5343926648285ec7e67/qwen2.5-0.5b-instruct-q4_k_m.gguf"
        do {
            guard let url = URL(string: address) else { throw URLError(.badURL) }
            let (file, response) = try await URLSession.shared.download(from: url)
            defer { try? FileManager.default.removeItem(at: file) }
            guard (response as? HTTPURLResponse)?.statusCode == 200 else {
                throw ConversationError.message("Hugging Faceからモデルを取得できません")
            }
            try await languageModel.install(file)
            modelStatus = "Qwen2.5 0.5B Q4_K_Mを登録済み"
        } catch {
            modelStatus = error.localizedDescription
        }
    }

    func importModel(_ result: Result<URL, Error>) async {
        guard !isPreparingModel else { return }
        isPreparingModel = true
        defer { isPreparingModel = false }
        modelStatus = "モデルをコピー中"
        do {
            try await languageModel.install(result.get())
            modelStatus = "GGUFモデルを登録済み"
        } catch {
            modelStatus = error.localizedDescription
        }
    }

    func authorizeSpeech() async {
        let authorized = await ConversationSpeech.authorize()
        status = authorized ? "オンデバイス音声認識を許可しました" : "音声認識が許可されていません"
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
                let byteCount = header & 0x7fff_ffff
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
                            self.startConversation(audio, connection: connection)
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

    private func startConversation(_ audio: Data, connection: NWConnection) {
        transcript = ""
        reply = ""
        status = "音声を認識中"
        let defaults = UserDefaults.standard
        let name = defaults.string(forKey: "character.name") ?? ""
        let instruction = defaults.string(forKey: "character.systemPrompt") ?? ""
        let memory = defaults.string(forKey: "character.longTermMemory") ?? ""
        let system = "日本語の会話アシスタントです。短く自然に答えてください。"
            + (name.isEmpty ? "" : "\n名前: " + name)
            + (instruction.isEmpty ? "" : "\n" + instruction)
            + (memory.isEmpty ? "" : "\n長期メモリ:\n" + memory)

        conversation = Task {
            do {
                guard SFSpeechRecognizer.authorizationStatus() == .authorized else {
                    throw ConversationError.message("iPhoneで音声認識を許可してください")
                }
                let text = try await speech.recognize(audio)
                try Task.checkCancellation()
                transcript = text
                status = "応答を生成中"
                let response = try await languageModel.reply(to: text, system: system)
                try Task.checkCancellation()
                reply = response
                status = "応答音声を合成中"
                let wave = try await speech.synthesize(response)
                try Task.checkCancellation()
                sendTurn(wave, failed: false, connection: connection)
            } catch {
                guard !Task.isCancelled else { return }
                sendTurn(Data(error.localizedDescription.utf8), failed: true, connection: connection)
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
