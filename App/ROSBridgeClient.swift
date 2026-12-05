import Foundation

struct ROSTopicInfo: Identifiable, Sendable, Equatable, Hashable {
    let name: String
    let type: String
    var id: String { name }
}

enum ROSConnectionState: Equatable, Sendable {
    case disconnected
    case connecting
    case connected
    case error(String)

    var label: String {
        switch self {
        case .disconnected: return "未接続"
        case .connecting: return "接続中..."
        case .connected: return "接続済み"
        case .error(let msg): return "エラー: \(msg)"
        }
    }

    var isConnected: Bool {
        if case .connected = self { return true }
        return false
    }
}

/// Native iOS WebSocket client for ROS 2 `rosbridge_server` (rosbridge v2 JSON protocol).
@MainActor
final class ROSBridgeClient: ObservableObject {
    static let serverURLKey = "ros2.bridgeURL"
    static let replyTopicKey = "ros2.replyTopic"
    static let transcriptTopicKey = "ros2.transcriptTopic"
    static let autoPublishKey = "ros2.autoPublish"

    @Published var serverURL: String = UserDefaults.standard.string(forKey: serverURLKey) ?? "ws://192.168.1.10:9090" {
        didSet { UserDefaults.standard.set(serverURL, forKey: Self.serverURLKey) }
    }
    @Published var replyTopic: String = UserDefaults.standard.string(forKey: replyTopicKey) ?? "/talk_with_ai/reply" {
        didSet { UserDefaults.standard.set(replyTopic, forKey: Self.replyTopicKey) }
    }
    @Published var transcriptTopic: String = UserDefaults.standard.string(forKey: transcriptTopicKey) ?? "/talk_with_ai/transcript" {
        didSet { UserDefaults.standard.set(transcriptTopic, forKey: Self.transcriptTopicKey) }
    }
    @Published var autoPublishDialogue: Bool = UserDefaults.standard.object(forKey: autoPublishKey) as? Bool ?? true {
        didSet { UserDefaults.standard.set(autoPublishDialogue, forKey: Self.autoPublishKey) }
    }

    @Published private(set) var connectionState: ROSConnectionState = .disconnected
    @Published private(set) var topics: [ROSTopicInfo] = []
    @Published private(set) var isLoadingTopics = false
    @Published private(set) var topicError: String?
    @Published private(set) var subscribedTopic: ROSTopicInfo?
    @Published private(set) var latestMessageText = ""
    @Published private(set) var messageCount = 0
    @Published private(set) var measuredHz: Double?
    @Published private(set) var lastMessageAt: Date?
    @Published private(set) var lastPublishStatus: String?

    var isConnected: Bool { connectionState.isConnected }

    private var webSocketTask: URLSessionWebSocketTask?
    private var receiveTask: Task<Void, Never>?
    private var advertisedTopics: Set<String> = []
    private var recentTimestamps: [TimeInterval] = []
    private let topicServiceCallID = "talkwithai_topics"

    func connect() {
        disconnect()
        let trimmed = serverURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = URL(string: trimmed),
              let scheme = url.scheme?.lowercased(),
              scheme == "ws" || scheme == "wss" else {
            connectionState = .error("ws:// または wss:// で始まるURLを入力してください")
            return
        }

        connectionState = .connecting
        topicError = nil
        let task = URLSession.shared.webSocketTask(with: url)
        webSocketTask = task
        task.resume()

        // Verify connectivity via WebSocket ping before marking connected.
        task.sendPing { [weak self] error in
            Task { @MainActor in
                guard let self, self.webSocketTask === task else { return }
                if let error {
                    self.connectionState = .error(error.localizedDescription)
                    self.cleanupSocket()
                    return
                }
                self.connectionState = .connected
                self.startReceiveLoop(for: task)
                self.refreshTopics()
            }
        }
    }

    func disconnect() {
        unsubscribe()
        cleanupSocket()
        connectionState = .disconnected
        topics.removeAll()
        isLoadingTopics = false
        topicError = nil
    }

    private func cleanupSocket() {
        receiveTask?.cancel()
        receiveTask = nil
        webSocketTask?.cancel(with: .goingAway, reason: nil)
        webSocketTask = nil
        advertisedTopics.removeAll()
    }

    func refreshTopics() {
        guard isConnected else { return }
        isLoadingTopics = true
        topicError = nil
        sendJSON([
            "op": "call_service",
            "id": topicServiceCallID,
            "service": "/rosapi/topics",
            "args": [:]
        ])
    }

    func subscribe(to topic: ROSTopicInfo) {
        guard isConnected else { return }
        if subscribedTopic?.name == topic.name { return }
        unsubscribe()
        subscribedTopic = topic
        latestMessageText = ""
        messageCount = 0
        measuredHz = nil
        lastMessageAt = nil
        recentTimestamps.removeAll()

        var payload: [String: Any] = [
            "op": "subscribe",
            "topic": topic.name,
            "throttle_rate": 0,
            "queue_length": 1
        ]
        if !topic.type.isEmpty {
            payload["type"] = topic.type
        }
        sendJSON(payload)
    }

