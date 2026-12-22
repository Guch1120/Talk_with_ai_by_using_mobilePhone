import IrodoriTTSV5
import SwiftUI
import UniformTypeIdentifiers

struct ComponentBenchmarkView: View {
    enum Target: String, CaseIterable, Identifiable {
        case asr = "ASR単体"
        case llm = "LLM単体"
        case tts = "TTS単体"
        var id: String { rawValue }
    }

    struct LLMBenchmarkTurn: Identifiable {
        let id = UUID()
        let user: String
        let assistant: String
        let elapsedMs: Double
        let webSearchOutcome: WebSearchOutcome?
    }

    @ObservedObject var probe: AudioProbe
    @ObservedObject var speechModels: SpeechModelStore
    @State private var selectedTarget: Target = .llm
    @FocusState private var isInputFocused: Bool

    // ASR test state
    @State private var isRecordingASR = false
    @State private var isRunningASR = false
    @State private var asrResultText = ""
    @State private var asrElapsedMs: Double?
    @State private var asrAudioSeconds: Double?
    @State private var asrError: String?

    // LLM test state
    @State private var llmPrompt = "しりとりをしよう！私から言うね。「りんご」"
    @State private var llmIncludeSystemPrompt = true
    @State private var llmContinueConversation = true
    @State private var showLLMSettings = false
    @State private var isRunningLLM = false
    @State private var llmRunStatus = "LLMが応答を生成中..."
    @State private var isRecordingDirectAudio = false
    @State private var llmTurns: [LLMBenchmarkTurn] = []
    @State private var llmError: String?

    // TTS test state
    @AppStorage(SpeechEmotion.prosodyEnabledKey) private var ttsEmotionProsodyEnabled = true
    @State private var ttsTestMode: TTSBenchmarkPreset.Mode = .single
    @State private var ttsEditorController = DirectionTextEditorController(
        initialText: "こんにちは。今日はとてもいい天気ですね。"
    )
    @State private var ttsDialogueLines: [TTSBenchmarkPreset.DialogueLine] = [
        TTSBenchmarkPreset.DialogueLine(speakerName: "", text: "こんにちは。今日の調子はどう？"),
        TTSBenchmarkPreset.DialogueLine(speakerName: "", text: "ばっちりだよ！さっそく始めよう。"),
    ]
    @State private var isRunningTTS = false
    @State private var ttsSpokenText = ""
    @State private var ttsElapsedMs: Double?
    @State private var ttsWavBytes: Int?
    @State private var ttsWaveform: [Float] = []
    @State private var ttsLastWavData: Data?
    @State private var ttsError: String?
    @State private var importingIrodoriRefVoice = false
    @StateObject private var ttsPresetStore = TTSBenchmarkPresetStore()
    @State private var editingTTSPreset: TTSBenchmarkPreset?
    @State private var runningTTSPresetID: UUID?
    @State private var runningTTSPresetPhase: String = ""
    @State private var runningTTSPresetStartedAt: Date?
    @State private var ttsPresetResults: [UUID: TTSPresetRunResult] = [:]

    private let quickLLMPrompts: [(label: String, prompt: String)] = [
        ("今日の天気", "今日の東京の天気を教えて。"),
        ("最新ニュース", "今日の主要な日本のニュースを1つ教えて。"),
        ("しりとり", "しりとりをしよう！私から言うね。「りんご」"),
        ("自己紹介", "ロボットの会話AIとして、日本語で2文以内で自己紹介して。"),
        ("計算・論理", "りんごが3個、みかんが5個あります。りんごを1個食べたら果物は全部で何個？")
    ]

    var body: some View {
        Form {
            Section {
                Picker("テスト対象", selection: $selectedTarget) {
                    ForEach(Target.allCases) { target in
                        Text(target.rawValue).tag(target)
                    }
                }
                .pickerStyle(.segmented)
                .disabled(isAnyBusy)
            }

            switch selectedTarget {
            case .asr:
                asrSection
            case .llm:
                llmSection
            case .tts:
                ttsSection
            }
        }
        .navigationTitle("単体性能テスト")
        .keyboardDismissToolbar()
        .navigationBarTitleDisplayMode(.inline)
        .scrollDismissesKeyboard(.interactively)
        .toolbar {
            ToolbarItemGroup(placement: .keyboard) {
                Button("閉じる") {
                    isInputFocused = false
                }
                Spacer()
                if selectedTarget == .llm {
                    Button {
                        isInputFocused = false
                        Task { await runLLMTextTest() }
                    } label: {
                        Label("送信", systemImage: "paperplane.fill")
                            .font(.subheadline.weight(.semibold))
                    }
                    .disabled(
                        isAnyBusy
                            || probe.isRunning
                            || probe.isStandaloneBusy
                            || llmPrompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                    )
                }
            }
        }
        .onAppear { probe.refreshStorage() }
        .fileImporter(isPresented: $importingIrodoriRefVoice, allowedContentTypes: [.audio, .movie, .mpeg4Movie, .data]) { result in
            Task { await speechModels.importIrodoriReferenceVoice(result) }
        }
        .sheet(item: $editingTTSPreset) { preset in
            let speakers = Array(NSOrderedSet(array: speechModels.irodoriReferenceItems.map(\.name))) as? [String] ?? []
            TTSPresetEditorSheet(preset: preset, availableSpeakers: speakers) { saved in
                ttsPresetStore.upsert(saved)
            }
        }
    }

