import SwiftUI
import UIKit

struct ROSConnectionSection: View {
    @ObservedObject var rosBridge: ROSBridgeClient
    @State private var showTopicSettings = false
    @State private var copiedCommand: String?

    private let installCommand = "sudo apt install ros-$ROS_DISTRO-rosbridge-suite"
    private let launchCommand = "ros2 launch rosbridge_server rosbridge_websocket_launch.xml"
    private let ipCommand = "hostname -I"

    private var statusColor: Color {
        switch rosBridge.connectionState {
        case .connected: return .green
        case .connecting: return .orange
        case .disconnected: return .secondary
        case .error: return .red
        }
    }

    var body: some View {
        Section {
            HStack(spacing: 8) {
                Circle()
                    .fill(statusColor)
                    .frame(width: 10, height: 10)
                Text("ROS 2（rosbridge）")
                    .font(.subheadline.weight(.semibold))
                Spacer()
                StatusBadge(text: rosBridge.connectionState.label, color: statusColor)
            }

            VStack(alignment: .leading, spacing: 4) {
                Text("rosbridge WebSocket URL")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                TextField("ws://192.168.1.10:9090", text: $rosBridge.serverURL)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .keyboardType(.URL)
                    .font(.system(.subheadline, design: .monospaced))
                    .disabled(rosBridge.isConnected)
            }

            Button {
                if rosBridge.isConnected {
                    rosBridge.disconnect()
                } else {
                    rosBridge.connect()
                }
            } label: {
                HStack {
                    Image(systemName: rosBridge.isConnected ? "xmark.circle.fill" : "network")
                    Text(rosBridge.isConnected ? "ROS 2 ネットワークから切断" : "ROS 2 ネットワークに接続")
                        .font(.subheadline.weight(.semibold))
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 4)
            }
            .buttonStyle(.borderedProminent)
            .tint(rosBridge.isConnected ? .red : .accentColor)

            if rosBridge.isConnected {
                NavigationLink {
                    ROSTopicInspectorView(rosBridge: rosBridge)
                } label: {
                    HStack {
                        Label("トピック一覧・中身・周波数(Hz)を確認", systemImage: "waveform.path.ecg")
                            .font(.subheadline.weight(.medium))
                        Spacer()
                        if !rosBridge.topics.isEmpty {
                            StatusBadge(text: "\(rosBridge.topics.count) 件", color: .teal)
                        }
                    }
                }
            }

            Toggle("会話結果をROS 2へ自動Publish", isOn: $rosBridge.autoPublishDialogue)

            if let publishStatus = rosBridge.lastPublishStatus {
                Label(publishStatus, systemImage: "paperplane.circle.fill")
                    .font(.caption)
                    .foregroundStyle(.teal)
            }

            DisclosureGroup("PC側 rosbridge の導入・使い方・トピック設定", isExpanded: $showTopicSettings) {
                VStack(alignment: .leading, spacing: 10) {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("1. PC側（ROS 2環境）に標準パッケージを導入（初回のみ）")
                            .font(.caption2.weight(.semibold))
                        commandBox(installCommand)
                    }

                    VStack(alignment: .leading, spacing: 4) {
                        Text("2. PC側で rosbridge_server を起動（ポート 9090・rosapi 同梱）")
                            .font(.caption2.weight(.semibold))
                        commandBox(launchCommand)
                    }

                    VStack(alignment: .leading, spacing: 4) {
                        Text("3. PCのIPを確認し、上のURL欄へ ws://<PCのIP>:9090 を入力")
                            .font(.caption2.weight(.semibold))
                        commandBox(ipCommand)
                        Text("・同一Wi-Fi（またはiPhoneのUSBテザリング）で接続できます。\n・USBケーブル＋iproxyのみで繋ぐ場合は、下の「PC連携サーバー」から bridge.py を取り出して `python3 bridge.py --url http://127.0.0.1:8765 --ros2` を使ってください。")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }

                    Divider()

                    VStack(alignment: .leading, spacing: 4) {
                        Text("AI応答トピック（std_msgs/msg/String）")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                        TextField("/talk_with_ai/reply", text: $rosBridge.replyTopic)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            .font(.system(.caption, design: .monospaced))
                    }

                    VStack(alignment: .leading, spacing: 4) {
                        Text("認識テキストトピック（std_msgs/msg/String）")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                        TextField("/talk_with_ai/transcript", text: $rosBridge.transcriptTopic)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            .font(.system(.caption, design: .monospaced))
                    }
                }
                .padding(.vertical, 4)
            }
            .font(.caption.weight(.medium))
        } header: {
            Text("ROS 2 ネットワーク連携")
        } footer: {
            Text("ROS 2 標準の rosbridge_server に直接接続し、会話のPublishとトピック一覧・中身・周波数(Hz)の疎通確認ができます。")
        }
    }

    private func commandBox(_ command: String) -> some View {
        HStack(spacing: 6) {
            Text(command)
                .font(.system(.caption2, design: .monospaced))
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
            Button {
                UIPasteboard.general.string = command
                copiedCommand = command
            } label: {
                Image(systemName: copiedCommand == command ? "checkmark" : "doc.on.doc")
                    .font(.caption2)
            }
            .buttonStyle(.bordered)
            .controlSize(.mini)
        }
        .padding(6)
        .background(Color(.tertiarySystemBackground), in: RoundedRectangle(cornerRadius: 6))
    }
}

