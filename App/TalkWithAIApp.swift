import Combine
import Foundation
import Network
import SwiftUI

@main
struct TalkWithAIApp: App {
    @StateObject private var probe = AudioProbe()

    var body: some Scene {
        WindowGroup {
            NavigationStack {
                probeForm
                    .navigationTitle("Talk with AI")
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
            NavigationLink("キャラクター設定") {
                CharacterSettingsView()
            }
        }
    }
}

final class AudioProbe: ObservableObject {
    @Published private(set) var status = "停止中"
    @Published private(set) var isRunning = false

    private var listener: NWListener?
    private var activeConnection: NWConnection?
    private let maximumBytes = 160_000

    func start() {
        do {
            let parameters = NWParameters.tcp
            parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: 8765)
            let listener = try NWListener(using: parameters)
            self.listener = listener
            isRunning = true
            status = "起動中"
            listener.stateUpdateHandler = { [weak self, weak listener] state in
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
            listener.newConnectionHandler = { [weak self, weak listener] connection in
                guard let self, let listener, self.listener === listener,
                      self.activeConnection == nil else {
                    connection.cancel()
                    return
                }
                self.handle(connection)
            }
            listener.start(queue: .main)
        } catch {
            status = "起動エラー: \(error)"
        }
    }

    func stop() {
        listener?.cancel()
        listener = nil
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
            self?.finish(connection, status: "通信がタイムアウトしました")
        }
        connection.receive(minimumIncompleteLength: 4, maximumLength: 4) { [weak self] data, _, _, error in
            guard let self, self.activeConnection === connection else { return }
            guard error == nil, let data, data.count == 4 else {
                self.finish(connection, status: "ヘッダーの受信に失敗しました")
                return
            }
            let byteCount = data.reduce(0) { ($0 << 8) | Int($1) }
            guard byteCount > 0, byteCount <= self.maximumBytes, byteCount.isMultiple(of: 2) else {
                self.finish(connection, status: "音声データの長さが範囲外です")
                return
            }
            connection.receive(minimumIncompleteLength: byteCount, maximumLength: byteCount) {
                [weak self] audio, _, _, error in
                guard let self, self.activeConnection === connection else { return }
                guard error == nil, let audio, audio.count == byteCount else {
                    self.finish(connection, status: "音声データの受信に失敗しました")
                    return
                }
                var response = data
                response.append(audio)
                connection.send(content: response, completion: .contentProcessed { [weak self] error in
                    self?.finish(connection, status: error == nil ? "\(byteCount) バイトを返送しました" : "返送に失敗しました")
                })
            }
        }
    }

    private func finish(_ connection: NWConnection, status: String) {
        guard activeConnection === connection else { return }
        connection.cancel()
        activeConnection = nil
        self.status = status
    }
}
