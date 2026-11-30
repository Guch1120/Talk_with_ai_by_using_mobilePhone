import Speech
import SwiftUI
import UIKit
import UniformTypeIdentifiers

struct MainTabs: View {
    @ObservedObject var probe: AudioProbe
    @Environment(\.scenePhase) private var scenePhase
    @AppStorage("conversation.language") private var language = "ja"

    var body: some View {
        TabView {
            NavigationStack {
                ConversationTab(probe: probe)
            }
            .tabItem { Label("会話", systemImage: "bubble.left.and.text.bubble.right") }

            NavigationStack {
                ModelsTab(probe: probe)
            }
            .tabItem { Label("モデル", systemImage: "shippingbox") }

            NavigationStack {
                Form {
                    Section("USB接続") {
                        LabeledContent("状態", value: probe.status)
                        ConnectionButton(probe: probe)
                    }
                    Section("音声の疎通確認") {
                        Text("PC側のテストを通常モードで実行すると、受け取ったPCMをPCへ返します。")
                    }
                }
                .navigationTitle("接続")
            }
            .tabItem { Label("接続", systemImage: "cable.connector") }

            NavigationStack {
                Form {
                    SpeechPermissionSection(probe: probe)
                    Picker("会話言語", selection: $language) {
                        Text("日本語").tag("ja")
                        Text("英語").tag("en")
                    }
                    NavigationLink("キャラクター設定") { CharacterSettingsView() }
                }
                .navigationTitle("設定")
            }
            .tabItem { Label("設定", systemImage: "gearshape") }
        }
        .onChange(of: scenePhase, initial: true) { _, phase in
            guard phase == .active else { return }
            probe.refreshSpeechAuthorization()
            probe.refreshStorage()
        }
    }
}

private struct ConversationTab: View {
    @ObservedObject var probe: AudioProbe

    var body: some View {
        Form {
            Section("PCとの会話") {
                LabeledContent("状態", value: probe.status)
                ConnectionButton(probe: probe)
                Button("会話履歴をリセット") { probe.resetConversation() }
            }
            Section("iPhone単体で試す") {
                LabeledContent("状態", value: probe.standaloneStatus)
                Button(probe.isRecording ? "録音を終えて送る" : "マイクで話す") {
                    Task { await probe.toggleStandaloneRecording() }
                }
                .disabled(probe.isRunning || (probe.isStandaloneBusy && !probe.isRecording))
                if probe.isStandaloneBusy && !probe.isRecording {
                    Button("中止") { probe.cancelStandalonePlayback() }
                }
                Text("最大5秒録音し、応答をiPhoneで再生します。USB待ち受けを停止してから使えます。")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
            SpeechPermissionSection(probe: probe)
            if probe.installedModelSize == nil {
                Section {
                    Text("「モデル」タブで会話用のGGUFを登録してください。")
                }
            }
            if !probe.transcript.isEmpty {
                Section("文字起こし") {
                    Text(probe.transcript).textSelection(.enabled)
                }
            }
            if !probe.reply.isEmpty {
                Section("応答") {
                    Text(probe.reply).textSelection(.enabled)
                }
            }
        }
        .navigationTitle("会話")
    }
}

private struct ConnectionButton: View {
    @ObservedObject var probe: AudioProbe

    var body: some View {
        Button {
            if probe.isRunning {
                probe.stop()
            } else {
                probe.start()
            }
        } label: {
            Label(probe.isRunning ? "停止" : "開始",
                  systemImage: probe.isRunning ? "stop.circle" : "play.circle")
        }
    }
}

private struct SpeechPermissionSection: View {
    @ObservedObject var probe: AudioProbe
    @Environment(\.openURL) private var openURL

    var body: some View {
        Section("iPhone標準の音声認識") {
            switch probe.speechAuthorization {
            case .authorized:
                Label("許可済み", systemImage: "checkmark.circle.fill")
                    .foregroundStyle(.green)
            case .notDetermined:
                Button {
                    Task { await probe.authorizeSpeech() }
                } label: {
                    Label("音声認識を許可", systemImage: "waveform")
                }
            case .denied:
                Label("許可されていません", systemImage: "exclamationmark.circle")
                    .foregroundStyle(.orange)
                Button("iPhoneの設定を開く") {
                    if let url = URL(string: UIApplication.openSettingsURLString) { openURL(url) }
                }
            case .restricted:
                Label("利用が制限されています", systemImage: "lock")
                    .foregroundStyle(.secondary)
            @unknown default:
                Text("許可状態を確認できません")
            }
        }
    }
}

private struct ModelsTab: View {
    @ObservedObject var probe: AudioProbe
    @State private var importing = false

    var body: some View {
        Form {
            Section("端末ストレージ") {
                LabeledContent("空き容量", value: probe.freeStorage.map(modelBytes) ?? "取得できません")
            }
            Section("音声モデル") {
                NavigationLink("ASR・TTSモデル") { SpeechModelBrowser(models: probe.speechModels) }
            }
            Section("端末のLLM") {
                Text(probe.modelStatus)
                ForEach(probe.installedModels) { model in
                    VStack(alignment: .leading, spacing: 6) {
                        Text(model.name)
                        Text(modelBytes(model.size)).font(.caption).foregroundStyle(.secondary)
                        if probe.activeModelID == model.id {
                            Label("使用中", systemImage: "checkmark.circle.fill").foregroundStyle(.green)
                        } else {
                            Button("このモデルをロード") { Task { await probe.selectModel(model) } }
                                .disabled(probe.isPreparingModel)
                        }
                    }
                }
                Button("GGUFファイルを読み込む") { importing = true }
                    .disabled(probe.isPreparingModel)
            }
            Section("Hugging Face") {
                NavigationLink("モデルを検索") { HubBrowser(probe: probe) }
                Text(HubModelFile.starter.name)
                LabeledContent("ダウンロード容量", value: modelBytes(HubModelFile.starter.size))
                if let progress = probe.downloadProgress {
                    DownloadStatusView(progress: progress)
                } else {
                    Button("ダウンロード") {
                        Task { await probe.downloadModel(.starter) }
                    }
                    .disabled(probe.isPreparingModel)
                }
            }
        }
        .navigationTitle("モデル")
        .onAppear { probe.refreshStorage() }
        .fileImporter(isPresented: $importing, allowedContentTypes: [.data]) { result in
            Task { await probe.importModel(result) }
        }
    }
}

struct DownloadStatusView: View {
    let progress: ModelDownloadProgress

    var body: some View {
        ProgressView(value: progress.fraction) {
            Text("ダウンロード中")
        } currentValueLabel: {
            Text(progress.fraction.formatted(.percent.precision(.fractionLength(0))))
                .monospacedDigit()
        }
        LabeledContent("受信済み", value: "\(modelBytes(progress.received)) / \(modelBytes(progress.total))")
        if let rate = progress.bytesPerSecond, rate > 0 {
            let perSecond = modelBytes(Int64(rate))
            LabeledContent("転送速度", value: "\(perSecond)/秒")
        }
        if let remaining = progress.secondsRemaining {
            let estimate = Date().addingTimeInterval(remaining)
            let seconds = Int(ceil(remaining))
            LabeledContent("残り時間", value: Duration.seconds(seconds).formatted(.units()))
            LabeledContent("完了予定", value: estimate.formatted(date: .omitted, time: .shortened))
        } else {
            LabeledContent("完了予定", value: progress.fraction >= 1 ? "受信完了" : "転送速度を測定中")
        }
    }
}

func modelBytes(_ count: Int64) -> String {
    ByteCountFormatter.string(fromByteCount: count, countStyle: .file)
}
