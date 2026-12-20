import AVFoundation
import IrodoriTTSV5
import SwiftUI

struct IrodoriCuratedRepo: Identifiable {
    let id: String
    let title: String
    let subtitle: String
    let badge: String
}

private let curatedIrodoriRepos: [IrodoriCuratedRepo] = [
    IrodoriCuratedRepo(
        id: "sakasegawa/Irodori-TTS-v5-Small-PDD-2step-GGUF",
        title: "Irodori-TTS-v5-Small-PDD-2step (最速蒸留版)",
        subtitle: "DeNA AI の PDD 2ステップ蒸留版 GGUF（speech.cpp v0.19+対応）。応答速度最優先の会話用途におすすめ。",
        badge: "最速おすすめ"
    ),
    IrodoriCuratedRepo(
        id: "sakasegawa/Irodori-TTS-v5-Small-PDD-4step-GGUF",
        title: "Irodori-TTS-v5-Small-PDD-4step (高速・高音質)",
        subtitle: "DeNA AI の PDD 4ステップ蒸留版 GGUF（speech.cpp v0.19+対応）。速度と読み精度・自然さの両立におすすめ。",
        badge: "バランス推奨"
    ),
    IrodoriCuratedRepo(
        id: "sakasegawa/Irodori-TTS-v5-Small-MF-GGUF",
        title: "Irodori-TTS-v5-Small-MF (MeanFlow 版)",
        subtitle: "4〜8ステップで高速生成できる公式 MeanFlow 版の GGUF（speech.cpp v0.16+対応）。",
        badge: "高速"
    ),
    IrodoriCuratedRepo(
        id: "sakasegawa/Irodori-TTS-v5-Small-GGUF",
        title: "Irodori-TTS-v5-Small (通常版 GGUF)",
        subtitle: "公式 Aratako/Irodori-TTS-v5-Small の GGUF 変換版。Q4_K (約1.1GB) が iPhone におすすめ。",
        badge: "標準品質"
    ),
    IrodoriCuratedRepo(
        id: "p1atdev/Irodori-TTS-v5-Small-Sref-GGUF",
        title: "Irodori-TTS-v5-Small-Sref (GGUF)",
        subtitle: "参照音声（ゼロショット複製）強化版の GGUF。声クローン用途に好適。",
        badge: "声クローン向け"
    ),
]

struct IrodoriModelBrowser: View {
    @ObservedObject var speechModels: SpeechModelStore
    @State private var query = "Irodori-TTS"
    @State private var sortOrder: HubSortOrder = .downloads
    @State private var repositories: [HubRepository] = []
    @State private var isLoading = false
    @State private var errorMessage: String?

    private let quickTags = ["Irodori-TTS-v5-Small-PDD", "Irodori-TTS-v5-Small-MF", "Irodori-TTS-v5", "Irodori-TTS"]