struct ROSTopicInspectorView: View {
    @ObservedObject var rosBridge: ROSBridgeClient
    @State private var searchText = ""

    private var filteredTopics: [ROSTopicInfo] {
        let trimmed = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return rosBridge.topics }
        return rosBridge.topics.filter {
            $0.name.localizedCaseInsensitiveContains(trimmed)
                || $0.type.localizedCaseInsensitiveContains(trimmed)
        }
    }

    var body: some View {
        List {
            if let active = rosBridge.subscribedTopic {
                Section("購読中トピックのモニタ") {
                    VStack(alignment: .leading, spacing: 8) {
                        HStack {
                            Text(active.name)
                                .font(.system(.subheadline, design: .monospaced).weight(.semibold))
                                .lineLimit(2)
                            Spacer()
                            Button("停止") {
                                rosBridge.unsubscribe()
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.mini)
                            .tint(.red)
                        }

                        if !active.type.isEmpty {
                            Text(active.type)
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }

                        HStack(spacing: 8) {
                            if let hz = rosBridge.measuredHz {
                                StatusBadge(text: String(format: "%.2f Hz", hz), color: .green)
                            } else {
                                StatusBadge(text: rosBridge.messageCount > 0 ? "計測中 (1件)" : "受信待ち", color: .orange)
                            }
                            StatusBadge(text: "\(rosBridge.messageCount) 件受信", color: .blue)
                            if let last = rosBridge.lastMessageAt {
                                Text(last, style: .time)
                                    .font(.caption2.monospacedDigit())
                                    .foregroundStyle(.secondary)
                            }
                        }

                        if rosBridge.latestMessageText.isEmpty {
                            Text("メッセージの到着を待っています...")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .padding(.vertical, 4)
                        } else {
                            ScrollView(.vertical) {
                                Text(rosBridge.latestMessageText)
                                    .font(.system(.caption2, design: .monospaced))
                                    .textSelection(.enabled)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                            }
                            .frame(maxHeight: 220)
                            .padding(8)
                            .background(Color(.tertiarySystemBackground), in: RoundedRectangle(cornerRadius: 8))
                        }
                    }
                    .padding(.vertical, 2)
                }
            }

            Section {
                if rosBridge.isLoadingTopics {
                    HStack(spacing: 10) {
                        ProgressView()
                        Text("トピック一覧を取得中...")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    }
                } else if let error = rosBridge.topicError {
                    Label(error, systemImage: "exclamationmark.triangle.fill")
                        .font(.footnote)
                        .foregroundStyle(.orange)
                } else if filteredTopics.isEmpty {
                    Text(rosBridge.topics.isEmpty ? "トピックが見つかりません。「更新」を押してください。" : "一致するトピックがありません。")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }

                ForEach(filteredTopics) { topic in
                    let isSelected = rosBridge.subscribedTopic?.name == topic.name
                    Button {
                        if isSelected {
                            rosBridge.unsubscribe()
                        } else {
                            rosBridge.subscribe(to: topic)
                        }
                    } label: {
                        HStack(alignment: .center, spacing: 8) {
                            VStack(alignment: .leading, spacing: 3) {
                                Text(topic.name)
                                    .font(.system(.subheadline, design: .monospaced).weight(isSelected ? .bold : .medium))
                                    .foregroundStyle(isSelected ? Color.accentColor : Color.primary)
                                if !topic.type.isEmpty {
                                    Text(topic.type)
                                        .font(.caption2)
                                        .foregroundStyle(.secondary)
                                }
                            }
                            Spacer()
                            if isSelected {
                                StatusBadge(text: "購読中", color: .green)
                            } else {
                                Image(systemName: "eye")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        }
                        .padding(.vertical, 2)
                    }
                    .buttonStyle(.plain)
                }
            } header: {
                Text("ROS 2 トピック一覧（\(filteredTopics.count)件・タップで中身とHzを確認）")
            }
        }
        .navigationTitle("ROS 2 トピック確認")
        .keyboardDismissToolbar()
        .navigationBarTitleDisplayMode(.inline)
        .searchable(text: $searchText, prompt: "トピック名・型名で絞り込み")
        .textInputAutocapitalization(.never)
        .autocorrectionDisabled()
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button("更新") {
                    rosBridge.refreshTopics()
                }
                .disabled(!rosBridge.isConnected || rosBridge.isLoadingTopics)
            }
        }
        .onAppear {
            if rosBridge.isConnected && rosBridge.topics.isEmpty {
                rosBridge.refreshTopics()
            }
        }
        .onDisappear {
            rosBridge.unsubscribe()
        }
    }
}