    func unsubscribe() {
        guard let current = subscribedTopic else { return }
        if isConnected {
            sendJSON([
                "op": "unsubscribe",
                "topic": current.name
            ])
        }
        subscribedTopic = nil
        latestMessageText = ""
        messageCount = 0
        measuredHz = nil
        lastMessageAt = nil
        recentTimestamps.removeAll()
    }

    func publishDialogue(transcript: String, reply: String) {
        guard isConnected, autoPublishDialogue else { return }
        let tTopic = transcriptTopic.trimmingCharacters(in: .whitespacesAndNewlines)
        let rTopic = replyTopic.trimmingCharacters(in: .whitespacesAndNewlines)

        if !tTopic.isEmpty, !transcript.isEmpty {
            publishString(topic: tTopic, data: transcript)
        }
        if !rTopic.isEmpty, !reply.isEmpty {
            publishString(topic: rTopic, data: reply)
        }
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm:ss"
        lastPublishStatus = "\(formatter.string(from: Date())) に publish 済み"
    }

    private func publishString(topic: String, data: String) {
        if !advertisedTopics.contains(topic) {
            sendJSON([
                "op": "advertise",
                "topic": topic,
                "type": "std_msgs/msg/String"
            ])
            advertisedTopics.insert(topic)
        }
        sendJSON([
            "op": "publish",
            "topic": topic,
            "msg": ["data": data]
        ])
    }

    private func sendJSON(_ object: [String: Any]) {
        guard let task = webSocketTask,
              let data = try? JSONSerialization.data(withJSONObject: object),
              let text = String(data: data, encoding: .utf8) else { return }
        task.send(.string(text)) { [weak self] error in
            if let error {
                Task { @MainActor in
                    guard let self, self.webSocketTask === task else { return }
                    self.connectionState = .error(error.localizedDescription)
                    self.cleanupSocket()
                }
            }
        }
    }

    private func startReceiveLoop(for task: URLSessionWebSocketTask) {
        receiveTask?.cancel()
        receiveTask = Task { [weak self] in
            while !Task.isCancelled {
                do {
                    let message = try await task.receive()
                    guard let self, self.webSocketTask === task else { break }
                    let rawData: Data
                    switch message {
                    case .string(let text):
                        rawData = Data(text.utf8)
                    case .data(let data):
                        rawData = data
                    @unknown default:
                        continue
                    }
                    self.handleIncoming(rawData)
                } catch {
                    guard let self, self.webSocketTask === task else { break }
                    if !Task.isCancelled {
                        self.connectionState = .error("切断されました: \(error.localizedDescription)")
                        self.cleanupSocket()
                    }
                    break
                }
            }
        }
    }

    private func handleIncoming(_ data: Data) {
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let op = obj["op"] as? String else { return }

        switch op {
        case "service_response":
            guard (obj["id"] as? String) == topicServiceCallID else { return }
            isLoadingTopics = false
            let result = obj["result"] as? Bool ?? true
            guard result, let values = obj["values"] as? [String: Any],
                  let names = values["topics"] as? [String] else {
                topicError = "トピック一覧を取得できませんでした（rosapi が起動しているか確認してください）"
                return
            }
            let types = values["types"] as? [String] ?? []
            var list: [ROSTopicInfo] = []
            for (index, name) in names.enumerated() {
                let type = index < types.count ? types[index] : ""
                list.append(ROSTopicInfo(name: name, type: type))
            }
            topics = list.sorted { $0.name < $1.name }

        case "publish":
            guard let topicName = obj["topic"] as? String,
                  subscribedTopic?.name == topicName else { return }
            let nowUptime = ProcessInfo.processInfo.systemUptime
            recentTimestamps.append(nowUptime)
            if recentTimestamps.count > 25 {
                recentTimestamps.removeFirst(recentTimestamps.count - 25)
            }
            // Drop samples older than 10 seconds to keep Hz responsive
            recentTimestamps.removeAll { nowUptime - $0 > 10.0 }
            if recentTimestamps.count >= 2,
               let first = recentTimestamps.first,
               let last = recentTimestamps.last,
               last > first {
                measuredHz = Double(recentTimestamps.count - 1) / (last - first)
            } else {
                measuredHz = nil
            }
            messageCount += 1
            lastMessageAt = Date()

            if let msg = obj["msg"],
               JSONSerialization.isValidJSONObject(msg),
               let pretty = try? JSONSerialization.data(withJSONObject: msg, options: [.prettyPrinted, .sortedKeys]),
               let text = String(data: pretty, encoding: .utf8) {
                latestMessageText = String(text.prefix(4000))
            } else if let msg = obj["msg"] {
                latestMessageText = String(describing: msg)
            }

        default:
            break
        }
    }
}