    var body: some View {
        List {
            Section {
                Text("iOS では speech.cpp (Metal) 用の GGUF 形式モデルを動作させます。公式・有志ファインチューニング版（MeanFlow 等）の GGUF 変換済みリポジトリを検索して取得できます。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Section("おすすめ Irodori-TTS v5 リポジトリ") {
                ForEach(curatedIrodoriRepos) { repo in
                    NavigationLink {
                        IrodoriRepositoryDetailView(repositoryID: repo.id, speechModels: speechModels)
                    } label: {
                        VStack(alignment: .leading, spacing: 4) {
                            HStack(spacing: 6) {
                                Text(repo.title)
                                    .font(.subheadline.weight(.semibold))
                                Text(repo.badge)
                                    .font(.caption2.weight(.semibold))
                                    .padding(.horizontal, 6)
                                    .padding(.vertical, 2)
                                    .background(Color.accentColor.opacity(0.15), in: Capsule())
                                    .foregroundStyle(Color.accentColor)
                            }
                            Text(repo.id)
                                .font(.caption2.monospaced())
                                .foregroundStyle(.secondary)
                            Text(repo.subtitle)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        .padding(.vertical, 2)
                    }
                }
            }

            Section("Hugging Face で Irodori GGUF を検索") {
                HStack(spacing: 8) {
                    TextField("例: Irodori-TTS-v5, MF", text: $query)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .submitLabel(.search)
                        .onSubmit { Task { await search() } }
                    Button("検索") {
                        Task { await search() }
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                }

                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 6) {
                        ForEach(quickTags, id: \.self) { tag in
                            Button(tag) {
                                query = tag
                                Task { await search() }
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.mini)
                        }
                    }
                }

                Picker("並び替え", selection: $sortOrder) {
                    ForEach(HubSortOrder.allCases) { order in
                        Text(order.label).tag(order)
                    }
                }
                .pickerStyle(.menu)
                .onChange(of: sortOrder) { _, _ in
                    Task { await search() }
                }
            }

            Section("検索結果（GGUF）") {
                if isLoading {
                    HStack(spacing: 8) {
                        ProgressView()
                        Text("Hugging Face を検索中...")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                } else if let errorMessage {
                    Text(errorMessage)
                        .font(.caption)
                        .foregroundStyle(.red)
                } else if repositories.isEmpty {
                    Text("該当する GGUF リポジトリが見つかりませんでした。検索ワードを変えてお試しください。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                } else {
                    ForEach(repositories) { repo in
                        NavigationLink {
                            IrodoriRepositoryDetailView(repositoryID: repo.id, speechModels: speechModels)
                        } label: {
                            VStack(alignment: .leading, spacing: 3) {
                                Text(repo.id)
                                    .font(.subheadline.weight(.medium))
                                HStack(spacing: 12) {
                                    Label(HuggingFaceCatalog.compactCount(repo.downloads), systemImage: "arrow.down.circle")
                                    Label(HuggingFaceCatalog.compactCount(repo.likes), systemImage: "heart")
                                }
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                            }
                            .padding(.vertical, 2)
                        }
                    }
                }
            }
        }
        .navigationTitle("Irodori-TTS v5 取得")
        .navigationBarTitleDisplayMode(.inline)
        .task {
            if repositories.isEmpty {
                await search()
            }
        }
    }

    private func search() async {
        isLoading = true
        errorMessage = nil
        defer { isLoading = false }
        do {
            repositories = try await HuggingFaceCatalog.irodoriRepositories(query, sort: sortOrder)
        } catch {
            errorMessage = error.localizedDescription
        }
    }
}

struct IrodoriRepositoryDetailView: View {
    let repositoryID: String
    @ObservedObject var speechModels: SpeechModelStore
    @State private var files: [HubModelFile] = []
    @State private var isLoading = false
    @State private var errorMessage: String?

    var body: some View {
        List {
            if let progress = speechModels.downloadProgress {
                Section("ダウンロード進捗") {
                    DownloadStatusView(progress: progress)
                    Button(role: .destructive) {
                        speechModels.cancelIrodoriDownload()
                    } label: {
                        Label("ダウンロードを中止", systemImage: "xmark.circle")
                    }
                    .font(.caption)
                }
            }

            Section {
                HStack {
                    Text(repositoryID)
                        .font(.caption.monospaced())
                        .foregroundStyle(.secondary)
                    Spacer()
                    if let webURL = HuggingFaceCatalog.webURL(for: repositoryID) {
                        Link("HFで開く", destination: webURL)
                            .font(.caption)
                    }
                }
                Text("iPhone では Q4_K（約1.1GB）または Q5_K（約1.2GB）が速度・音質・メモリのバランスに優れています。")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }

            Section("GGUF ファイル一覧") {
                if isLoading {
                    HStack(spacing: 8) {
                        ProgressView()
                        Text("ファイル一覧を取得中...")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                } else if let errorMessage {
                    Text(errorMessage)
                        .font(.caption)
                        .foregroundStyle(.red)
                } else if files.isEmpty {
                    Text("このリポジトリには単体で読み込める GGUF ファイルが見つかりませんでした。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                } else {
                    ForEach(files) { file in
                        irodoriFileRow(file)
                    }
                }
            }
        }
        .navigationTitle(repositoryID.split(separator: "/").last.map(String.init) ?? repositoryID)
        .navigationBarTitleDisplayMode(.inline)
        .task {
            await loadFiles()
        }
    }

    @ViewBuilder
    private func irodoriFileRow(_ file: HubModelFile) -> some View {
        let installed = speechModels.installedIrodoriModels.contains { $0.id == file.name }
        let quant = HubModelFile.extractQuantTag(from: file.name)
        let isRecommended = (quant == "Q4_K" || quant == "Q4_K_M" || quant == "Q5_K")
        let fit = ModelMemoryFit.estimate(sizeBytes: file.size)

        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Text(file.name)
                    .font(.subheadline.weight(.medium))
                    .lineLimit(2)
                Spacer(minLength: 4)
                if installed {
                    Text("保存済み")
                        .font(.caption2.weight(.semibold))
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(Color.green.opacity(0.15), in: Capsule())
                        .foregroundStyle(.green)
                } else if isRecommended {
                    Text("おすすめ")
                        .font(.caption2.weight(.semibold))
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(Color.accentColor.opacity(0.15), in: Capsule())
                        .foregroundStyle(Color.accentColor)
                }
            }

            HStack(spacing: 10) {
                Text(modelBytes(file.size))
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
                if let quant {
                    Text(quant)
                        .font(.caption2.weight(.semibold))
                        .padding(.horizontal, 5)
                        .padding(.vertical, 1)
                        .background(Color(.tertiarySystemFill), in: Capsule())
                }
                Text(fit.label)
                    .font(.caption2)
                    .foregroundStyle(fit.color)
            }

            HStack {
                Spacer()
                if installed {
                    Button("ロードして使用") {
                        if let model = speechModels.installedIrodoriModels.first(where: { $0.id == file.name }) {
                            Task { await speechModels.selectIrodoriModel(model) }
                        }
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .disabled(speechModels.isPreparing)
                } else {
                    Button("ダウンロード") {
                        Task { await speechModels.downloadIrodoriModel(file) }
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                    .disabled(speechModels.isPreparing)
                }
            }
        }
        .padding(.vertical, 4)
    }

    private func loadFiles() async {
        isLoading = true
        errorMessage = nil
        defer { isLoading = false }
        do {
            let fetched = try await HuggingFaceCatalog.files(in: repositoryID)
            files = fetched.filter { !$0.name.lowercased().hasSuffix(".voice.gguf") }
        } catch {
            errorMessage = error.localizedDescription
        }
    }
}

@MainActor
private final class IrodoriReferenceVoiceIO: NSObject, ObservableObject, AVAudioPlayerDelegate {
    @Published var isRecording = false
    @Published var playingURL: URL?
    @Published var elapsedSeconds: TimeInterval = 0
    @Published var errorMessage: String?

    var isPlaying: Bool { playingURL != nil }

    static let maxDuration: TimeInterval = 15.0

    private var recorder: AVAudioRecorder?
    private var recordingURL: URL?
    private var timer: Timer?
    private var player: AVAudioPlayer?

    func startRecording(onAutoStop: @escaping (URL) -> Void) async {
        errorMessage = nil
        stopPlayback()
        let granted = await AVAudioApplication.requestRecordPermission()
        guard granted else {
            errorMessage = "マイクの使用が許可されていません。「設定」アプリからマイクを許可してください。"
            return
        }
        let tempURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("irodori-ref-\(UUID().uuidString).wav")
        let settings: [String: Any] = [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVSampleRateKey: 48_000,
            AVNumberOfChannelsKey: 1,
            AVLinearPCMBitDepthKey: 16,
            AVLinearPCMIsFloatKey: false,
            AVLinearPCMIsBigEndianKey: false,
        ]
        do {
            let session = AVAudioSession.sharedInstance()
            try session.setCategory(.playAndRecord, mode: .default, options: [.defaultToSpeaker, .allowBluetooth])
            try session.setActive(true)
            let newRecorder = try AVAudioRecorder(url: tempURL, settings: settings)
            guard newRecorder.record() else {
                errorMessage = "録音を開始できませんでした。"
                return
            }
            recorder = newRecorder
            recordingURL = tempURL
            elapsedSeconds = 0
            isRecording = true

            timer?.invalidate()
            timer = Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { [weak self] _ in
                Task { @MainActor [weak self] in
                    guard let self, self.isRecording, let rec = self.recorder else { return }
                    self.elapsedSeconds = rec.currentTime
                    if rec.currentTime >= Self.maxDuration {
                        if let url = self.stopRecording() {
                            onAutoStop(url)
                        }
                    }
                }
            }
        } catch {
            errorMessage = "録音開始に失敗しました: \(error.localizedDescription)"
            cleanupRecording()
        }
    }

    func stopRecording() -> URL? {
        timer?.invalidate()
        timer = nil
        recorder?.stop()
        let url = recordingURL
        recorder = nil
        recordingURL = nil
        isRecording = false
        try? AVAudioSession.sharedInstance().setActive(false, options: [.notifyOthersOnDeactivation])
        return url
    }

    func cleanupRecording() {
        if let url = stopRecording() {
            try? FileManager.default.removeItem(at: url)
        }
    }

    func togglePlayback(url: URL? = nil) {
        let targetURL = url ?? IrodoriSpeechEngine.currentReferenceWavURL
        if playingURL == targetURL {
            stopPlayback()
            return
        }
        stopPlayback()
        errorMessage = nil
        guard FileManager.default.fileExists(atPath: targetURL.path) else {
            errorMessage = "試聴できる参照音声 WAV が見つかりません。"
            return
        }
        do {
            let session = AVAudioSession.sharedInstance()
            try session.setCategory(.playback, mode: .default)
            try session.setActive(true)
            let newPlayer = try AVAudioPlayer(contentsOf: targetURL)
            newPlayer.delegate = self
            newPlayer.play()
            player = newPlayer
            playingURL = targetURL
        } catch {
            errorMessage = "参照音声を再生できませんでした: \(error.localizedDescription)"
            stopPlayback()
        }
    }

    func stopPlayback() {
        player?.stop()
        player = nil
        playingURL = nil
    }

    nonisolated func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) {
        Task { @MainActor [weak self] in
            self?.playingURL = nil
            self?.player = nil
        }
    }
}

struct IrodoriTTSSettingsView: View {
    @ObservedObject var speechModels: SpeechModelStore
    let onImportReferenceVoice: () -> Void

    @StateObject private var refIO = IrodoriReferenceVoiceIO()
    @State private var pendingDeleteReference: IrodoriReferenceItem?

    @AppStorage(IrodoriSynthesisConfig.voicePresetIDKey)
    private var voicePresetID = IrodoriSynthesisConfig.defaultVoicePresetID
    @AppStorage(IrodoriSynthesisConfig.voiceCaptionKey)
    private var voiceCaption = IrodoriSynthesisConfig.defaultVoiceCaption
    @AppStorage(IrodoriSynthesisConfig.voiceSeedKey)
    private var voiceSeed = IrodoriSynthesisConfig.defaultVoiceSeed
    @AppStorage(IrodoriSynthesisConfig.instructionsKey)
    private var instructions = IrodoriSynthesisConfig.defaultInstructions
    @AppStorage(IrodoriSynthesisConfig.stepsKey)
    private var steps = IrodoriSynthesisConfig.defaultSteps
    @AppStorage(IrodoriSynthesisConfig.useReferenceVoiceKey)
    private var useReferenceVoice = false
    @AppStorage(StandaloneAudio.playbackRateKey)
    private var playbackRate = StandaloneAudio.defaultPlaybackRate
    @AppStorage(SpeechTextPreprocessor.llmDirectionPromptEnabledKey)
    private var llmDirectionPromptEnabled = true

    private var stepsBadgeText: String {
        if steps == 0 { return "モデル標準（v5: 40 / PDD: 2〜4 / MF: 4〜8）" }
        if steps <= 8 { return "\(steps) ステップ（超高速）" }
        if steps <= 18 { return "\(steps) ステップ（バランス推奨）" }
        return "\(steps) ステップ（高品質・低速）"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Toggle("ゼロショット参照音声を使う（日本語声クローン）", isOn: $useReferenceVoice)
                .font(.subheadline)
                .disabled(!speechModels.hasIrodoriReferenceVoice)

            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 8) {
                    Button {
                        onImportReferenceVoice()
                    } label: {
                        Label("ファイル追加（WAV/M4A/MP4）", systemImage: "waveform.badge.plus")
                            .font(.caption.weight(.medium))
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .disabled(speechModels.isPreparing || (speechModels.installedIrodoriModels.isEmpty && speechModels.installedCoreMLModels.isEmpty) || refIO.isRecording)

                    Button(role: refIO.isRecording ? .destructive : nil) {
                        if refIO.isRecording {
                            if let url = refIO.stopRecording() {
                                Task { await speechModels.importIrodoriRecordedVoice(url) }
                            }
                        } else {
                            Task {
                                await refIO.startRecording { url in
                                    Task { await speechModels.importIrodoriRecordedVoice(url) }
                                }
                            }
                        }
                    } label: {
                        if refIO.isRecording {
                            Label(
                                String(format: "停止 (%.1fs)", refIO.elapsedSeconds),
                                systemImage: "stop.circle.fill"
                            )
                            .font(.caption.weight(.semibold))
                        } else {
                            Label("マイクで録音", systemImage: "mic.fill")
                                .font(.caption.weight(.medium))
                        }
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(refIO.isRecording ? .red : .accentColor)
                    .controlSize(.small)
                    .disabled(speechModels.isPreparing || (speechModels.installedIrodoriModels.isEmpty && speechModels.installedCoreMLModels.isEmpty))
                }

                if !speechModels.irodoriReferenceItems.isEmpty {
                    VStack(alignment: .leading, spacing: 6) {
                        HStack {
                            Text("保存済みの参照音声（\(speechModels.irodoriReferenceItems.count)件）")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.secondary)
                            Spacer()
                            if speechModels.synthesisEngine == .irodoriCoreML {
                                Text("キャッシュ: \(speechModels.cachedCoreMLSpeakerCount)/\(IrodoriCoreMLEngine.maxCachedSpeakers)話者")
                                    .font(.caption2.monospacedDigit())
                                    .foregroundStyle(.secondary)
                            }
                        }

                        ForEach(speechModels.irodoriReferenceItems) { item in
                            let isActive = (speechModels.activeIrodoriReferenceID == item.id)
                            let itemURL = IrodoriSpeechEngine.url(for: item)
                            let isItemPlaying = (refIO.playingURL == itemURL)
                            HStack(spacing: 8) {
                                Button {
                                    Task { await speechModels.selectIrodoriReference(item) }
                                } label: {
                                    HStack(spacing: 6) {
                                        Image(systemName: isActive ? "checkmark.circle.fill" : "circle")
                                            .foregroundStyle(isActive ? Color.accentColor : .secondary)
                                        VStack(alignment: .leading, spacing: 1) {
                                            Text(item.name)
                                                .font(.caption.weight(isActive ? .semibold : .regular))
                                                .foregroundStyle(.primary)
                                                .lineLimit(1)
                                            Text("\(item.sourceKind.label) · \(String(format: "%.1fs", item.durationSeconds))")
                                                .font(.caption2.monospacedDigit())
                                                .foregroundStyle(.secondary)
                                        }
                                    }
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                }
                                .buttonStyle(.plain)
                                .disabled(speechModels.isPreparing || refIO.isRecording)

                                Button {
                                    refIO.togglePlayback(url: itemURL)
                                } label: {
                                    Label(isItemPlaying ? "停止" : "試聴", systemImage: isItemPlaying ? "stop.fill" : "play.fill")
                                        .font(.caption.weight(.medium))
                                }
                                .buttonStyle(.bordered)
                                .controlSize(.small)
                                .disabled(speechModels.isPreparing || refIO.isRecording)

                                Menu {
                                    Button {
                                        Task { await speechModels.selectIrodoriReference(item) }
                                    } label: {
                                        Label("この音声を使う", systemImage: "checkmark.circle")
                                    }
                                    Button(role: .destructive) {
                                        pendingDeleteReference = item
                                    } label: {
                                        Label("削除", systemImage: "trash")
                                    }
                                } label: {
                                    Image(systemName: "ellipsis.circle")
                                        .font(.title3)
                                        .foregroundStyle(.secondary)
                                        .padding(.horizontal, 4)
                                }
                                .disabled(speechModels.isPreparing || refIO.isRecording)
                            }
                            .padding(.vertical, 5)
                            .padding(.horizontal, 8)
                            .background(
                                isActive ? Color.accentColor.opacity(0.08) : Color(.tertiarySystemFill).opacity(0.45),
                                in: RoundedRectangle(cornerRadius: 8)
                            )
                        }
                    }
                    .padding(.top, 2)
                    .confirmationDialog(
                        "参照音声を削除しますか？",
                        isPresented: Binding(
                            get: { pendingDeleteReference != nil },
                            set: { if !$0 { pendingDeleteReference = nil } }
                        ),
                        titleVisibility: .visible
                    ) {
                        if let target = pendingDeleteReference {
                            Button("「\(target.name)」を削除", role: .destructive) {
                                let targetURL = IrodoriSpeechEngine.url(for: target)
                                if refIO.playingURL == targetURL { refIO.stopPlayback() }
                                pendingDeleteReference = nil
                                Task { await speechModels.deleteIrodoriReference(target) }
                            }
                        }
                        Button("キャンセル", role: .cancel) {
                            pendingDeleteReference = nil
                        }
                    } message: {
                        Text("削除した参照音声は元に戻せません。")
                    }
                }

                if refIO.isRecording {
                    Text("最大 15 秒まで録音できます（自動停止）。静かな環境で 5〜10 秒ほど自然に話してください。")
                        .font(.caption2)
                        .foregroundStyle(.red)
                } else {
                    Text("WAV / M4A / MP3 のほか、MP4 / MOV 動画からも音声トラックを自動抽出して登録できます（先頭15秒）。")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }

                if let errorMessage = refIO.errorMessage {
                    Text(errorMessage)
                        .font(.caption2)
                        .foregroundStyle(.red)
                }
            }
            .onDisappear {
                refIO.stopPlayback()
                if refIO.isRecording {
                    refIO.cleanupRecording()
                }
            }

            if !useReferenceVoice || !speechModels.hasIrodoriReferenceVoice {
                VStack(alignment: .leading, spacing: 6) {
                    Picker("ボイス選択", selection: $voicePresetID) {
                        ForEach(IrodoriVoicePreset.all) { preset in
                            Text(preset.name).tag(preset.id)
                        }
                        Text("カスタム（自由記述）").tag("custom")
                    }
                    .pickerStyle(.menu)
                    .font(.subheadline)
                    .onChange(of: voicePresetID) { _, newValue in
                        if let preset = IrodoriVoicePreset.all.first(where: { $0.id == newValue }) {
                            voiceCaption = preset.caption
                            voiceSeed = preset.defaultSeed
                        }
                    }

                    Text("声質指定（Voice Caption）")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                    TextField("例: 明るくクリアな若い女性の声", text: $voiceCaption, axis: .vertical)
                        .textFieldStyle(.roundedBorder)
                        .font(.caption)
                        .lineLimit(1...3)
                        .onChange(of: voiceCaption) { _, newValue in
                            if let matched = IrodoriVoicePreset.all.first(where: { $0.caption == newValue }) {
                                if voicePresetID != matched.id { voicePresetID = matched.id }
                            } else if voicePresetID != "custom" {
                                voicePresetID = "custom"
                            }
                        }
                }

                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Label("声シード固定", systemImage: "lock.fill")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.secondary)
                        Spacer()
                        Text("#\(voiceSeed)")
                            .font(.caption.monospacedDigit().weight(.semibold))
                    }
                    HStack(spacing: 8) {
                        Button {
                            voiceSeed = Int.random(in: 1...9999)
                        } label: {
                            Label("別の声を探す（🎲）", systemImage: "dice")
                                .font(.caption)
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)

                        Stepper("", value: $voiceSeed, in: 1...999_999, step: 1)
                            .labelsHidden()
                    }
                    Text("シード値を固定することで、フレーズやターンが変わっても同じ話者音声を維持します。")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
            }

            VStack(alignment: .leading, spacing: 4) {
                Text("演技・話し方指定（Instructions・任意）")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                TextField("例: ゆっくり優しく親しみやすく", text: $instructions, axis: .vertical)
                    .textFieldStyle(.roundedBorder)
                    .font(.caption)
                    .lineLimit(1...2)
                Toggle("LLM に演技タグ規則を自動指示", isOn: $llmDirectionPromptEnabled)
                    .font(.caption)
                Text("ON にすると、会話時のシステムプロンプトへ Irodori-TTS v5 の演技タグ（ささやき・笑い・口調など）の規則を自動追加します。")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }

            VStack(alignment: .leading, spacing: 4) {
                HStack {
                    Text("再生速度")
                        .font(.caption.weight(.semibold))
                    Spacer()
                    Text(String(format: "%.2fx", playbackRate))
                        .font(.caption.monospacedDigit().weight(.semibold))
                    if abs(playbackRate - StandaloneAudio.defaultPlaybackRate) > 0.01 {
                        Button("1.0x") {
                            playbackRate = StandaloneAudio.defaultPlaybackRate
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.mini)
                    }
                }
                Slider(
                    value: $playbackRate,
                    in: StandaloneAudio.minPlaybackRate...StandaloneAudio.maxPlaybackRate,
                    step: 0.05
                )
                Text("音程（ピッチ）を維持したまま読み上げの再生速度を調整します。")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }

            if speechModels.synthesisEngine == .irodoriCoreML {
                VStack(alignment: .leading, spacing: 6) {
                    Toggle(
                        "Fast Decoder (24 kHz ANE) を使用（超高速・省メモリ）",
                        isOn: Binding(
                            get: { speechModels.useCoreMLFastDecoder && speechModels.isCoreMLFastDecoderInstalled },
                            set: { speechModels.setUseCoreMLFastDecoder($0) }
                        )
                    )
                    .font(.subheadline)
                    .disabled(speechModels.isPreparing || !speechModels.isCoreMLFastDecoderInstalled)

                    Toggle(
                        "高速常駐モード（省メモリ OFF・RTF最適化）",
                        isOn: Binding(
                            get: { !speechModels.coreMLCompactMemory },
                            set: { speechModels.setCoreMLCompactMemory(!$0) }
                        )
                    )
                    .font(.subheadline)
                    .disabled(speechModels.isPreparing)

                    if !speechModels.isCoreMLFastDecoderInstalled {
                        Text("モデル管理セクションから Fast Decoder（約 38 MB）を取得すると、合成時間 60〜100ms 級・省メモリ（約 440 MiB）で動作します。")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                    if let detail = speechModels.lastCoreMLMetricsDetail {
                        Text("直近の実測: \(detail.formatted)")
                            .font(.caption2.monospacedDigit())
                            .foregroundStyle(.green)
                        Text(detail.breakdownFormatted)
                            .font(.caption2.monospacedDigit())
                            .foregroundStyle(.secondary)
                    } else if let metrics = speechModels.lastCoreMLMetricsSummary {
                        Text("直近の実測: \(metrics)")
                            .font(.caption2.monospacedDigit())
                            .foregroundStyle(.green)
                    }
                }
            } else {
                VStack(alignment: .leading, spacing: 4) {
                    HStack {
                        Text("生成ステップ数")
                            .font(.caption.weight(.semibold))
                        Spacer()
                        Text(stepsBadgeText)
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                    Slider(
                        value: Binding(
                            get: { Double(steps) },
                            set: { newValue in
                                let rounded = Int(newValue.rounded())
                                steps = (rounded <= 2) ? 0 : rounded
                            }
                        ),
                        in: 0...40,
                        step: 2
                    )
                    Text("左端 (0) はモデル標準。数値を下げると高速化（12〜16 ステップで約 2 秒前後）し、上げると高音質になります。")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
            }
        }
        .padding(.vertical, 4)
    }
}

struct IrodoriCoreMLManagementView: View {
    @ObservedObject var speechModels: SpeechModelStore

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Corvelis/irodori-tts-coreml（ANE / Core ML 最適化）。DeNA PDD2 + Fast Decoder (24 kHz) で超高速（RTF < 0.01）・省メモリ（約 440 MiB）で日本語合成できます。")
                .font(.caption)
                .foregroundStyle(.secondary)

            ForEach(IrodoriV5ModelKind.allCases, id: \.rawValue) { kind in
                let isInstalled = speechModels.installedCoreMLModels.contains(kind)
                let isActive = (speechModels.synthesisEngine == .irodoriCoreML && speechModels.activeCoreMLModel == kind)
                let isLoaded = isActive && speechModels.isIrodoriCoreMLLoaded

                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 6) {
                        Text(IrodoriCoreMLEngine.displayName(for: kind))
                            .font(.subheadline.weight(.semibold))
                        Spacer(minLength: 4)
                        if isLoaded {
                            Text("ロード済")
                                .font(.caption2.weight(.semibold))
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background(Color.green.opacity(0.15), in: Capsule())
                                .foregroundStyle(.green)
                        } else if isInstalled {
                            Text("保存済")
                                .font(.caption2.weight(.semibold))
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background(Color.blue.opacity(0.15), in: Capsule())
                                .foregroundStyle(.blue)
                        } else if kind == .pdd2 {
                            Text("最速おすすめ")
                                .font(.caption2.weight(.semibold))
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background(Color.accentColor.opacity(0.15), in: Capsule())
                                .foregroundStyle(Color.accentColor)
                        }
                    }

                    Text("初回取得量: \(IrodoriCoreMLEngine.approximateDownloadSize(for: kind))")
                        .font(.caption2)
                        .foregroundStyle(.secondary)

                    HStack(spacing: 8) {
                        if isLoaded {
                            Button(role: .destructive) {
                                speechModels.unloadTTS()
                            } label: {
                                Label("メモリ解放", systemImage: "eject")
                                    .font(.caption)
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                            .disabled(speechModels.isPreparing)
                        } else if isInstalled {
                            Button {
                                Task { await speechModels.selectCoreMLModel(kind) }
                            } label: {
                                Label("事前ロードして使用", systemImage: "bolt.fill")
                                    .font(.caption.weight(.semibold))
                            }
                            .buttonStyle(.borderedProminent)
                            .controlSize(.small)
                            .disabled(speechModels.isPreparing)
                        } else {
                            let queueItem = CoreMLDownloadItem.model(kind)
                            let queueIndex = speechModels.coreMLDownloadQueue.firstIndex(of: queueItem)
                            let isDownloadingThis = (speechModels.activeCoreMLDownloadItem == queueItem)
                            if isDownloadingThis {
                                Label("ダウンロード中…", systemImage: "arrow.down.circle")
                                    .font(.caption.weight(.semibold))
                                    .foregroundStyle(.secondary)
                            } else if let queueIndex {
                                HStack(spacing: 6) {
                                    Text("待機中 #\(queueIndex + 1)")
                                        .font(.caption2.weight(.semibold))
                                        .foregroundStyle(.orange)
                                    Button("取消") {
                                        speechModels.removeFromCoreMLDownloadQueue(queueItem)
                                    }
                                    .buttonStyle(.bordered)
                                    .controlSize(.mini)
                                }
                            } else {
                                Button {
                                    speechModels.enqueueCoreMLDownload(queueItem)
                                } label: {
                                    Label(
                                        speechModels.isPreparing ? "キューに追加" : "ダウンロード",
                                        systemImage: speechModels.isPreparing ? "text.badge.plus" : "arrow.down.circle.fill"
                                    )
                                    .font(.caption.weight(.semibold))
                                }
                                .buttonStyle(.borderedProminent)
                                .controlSize(.small)
                            }
                        }

                        Spacer()

                        if isInstalled {
                            Button(role: .destructive) {
                                Task { await speechModels.deleteCoreMLModel(kind) }
                            } label: {
                                Image(systemName: "trash")
                                    .font(.caption)
                            }
                            .buttonStyle(.borderless)
                            .disabled(speechModels.isPreparing)
                        }
                    }
                }
                .padding(.vertical, 4)
            }

            Divider()

            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Text("Fast Decoder（24 kHz ANE・約 38 MB）")
                        .font(.subheadline.weight(.semibold))
                    Spacer()
                    if speechModels.isCoreMLFastDecoderInstalled {
                        Text("保存済")
                            .font(.caption2.weight(.semibold))
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(Color.green.opacity(0.15), in: Capsule())
                            .foregroundStyle(.green)
                    } else {
                        Text("高速化推奨")
                            .font(.caption2.weight(.semibold))
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(Color.orange.opacity(0.15), in: Capsule())
                            .foregroundStyle(.orange)
                    }
                }
                Text("PDD2 / Small MF の両方と組み合わせて、デコード時間とメモリを大幅に削減します。")
                    .font(.caption2)
                    .foregroundStyle(.secondary)

                HStack(spacing: 8) {
                    if speechModels.isCoreMLFastDecoderInstalled {
                        Toggle(
                            "有効にする",
                            isOn: Binding(
                                get: { speechModels.useCoreMLFastDecoder },
                                set: { speechModels.setUseCoreMLFastDecoder($0) }
                            )
                        )
                        .font(.caption)
                        .disabled(speechModels.isPreparing)

                        Button(role: .destructive) {
                            Task { await speechModels.deleteCoreMLFastDecoder() }
                        } label: {
                            Image(systemName: "trash")
                                .font(.caption)
                        }
                        .buttonStyle(.borderless)
                        .disabled(speechModels.isPreparing)
                    } else {
                        let decQueueItem = CoreMLDownloadItem.fastDecoder
                        let decQueueIdx = speechModels.coreMLDownloadQueue.firstIndex(of: decQueueItem)
                        let isDownloadingDec = (speechModels.activeCoreMLDownloadItem == decQueueItem)
                        if isDownloadingDec {
                            Label("ダウンロード中…", systemImage: "arrow.down.circle")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.secondary)
                        } else if let decQueueIdx {
                            HStack(spacing: 6) {
                                Text("待機中 #\(decQueueIdx + 1)")
                                    .font(.caption2.weight(.semibold))
                                    .foregroundStyle(.orange)
                                Button("取消") {
                                    speechModels.removeFromCoreMLDownloadQueue(decQueueItem)
                                }
                                .buttonStyle(.bordered)
                                .controlSize(.mini)
                            }
                        } else {
                            Button {
                                speechModels.enqueueCoreMLDownload(decQueueItem)
                            } label: {
                                Label(
                                    speechModels.isPreparing ? "キューに追加 (38 MB)" : "Fast Decoder を取得 (38 MB)",
                                    systemImage: speechModels.isPreparing ? "text.badge.plus" : "arrow.down.circle.fill"
                                )
                                .font(.caption.weight(.semibold))
                            }
                            .buttonStyle(.borderedProminent)
                            .tint(.orange)
                            .controlSize(.small)
                        }
                    }
                }
            }
            .padding(.vertical, 2)

            if let metrics = speechModels.lastCoreMLMetricsSummary {
                Text("直近の実測: \(metrics)")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.green)
            }
        }
        .padding(.vertical, 2)
    }
}
