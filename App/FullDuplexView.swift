import HaruKit
import SwiftUI
import UniformTypeIdentifiers

struct FullDuplexSectionView: View {
    @ObservedObject var store: FullDuplexStore
    @ObservedObject var probe: AudioProbe
    @State private var importingVoice = false
    @State private var importingGGUF = false

    private var memorySnapshot: DeviceMemorySnapshot {
        DeviceMemorySnapshot.capture()
    }

    var body: some View {
        Group {
            if let progress = store.downloadProgress {
                Section("Haru-4B ダウンロード中") {
                    DownloadStatusView(progress: progress)
                    Button(role: .destructive) {
                        store.cancelDownload()
                    } label: {
                        Label("ダウンロードを中断（再開可能）", systemImage: "pause.circle")
                    }
                }
            }

            Section("Full-Duplex 音声会話（Haru-4B）") {
                VStack(alignment: .leading, spacing: 12) {
                    HStack {
                        Circle()
                            .fill(statusColor)
                            .frame(width: 10, height: 10)
                        Text(store.statusLabel)
                            .font(.subheadline.weight(.semibold))
                        Spacer()
                        StatusBadge(
                            text: store.isModelInstalled ? "準備完了" : "未ダウンロード",
                            color: store.isModelInstalled ? .green : .orange
                        )
                    }

                    if store.isLive {
                        VStack(alignment: .leading, spacing: 4) {
                            HStack {
                                Text("マイク入力レベル")
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                                Spacer()
                                if let ms = store.conversation.inferenceMs {
                                    Text("推論 \(Int(ms)) ms")
                                        .font(.caption2.monospacedDigit())
                                        .foregroundStyle(.secondary)
                                }
                                if let buf = store.conversation.playbackMs {
                                    Text("バッファ \(buf) ms")
                                        .font(.caption2.monospacedDigit())
                                        .foregroundStyle(.secondary)
                                }
                            }
                            ProgressView(value: Double(min(1, max(0, store.conversation.inputLevel))))
                                .tint(.green)
                        }
                    }

                    if !store.isActiveSession {
                        Button {
                            Task {
                                await store.startConversation {
                                    await probe.unloadAllForFullDuplex()
                                }
                            }
                        } label: {
                            HStack {
                                Image(systemName: "waveform.circle.fill")
                                    .font(.title3)
                                Text("全二重会話を開始")
                                    .font(.headline)
                            }
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 6)
                        }
                        .buttonStyle(.borderedProminent)
                        .disabled(!store.isModelInstalled || store.isDownloading || probe.isRunning)
                    } else {
                        HStack(spacing: 10) {
                            Button {
                                store.toggleMute()
                            } label: {
                                Label(
                                    store.conversation.status == .paused ? "マイク再開" : "ミュート",
                                    systemImage: store.conversation.status == .paused ? "mic.fill" : "mic.slash.fill"
                                )
                                .frame(maxWidth: .infinity)
                            }
                            .buttonStyle(.borderedProminent)
                            .tint(store.conversation.status == .paused ? .accentColor : .orange)
                            .disabled(store.conversation.status == .loading || store.conversation.status == .closing)

                            Button(role: .destructive) {
                                store.stopConversation()
                            } label: {
                                Label("終了", systemImage: "stop.circle.fill")
                                    .frame(maxWidth: .infinity)
                            }
                            .buttonStyle(.bordered)
                        }
                    }

                    if let failure = store.conversation.failure {
                        Label(failure.localizedDescription, systemImage: "exclamationmark.triangle.fill")
                            .font(.footnote)
                            .foregroundStyle(.red)
                    } else if let message = store.message {
                        Text(message)
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }

                    ModelMemoryBar(
                        estimatedBytes: store.requiredMemoryBytes,
                        limitBytes: memorySnapshot.processLimit,
                        label: "Haru-4B 必要メモリ目安"
                    )

                    if memorySnapshot.availableBudget > 0 && memorySnapshot.availableBudget < store.requiredMemoryBytes {
                        Label(
                            "現在の空きメモリ（約 \(modelBytes(memorySnapshot.availableBudget))）が必要量（約 \(modelBytes(store.requiredMemoryBytes))）を下回っています。Haru-4B は最小の Q4_K でも約 5.1 GB 以上必要なため、12 GB RAM 以上の端末向けです（4 GB の iPhone 11 / 8 GB の iPhone 16 では OOM になります）。",
                            systemImage: "exclamationmark.triangle.fill"
                        )
                        .font(.caption)
                        .foregroundStyle(.orange)
                    }

                    Text("話しながら割り込みできる音声対音声（Full-Duplex）モデルです。開始時に通常のASR/LLM/TTSメモリを自動解放します。キャラクター設定の指示も反映されます。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                .padding(.vertical, 4)
            }

            Section("Haru-4B 設定・モデル管理") {
                Picker("推論エンジン", selection: $store.selectedEngine) {
                    Text("MLX（推奨・日本語）").tag(HaruEngine.mlx)
                    Text("speech.cpp（実験的）").tag(HaruEngine.speechCpp)
                }
                .disabled(store.isActiveSession || store.isDownloading)

                Picker("返答の声", selection: $store.selectedVoice) {
                    ForEach(HaruVoicePreset.allCases) { preset in
                        Text(preset.label).tag(preset)
                    }
                }
                .disabled(store.isActiveSession)

                Button {
                    importingVoice = true
                } label: {
                    Label("参照音声ファイルを登録", systemImage: "waveform.badge.plus")
                }
                .disabled(store.isActiveSession)

                if store.isModelInstalled {
                    if let label = store.installedLabel {
                        LabeledContent("保存済みモデル", value: label)
                    }
                    if let bytes = store.installedBytes {
                        LabeledContent("保存サイズ", value: modelBytes(bytes))
                    }
                    Button(role: .destructive) {
                        store.deleteDownloadedModel()
                    } label: {
                        Label("保存済み Haru-4B を削除", systemImage: "trash")
                    }
                    .disabled(store.isActiveSession || store.isDownloading)
                } else {
                    if store.selectedEngine == .speechCpp {
                        Button {
                            store.downloadLightQ4GGUF()
                        } label: {
                            Label("省メモリ版 Haru-4B Q4_K をダウンロード（約4.5GB・8GB端末向け）", systemImage: "arrow.down.circle.fill")
                        }
                        .buttonStyle(.borderedProminent)
                        .disabled(store.isActiveSession || store.isDownloading)
                    }

                    LabeledContent("標準版の通信量目安", value: modelBytes(Int64(store.selectedEngine.downloadBytes)))
                    Button {
                        store.startDownload()
                    } label: {
                        Label(
                            store.canResumeDownload ? "標準版ダウンロードを再開" : "標準版 Haru-4B をダウンロード",
                            systemImage: "arrow.down.circle"
                        )
                    }
                    .buttonStyle(.bordered)
                    .disabled(store.isActiveSession || store.isDownloading)
                }

                if store.selectedEngine == .speechCpp {
                    Button {
                        importingGGUF = true
                    } label: {
                        Label("任意の Haru GGUF ファイルを読み込む", systemImage: "folder")
                    }
                    .disabled(store.isActiveSession || store.isDownloading)
                }
            }
        }
        .onAppear {
            store.refreshModelState()
        }
        .fileImporter(isPresented: $importingVoice, allowedContentTypes: [.audio]) { result in
            store.importReferenceVoice(result)
        }
        .fileImporter(isPresented: $importingGGUF, allowedContentTypes: [.data]) { result in
            store.importCustomGGUF(result)
        }
    }

    private var statusColor: Color {
        switch store.conversation.status {
        case .running: return .green
        case .loading, .connecting: return .orange
        case .paused: return .yellow
        case .idle, .closing: return .secondary.opacity(0.4)
        }
    }
}