    private var isAnyBusy: Bool {
        isRecordingASR || isRunningASR || isRunningLLM || isRecordingDirectAudio || isRunningTTS
            || probe.isPreparingModel || speechModels.isPreparing
    }

    // MARK: - ASR Section

    @ViewBuilder
    private var asrSection: some View {
        Section("ASRモデルの選択・状態") {
            LabeledContent("現在", value: speechModels.activeASRDisplayName)
            LabeledContent("状態", value: speechModels.transcriptionModel == nil ? "標準" : (speechModels.isASRLoaded ? "ロード済" : "未ロード"))

            Menu {
                Button("iPhone標準（オンデバイス）") {
                    speechModels.useAppleRecognition()
                }
                if !speechModels.installedWhisperModels.isEmpty {
                    Divider()
                    ForEach(speechModels.installedWhisperModels) { model in
                        Button(model.displayName) {
                            Task { await speechModels.selectInstalledWhisper(model) }
                        }
                    }
                }
            } label: {
                Label("ASRモデルを切り替え", systemImage: "waveform")
            }
            .disabled(isAnyBusy)

            if speechModels.isASRLoaded {
                Button(role: .destructive) {
                    speechModels.unloadASR()
                } label: {
                    Label("ASRをメモリから解放", systemImage: "eject")
                }
                .disabled(isAnyBusy)
            }
        }

        Section("ASR単体テスト（LLM・TTSは動かさない）") {
            Button {
                Task { await toggleASRRecording() }
            } label: {
                HStack {
                    Image(systemName: isRecordingASR ? "stop.circle.fill" : "mic.fill")
                    Text(isRecordingASR ? "録音を終えて文字起こし" : "録音してASRだけテスト")
                        .font(.headline)
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 6)
            }
            .buttonStyle(.borderedProminent)
            .tint(isRecordingASR ? .red : .accentColor)
            .disabled(isRunningASR || probe.isRunning || probe.isStandaloneBusy)

            if isRunningASR {
                HStack(spacing: 10) {
                    ProgressView()
                    Text("文字起こし中...")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
            }

            if let asrError {
                Label(asrError, systemImage: "exclamationmark.triangle.fill")
                    .font(.footnote)
                    .foregroundStyle(.red)
            }

            if !asrResultText.isEmpty || asrElapsedMs != nil {
                VStack(alignment: .leading, spacing: 8) {
                    if let ms = asrElapsedMs {
                        HStack {
                            StatusBadge(text: String(format: "%.0f ms", ms), color: .blue)
                            if let sec = asrAudioSeconds {
                                StatusBadge(text: String(format: "音声 %.1f 秒", sec), color: .secondary)
                            }
                            StatusBadge(text: "\(asrResultText.count) 文字", color: .teal)
                        }
                    }
                    Text(asrResultText.isEmpty ? "（空の認識結果）" : asrResultText)
                        .font(.body)
                        .textSelection(.enabled)
                }
                .padding(.vertical, 4)
            }
        }
    }

    // MARK: - LLM Section

    @ViewBuilder
    private var llmSection: some View {
        Section("LLMモデル選択・推論設定") {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text(probe.activeLLMDisplayName)
                        .font(.subheadline.weight(.semibold))
                        .lineLimit(2)
                    if let arch = probe.loadedArchitecture {
                        Text(probe.loadedLLMSupportsAudio ? "\(arch) ・ 直接音声入力対応" : arch)
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                }
                Spacer()
                StatusBadge(
                    text: probe.isLLMLoaded ? "ロード済" : (probe.hasSelectedLLMFile ? "未ロード" : "未設定"),
                    color: probe.isLLMLoaded ? .green : (probe.hasSelectedLLMFile ? .blue : .orange)
                )
            }

            if !probe.installedModels.isEmpty {
                Menu {
                    ForEach(probe.installedModels) { model in
                        Button {
                            Task {
                                await probe.selectModel(model)
                                llmTurns.removeAll()
                            }
                        } label: {
                            HStack {
                                Text("\(model.name) (\(modelBytes(model.size)))")
                                if probe.loadedModelID == model.id {
                                    Image(systemName: "checkmark")
                                }
                            }
                        }
                    }
                } label: {
                    Label("保存済みLLMを選んでロード", systemImage: "cpu")
                }
                .disabled(isAnyBusy)
            } else {
                Text("保存済みGGUFがありません。「モデル」タブからダウンロードしてください。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            if !probe.installedProjectors.isEmpty {
                Menu {
                    Button("mmproj なし（テキストのみ）") {
                        Task { await probe.selectProjector(nil) }
                    }
                    Divider()
                    ForEach(probe.installedProjectors) { proj in
                        Button(proj.name) {
                            Task { await probe.selectProjector(proj) }
                        }
                    }
                } label: {
                    Label(
                        probe.activeProjectorID.map { "mmproj: \($0)" } ?? "音声プロジェクタ (mmproj) を選択",
                        systemImage: "waveform.badge.plus"
                    )
                }
                .disabled(isAnyBusy)
            }

            if probe.isLLMLoaded {
                Button(role: .destructive) {
                    Task { await probe.unloadModel() }
                } label: {
                    Label("LLMをメモリから解放", systemImage: "eject")
                }
                .disabled(isAnyBusy)
            }

            DisclosureGroup("思考・上限・サンプラー設定", isExpanded: $showLLMSettings) {
                LLMInferenceSettingsContent()
            }
            .font(.subheadline.weight(.medium))
        }

        Section("Web検索ツール（DuckDuckGo・APIキー不要）") {
            WebSearchSettingsContent(detectedDialect: probe.loadedToolDialect)
                .disabled(isAnyBusy)
        }

        if !llmTurns.isEmpty {
            Section {
                ForEach(llmTurns) { turn in
                    VStack(alignment: .leading, spacing: 8) {
                        VStack(alignment: .leading, spacing: 3) {
                            Text("あなた")
                                .font(.caption2.weight(.semibold))
                                .foregroundStyle(Color.accentColor)
                            Text(turn.user)
                                .font(.subheadline)
                                .textSelection(.enabled)
                        }
                        .padding(10)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(Color.accentColor.opacity(0.10), in: RoundedRectangle(cornerRadius: 10))

                        VStack(alignment: .leading, spacing: 6) {
                            HStack(spacing: 6) {
                                Text("LLM")
                                    .font(.caption2.weight(.semibold))
                                    .foregroundStyle(.secondary)
                                Spacer()
                                StatusBadge(text: String(format: "%.0f ms", turn.elapsedMs), color: .purple)
                                if turn.elapsedMs > 0 {
                                    let cps = Double(turn.assistant.count) / (turn.elapsedMs / 1000.0)
                                    StatusBadge(text: String(format: "%.1f 文字/秒", cps), color: .blue)
                                }
                            }
                            Text(turn.assistant)
                                .font(.body)
                                .textSelection(.enabled)

                            if let outcome = turn.webSearchOutcome {
                                WebSearchOutcomeCard(
                                    outcome: outcome,
                                    isBusy: isAnyBusy,
                                    onRetry: {
                                        Task { await retryTurnWithSearch(turn) }
                                    }
                                )
                            }
                        }
                        .padding(10)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(Color(.secondarySystemBackground), in: RoundedRectangle(cornerRadius: 10))
                    }
                    .padding(.vertical, 2)
                }

                Button(role: .destructive) {
                    llmTurns.removeAll()
                } label: {
                    Label("テスト会話履歴をクリア", systemImage: "trash")
                }
            } header: {
                Text("出力・会話ログ（このまま続けて返信できます）")
            }
        }

        Section("入力・送信（ASR・TTSは動かさない）") {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    ForEach(quickLLMPrompts, id: \.label) { item in
                        Button {
                            llmPrompt = item.prompt
                        } label: {
                            Text(item.label)
                                .font(.caption.weight(.medium))
                                .padding(.horizontal, 10)
                                .padding(.vertical, 5)
                                .background(Color(.secondarySystemFill), in: Capsule())
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.vertical, 2)
            }

            TextField(
                llmTurns.isEmpty ? "LLMへの入力テキスト" : "直前の応答に続けて返信を入力...",
                text: $llmPrompt,
                axis: .vertical
            )
            .focused($isInputFocused)
            .lineLimit(2...6)

            Toggle("直前の応答に続けて返信する（会話継続）", isOn: $llmContinueConversation)
            Toggle("キャラクター設定・システムプロンプトを含める", isOn: $llmIncludeSystemPrompt)

            Button {
                isInputFocused = false
                Task { await runLLMTextTest() }
            } label: {
                HStack {
                    Image(systemName: "paperplane.fill")
                    Text(llmTurns.isEmpty || !llmContinueConversation ? "テキストでLLM生成テスト" : "続けて返信する")
                        .font(.headline)
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 6)
            }
            .buttonStyle(.borderedProminent)
            .disabled(isAnyBusy || probe.isStandaloneBusy || llmPrompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)

            if probe.loadedLLMSupportsAudio || probe.activeProjectorID != nil {
                Button {
                    Task { await toggleDirectAudioTest() }
                } label: {
                    HStack {
                        Image(systemName: isRecordingDirectAudio ? "stop.circle.fill" : "waveform.circle.fill")
                        Text(isRecordingDirectAudio ? "録音を終えてLLMへ直接送信" : "音声を直接LLMへ入力テスト（mmproj）")
                            .font(.subheadline.weight(.semibold))
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 4)
                }
                .buttonStyle(.bordered)
                .tint(isRecordingDirectAudio ? .red : .purple)
                .disabled((isAnyBusy && !isRecordingDirectAudio) || probe.isRunning || probe.isStandaloneBusy)
            }

            if isRunningLLM {
                HStack(spacing: 10) {
                    ProgressView()
                    Text(llmRunStatus)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
            }

            if let llmError {
                Label(llmError, systemImage: "exclamationmark.triangle.fill")
                    .font(.footnote)
                    .foregroundStyle(.red)
            }
        }
    }

    // MARK: - TTS Section

    @ViewBuilder
    private var ttsSection: some View {
        Section("TTSモデルの選択・状態") {
            LabeledContent("現在", value: speechModels.activeTTSDisplayName)
            LabeledContent("状態", value: speechModels.synthesisEngine.isBuiltIn ? "標準" : (speechModels.isTTSLoaded ? "ロード済" : "未ロード"))

            Menu {
                ForEach(SynthesisEngine.allCases) { engine in
                    Button(engine.rawValue) {
                        Task { await speechModels.prepareSynthesis(engine) }
                    }
                    .disabled(
                        (engine == .pocketClone && !speechModels.hasClonedVoice)
                        || (engine == .irodoriV5 && speechModels.installedIrodoriModels.isEmpty)
                        || (engine == .irodoriCoreML && speechModels.installedCoreMLModels.isEmpty)
                    )
                }
            } label: {
                Label("TTSモデルを切り替え", systemImage: "speaker.wave.2")
            }
            .disabled(isAnyBusy)

            if speechModels.synthesisEngine == .irodoriCoreML, !speechModels.installedCoreMLModels.isEmpty {
                Menu {
                    ForEach(speechModels.installedCoreMLModels, id: \.rawValue) { kind in
                        Button {
                            Task { await speechModels.selectCoreMLModel(kind) }
                        } label: {
                            if speechModels.activeCoreMLModel == kind {
                                Label(IrodoriCoreMLEngine.displayName(for: kind), systemImage: "checkmark")
                            } else {
                                Text(IrodoriCoreMLEngine.displayName(for: kind))
                            }
                        }
                    }
                } label: {
                    Label("Irodori Core ML モデルを切り替え", systemImage: "bolt.circle")
                }
                .disabled(isAnyBusy)
            }

            if speechModels.synthesisEngine == .irodoriV5, !speechModels.installedIrodoriModels.isEmpty {
                Menu {
                    ForEach(speechModels.installedIrodoriModels) { model in
                        Button {
                            Task { await speechModels.selectIrodoriModel(model) }
                        } label: {
                            if speechModels.activeIrodoriModelID == model.id {
                                Label(model.name, systemImage: "checkmark")
                            } else {
                                Text(model.name)
                            }
                        }
                    }
                } label: {
                    Label("Irodori GGUFモデルを切り替え", systemImage: "cpu")
                }
                .disabled(isAnyBusy)
            }

            if speechModels.isTTSLoaded {
                Button(role: .destructive) {
                    speechModels.unloadTTS()
                } label: {
                    Label("TTSをメモリから解放", systemImage: "eject")
                }
                .disabled(isAnyBusy)
            }
        }

        if speechModels.synthesisEngine == .irodoriV5 || speechModels.synthesisEngine == .irodoriCoreML {
            Section(speechModels.synthesisEngine == .irodoriCoreML
                    ? "Irodori-TTS Core ML ボイス・高速設定（ここで試聴調整）"
                    : "Irodori-TTS v5 ボイス・速度設定（ここで試聴調整）") {
                IrodoriTTSSettingsView(speechModels: speechModels) {
                    importingIrodoriRefVoice = true
                }
            }
        }

        if speechModels.synthesisEngine == .irodoriCoreML || !speechModels.installedCoreMLModels.isEmpty {
            Section("TTS 比較プリセット（PDD2 / Small MF・掛け合い聴き比べ）") {
                ForEach(ttsPresetStore.presets) { preset in
                    let isRunningThis = (runningTTSPresetID == preset.id)
                    VStack(alignment: .leading, spacing: 6) {
                        HStack {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(preset.name)
                                    .font(.subheadline.weight(.semibold))
                                Text(preset.summaryBadge)
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                            }
                            Spacer()
                            Button {
                                Task { await runTTSPreset(preset) }
                            } label: {
                                if isRunningThis {
                                    ProgressView()
                                        .controlSize(.small)
                                } else {
                                    Label("再生", systemImage: "play.fill")
                                        .font(.caption.weight(.semibold))
                                }
                            }
                            .buttonStyle(.borderedProminent)
                            .controlSize(.small)
                            .disabled(isAnyBusy || probe.isStandaloneBusy || runningTTSPresetID != nil)

                            Menu {
                                Button {
                                    editingTTSPreset = preset
                                } label: {
                                    Label("編集", systemImage: "pencil")
                                }
                                Button(role: .destructive) {
                                    ttsPresetStore.delete(preset)
                                } label: {
                                    Label("削除", systemImage: "trash")
                                }
                            } label: {
                                Image(systemName: "ellipsis.circle")
                                    .font(.title3)
                                    .foregroundStyle(.secondary)
                                    .padding(.horizontal, 2)
                            }
                            .disabled(isAnyBusy || runningTTSPresetID != nil)
                        }

                        Text(preset.previewText)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(4)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.vertical, 2)

                        if isRunningThis, let startedAt = runningTTSPresetStartedAt {
                            TimelineView(.periodic(from: .now, by: 0.2)) { ctx in
                                let sec = max(0, ctx.date.timeIntervalSince(startedAt))
                                HStack(spacing: 6) {
                                    ProgressView().controlSize(.mini)
                                    Text("\(runningTTSPresetPhase)（経過 \(String(format: "%.1f", sec))秒）")
                                        .font(.caption2.monospacedDigit())
                                        .foregroundStyle(.blue)
                                }
                            }
                        }

                        if let runResult = ttsPresetResults[preset.id] {
                            TTSPresetBreakdownBar(result: runResult)
                            if let wav = runResult.wavData {
                                HStack {
                                    Spacer()
                                    AudioExportMenuButton(
                                        title: "音声を保存 (WAV/MP4)",
                                        suggestedName: "preset_\(preset.name)",
                                        wavProvider: { wav }
                                    )
                                    .buttonStyle(.bordered)
                                    .controlSize(.mini)
                                }
                            }
                        }
                    }
                    .padding(.vertical, 4)
                }

                HStack {
                    Button {
                        let slotIDs = IrodoriCoreMLEngine.loadSpeakerSlotIDs()
                        let slotNames = slotIDs.compactMap { id in
                            speechModels.irodoriReferenceItems.first(where: { $0.id.uuidString == id })?.name
                        }
                        let fallbackNames = speechModels.irodoriReferenceItems.map(\.name)
                        let s1 = slotNames.first ?? fallbackNames.first ?? ""
                        let s2 = (slotNames.count > 1 ? slotNames[1] : nil) ?? (fallbackNames.count > 1 ? fallbackNames[1] : s1)
                        editingTTSPreset = TTSBenchmarkPreset(
                            name: "新しい比較プリセット",
                            modelKind: "pdd2",
                            useFastDecoder: false,
                            useReferenceVoice: true,
                            mode: .single,
                            singleSpeakerName: s1,
                            singleText: "こんにちは。新しい比較プリセットのテストです。",
                            dialogueLines: [
                                TTSBenchmarkPreset.DialogueLine(speakerName: s1, text: "こんにちは。"),
                                TTSBenchmarkPreset.DialogueLine(speakerName: s2, text: "やあ、元気かい？"),
                            ]
                        )
                    } label: {
                        Label("プリセットを追加", systemImage: "plus.circle")
                            .font(.caption.weight(.medium))
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)

                    Spacer()

                    Button("初期値に戻す") {
                        ttsPresetStore.resetToDefaults()
                    }
                    .font(.caption)
                    .foregroundStyle(.secondary)
                }
            }
        }

        Section("TTS単体テスト（ASR・LLMは動かさない）") {
            Picker("入力モード", selection: $ttsTestMode) {
                ForEach(TTSBenchmarkPreset.Mode.allCases) { m in
                    Text(m.label).tag(m)
                }
            }
            .pickerStyle(.segmented)

            if ttsTestMode == .single {
                DirectionTextEditor(controller: ttsEditorController)
                    .frame(height: 112)
                    .overlay(
                        RoundedRectangle(cornerRadius: 8)
                            .stroke(Color(.separator).opacity(0.45), lineWidth: 0.75)
                    )

                if speechModels.synthesisEngine == .irodoriCoreML || speechModels.synthesisEngine == .irodoriV5 {
                    VStack(alignment: .leading, spacing: 6) {
                        HStack {
                            Text("演技ディレクション（Irodori v5 タグ）")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.secondary)
                            Spacer()
                            Text("選択範囲 / カーソル文に適用")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }

                        HStack(spacing: 8) {
                            Menu {
                                ForEach(IrodoriV5Markup.tones, id: \.value) { tone in
                                    Button(tone.title) {
                                        ttsEditorController.applyTone(tone.value)
                                    }
                                }
                            } label: {
                                Label("話し方を選ぶ", systemImage: "theatermasks")
                                    .font(.caption)
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)

                            Menu {
                                ForEach(IrodoriV5Markup.events, id: \.value) { event in
                                    Button(event.title) {
                                        ttsEditorController.insertEvent(event.value)
                                    }
                                }
                            } label: {
                                Label("息・笑い・間", systemImage: "wind")
                                    .font(.caption)
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)

                            Button(role: .destructive) {
                                ttsEditorController.clearTags()
                            } label: {
                                Label("クリア", systemImage: "xmark.circle")
                                    .font(.caption)
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                        }

                        ScrollView(.horizontal, showsIndicators: false) {
                            HStack(spacing: 6) {
                                irodoriScopeChip("ささやき", scope: .whisper)
                                irodoriScopeChip("優しく", scope: .soft)
                                irodoriScopeChip("ゆっくり", scope: .slow)
                                irodoriScopeChip("早口", scope: .fast)
                                irodoriScopeChip("力強く", scope: .forceful)
                                irodoriScopeChip("強調", scope: .emphasis)
                            }
                        }

                        Text("音質重視で強い演技タグを使う場合は、Fast Decoder を OFF（標準 48 kHz）または Small MF を試すと自然になります。")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                    .padding(.vertical, 2)
                }
            } else {
                let speakers = Array(NSOrderedSet(array: speechModels.irodoriReferenceItems.map(\.name))) as? [String] ?? []
                VStack(alignment: .leading, spacing: 8) {
                    ForEach($ttsDialogueLines) { $line in
                        VStack(alignment: .leading, spacing: 4) {
                            HStack {
                                Picker("話者", selection: $line.speakerName) {
                                    Text("現在の選択話者").tag("")
                                    ForEach(speakers, id: \.self) { sp in
                                        Text(sp).tag(sp)
                                    }
                                }
                                .labelsHidden()
                                .pickerStyle(.menu)
                                Spacer()
                                if ttsDialogueLines.count > 1 {
                                    Button(role: .destructive) {
                                        let id = line.id
                                        ttsDialogueLines.removeAll { $0.id == id }
                                    } label: {
                                        Image(systemName: "trash")
                                            .font(.caption)
                                    }
                                    .buttonStyle(.borderless)
                                }
                            }
                            FastInlineTextView(
                                text: $line.text,
                                placeholder: "セリフを入力（演技タグ可）"
                            )
                            .frame(height: 76)
                        }
                        .padding(.vertical, 2)
                    }

                    HStack(spacing: 8) {
                        Button {
                            let nextSpeaker = speakers.isEmpty
                                ? ""
                                : speakers[ttsDialogueLines.count % speakers.count]
                            ttsDialogueLines.append(
                                TTSBenchmarkPreset.DialogueLine(speakerName: nextSpeaker, text: "")
                            )
                        } label: {
                            Label("セリフを追加", systemImage: "plus.circle")
                                .font(.caption.weight(.medium))
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)

                        Spacer()

                        Button {
                            editingTTSPreset = TTSBenchmarkPreset(
                                name: "カスタム掛け合い",
                                modelKind: speechModels.activeCoreMLModel.rawValue,
                                useFastDecoder: speechModels.useCoreMLFastDecoder,
                                useReferenceVoice: true,
                                mode: .dialogue,
                                singleSpeakerName: "",
                                singleText: "",
                                dialogueLines: ttsDialogueLines
                            )
                        } label: {
                            Label("プリセットに保存", systemImage: "square.and.arrow.down")
                                .font(.caption)
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                    }
                }
                .padding(.vertical, 2)
            }

            Toggle("TTS 感情連動（声の高さ・速度調整）", isOn: $ttsEmotionProsodyEnabled)
            Text("顔文字や感情注釈は常に除去されます。ON/OFF を切り替えて聞き比べられます。")
                .font(.caption)
                .foregroundStyle(.secondary)

            Button {
                Task { await runTTSTest() }
            } label: {
                HStack {
                    Image(systemName: "speaker.wave.2.fill")
                    Text("TTSで合成して再生")
                        .font(.headline)
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 6)
            }
            .buttonStyle(.borderedProminent)
            .disabled(isAnyBusy || probe.isStandaloneBusy)

            if isRunningTTS {
                HStack(spacing: 10) {
                    ProgressView()
                    Text("音声を合成・再生中...")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
            }

            if let ttsError {
                Label(ttsError, systemImage: "exclamationmark.triangle.fill")
                    .font(.footnote)
                    .foregroundStyle(.red)
            }

            if !ttsSpokenText.isEmpty || ttsElapsedMs != nil {
                VStack(alignment: .leading, spacing: 8) {
                    if let ms = ttsElapsedMs {
                        HStack {
                            StatusBadge(text: String(format: "合成 %.0f ms", ms), color: .green)
                            if let bytes = ttsWavBytes {
                                StatusBadge(text: modelBytes(Int64(bytes)), color: .secondary)
                            }
                            Spacer()
                            if let wav = ttsLastWavData {
                                AudioExportMenuButton(
                                    title: "保存 (WAV/MP4)",
                                    suggestedName: ttsTestMode == .dialogue ? "tts_dialogue" : "tts_single",
                                    wavProvider: { wav }
                                )
                                .buttonStyle(.bordered)
                                .controlSize(.mini)
                            }
                        }
                    }
                    if !ttsWaveform.isEmpty {
                        TTSMiniWaveformView(bars: ttsWaveform)
                    }
                    Text("読み上げ前処理後:")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                    Text(ttsSpokenText)
                        .font(.subheadline)
                        .textSelection(.enabled)
                }
                .padding(.vertical, 4)
            }
        }
    }

    // MARK: - Actions

    private func toggleASRRecording() async {
        asrError = nil
        if isRecordingASR {
            isRecordingASR = false
            isRunningASR = true
            defer { isRunningASR = false }
            do {
                let pcm = try probe.stopBenchmarkRecording()
                asrAudioSeconds = Double(pcm.count) / 32_000.0
                let result = try await probe.runASRBenchmark(pcm: pcm)
                asrResultText = result.text
                asrElapsedMs = result.elapsedMs
            } catch {
                asrError = error.localizedDescription
            }
        } else {
            do {
                try await probe.startBenchmarkRecording()
                isRecordingASR = true
            } catch {
                asrError = error.localizedDescription
            }
        }
    }

    private func runLLMTextTest() async {
        let sentText = llmPrompt.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !sentText.isEmpty else { return }
        isInputFocused = false
        llmPrompt = ""
        llmError = nil
        llmRunStatus = "LLMが応答を生成中..."
        isRunningLLM = true
        defer { isRunningLLM = false }
        let contextHistory: [ConversationTurn] = llmContinueConversation
            ? llmTurns.suffix(6).map { ConversationTurn(user: $0.user, assistant: $0.assistant) }
            : []
        do {
            let result = try await probe.runLLMBenchmark(
                prompt: sentText,
                includeSystemPrompt: llmIncludeSystemPrompt,
                history: contextHistory,
                onStatus: { message in
                    Task { @MainActor in llmRunStatus = message }
                }
            )
            if !llmContinueConversation {
                llmTurns.removeAll()
            }
            llmTurns.append(
                LLMBenchmarkTurn(
                    user: sentText,
                    assistant: result.reply,
                    elapsedMs: result.elapsedMs,
                    webSearchOutcome: result.webSearchOutcome
                )
            )
        } catch {
            llmPrompt = sentText
            llmError = error.localizedDescription
        }
    }

    private func retryTurnWithSearch(_ turn: LLMBenchmarkTurn) async {
        guard !isAnyBusy else { return }
        llmError = nil
        llmRunStatus = "DuckDuckGo で再検索中..."
        isRunningLLM = true
        defer { isRunningLLM = false }
        let turnIndex = llmTurns.firstIndex(where: { $0.id == turn.id })
        let priorTurns = turnIndex.map { Array(llmTurns.prefix($0)) } ?? []
        let contextHistory: [ConversationTurn] = llmContinueConversation
            ? priorTurns.suffix(6).map { ConversationTurn(user: $0.user, assistant: $0.assistant) }
            : []
        do {
            let result = try await probe.runLLMBenchmark(
                prompt: turn.user,
                includeSystemPrompt: llmIncludeSystemPrompt,
                history: contextHistory,
                forceSearch: true,
                overrideQuery: turn.webSearchOutcome?.query,
                onStatus: { message in
                    Task { @MainActor in llmRunStatus = message }
                }
            )
            let updated = LLMBenchmarkTurn(
                user: turn.user,
                assistant: result.reply,
                elapsedMs: result.elapsedMs,
                webSearchOutcome: result.webSearchOutcome
            )
            if let idx = turnIndex, idx < llmTurns.count {
                llmTurns[idx] = updated
            } else {
                llmTurns.append(updated)
            }
        } catch {
            llmError = error.localizedDescription
        }
    }

    private func toggleDirectAudioTest() async {
        llmError = nil
        if isRecordingDirectAudio {
            isRecordingDirectAudio = false
            llmRunStatus = "LLMが音声から応答を生成中..."
            isRunningLLM = true
            defer { isRunningLLM = false }
            let contextHistory: [ConversationTurn] = llmContinueConversation
                ? llmTurns.suffix(6).map { ConversationTurn(user: $0.user, assistant: $0.assistant) }
                : []
            do {
                let pcm = try probe.stopBenchmarkRecording()
                let seconds = Double(pcm.count) / 32_000.0
                let result = try await probe.runLLMDirectAudioBenchmark(pcm: pcm, history: contextHistory)
                if !llmContinueConversation {
                    llmTurns.removeAll()
                }
                let userLabel = String(format: "（直接音声入力・%.1f秒）", seconds)
                llmTurns.append(
                    LLMBenchmarkTurn(
                        user: userLabel,
                        assistant: result.reply,
                        elapsedMs: result.elapsedMs,
                        webSearchOutcome: nil
                    )
                )
            } catch {
                llmError = error.localizedDescription
            }
        } else {
            do {
                try await probe.startBenchmarkRecording()
                isRecordingDirectAudio = true
            } catch {
                llmError = error.localizedDescription
            }
        }
    }

    private func irodoriScopeChip(_ title: String, scope: IrodoriV5Scope) -> some View {
        Button {
            ttsEditorController.toggleScope(scope)
        } label: {
            Text(title)
                .font(.caption2.weight(.medium))
        }
        .buttonStyle(.bordered)
        .controlSize(.mini)
    }

    private func runTTSPreset(_ preset: TTSBenchmarkPreset) async {
        ttsError = nil
        runningTTSPresetID = preset.id
        runningTTSPresetPhase = "準備中…"
        runningTTSPresetStartedAt = Date()
        isRunningTTS = true
        defer {
            runningTTSPresetID = nil
            runningTTSPresetPhase = ""
            runningTTSPresetStartedAt = nil
            isRunningTTS = false
        }
        do {
            let result = try await probe.runTTSPreset(preset) { phase in
                runningTTSPresetPhase = phase
            }
            ttsPresetResults[preset.id] = result
            ttsSpokenText = result.spokenText
            ttsElapsedMs = result.synthMs
            ttsWaveform = result.waveform
            ttsLastWavData = result.wavData
            ttsWavBytes = result.wavData?.count
        } catch {
            ttsError = error.localizedDescription
        }
    }

    private func runTTSTest() async {
        ttsEditorController.dismissKeyboard()
        ttsError = nil
        isRunningTTS = true
        defer { isRunningTTS = false }
        do {
            if ttsTestMode == .dialogue {
                let result = try await probe.runTTSDialogueBenchmark(lines: ttsDialogueLines, playAudio: true)
                ttsSpokenText = result.summaryText
                ttsElapsedMs = result.elapsedMs
                ttsWavBytes = result.wavBytes
                ttsWaveform = result.waveform
                ttsLastWavData = result.wavData
            } else {
                let text = ttsEditorController.currentText.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !text.isEmpty else {
                    ttsError = "読み上げるテキストを入力してください"
                    return
                }
                let result = try await probe.runTTSBenchmark(text: text, playAudio: true)
                ttsSpokenText = result.spokenText
                ttsElapsedMs = result.elapsedMs
                ttsWavBytes = result.wavBytes
                ttsWaveform = result.waveform
                ttsLastWavData = result.wavData
            }
        } catch {
            ttsError = error.localizedDescription
        }
    }
}
