import Speech
import SwiftUI
import UIKit
import UniformTypeIdentifiers

struct MainTabs: View {
    @ObservedObject var probe: AudioProbe
    @ObservedObject var speechModels: SpeechModelStore
    @ObservedObject var fullDuplex: FullDuplexStore
    @Environment(\.scenePhase) private var scenePhase
    @AppStorage("conversation.language") private var language = "ja"
    @AppStorage("llm.kvCacheQuantized") private var kvCacheQuantized = true
    @AppStorage("memory.managementMode") private var memoryModeRaw = MemoryManagementMode.fastResponse.rawValue
    @AppStorage(SpeechEmotion.prosodyEnabledKey) private var ttsEmotionProsodyEnabled = true
    @AppStorage("conversation.fillerEnabled") private var fillerEnabled = true

    /// `--show-robot` opens the robot tab, for screenshots over USB.
    @State private var tab = ProcessInfo.processInfo.arguments.contains("--show-robot") ? 2 : 0

    private var memoryMode: MemoryManagementMode {
        MemoryManagementMode.resolve(memoryModeRaw)
    }

    private var activeLoadingOverlay: (title: String, detail: String?, progress: Double?, estimatedSeconds: Double?, startedAt: Date?)? {
        if let title = probe.loadingOverlayTitle {
            return (title, probe.loadingOverlayDetail, nil, probe.loadingOverlayEstimatedSeconds, probe.loadingOverlayStartedAt)
        }
        if let title = speechModels.loadingOverlayTitle {
            return (title, speechModels.loadingOverlayDetail, speechModels.loadingOverlayProgress, speechModels.loadingOverlayEstimatedSeconds, speechModels.loadingOverlayStartedAt)
        }
        if fullDuplex.conversation.status == .loading {
            return ("Haru-4B をロード中", fullDuplex.installedLabel ?? fullDuplex.selectedEngine.label, nil, 15.0, nil)
        }
        return nil
    }

    var body: some View {
        TabView(selection: $tab) {
            NavigationStack {
                ConversationTab(probe: probe, speechModels: speechModels, fullDuplex: fullDuplex)
            }
            .tabItem { Label("会話", systemImage: "bubble.left.and.text.bubble.right") }
            .tag(0)

            NavigationStack {
                ModelsTab(probe: probe, speechModels: speechModels, fullDuplex: fullDuplex)
            }
            .tabItem { Label("モデル", systemImage: "cpu") }
            .tag(1)

            NavigationStack {
                RobotView(probe: probe)
            }
            .tabItem { Label("ロボット", systemImage: "house") }
            .tag(2)

            NavigationStack {
                ConnectionTab(probe: probe, speechModels: speechModels)
            }
            .tabItem { Label("接続", systemImage: "cable.connector") }
            .tag(3)

            NavigationStack {
                Form {
                    SpeechPermissionSection(probe: probe)

                    Section("会話・キャラクター") {
                        Picker("会話言語", selection: $language) {
                            Text("日本語").tag("ja")
                            Text("英語").tag("en")
                        }
                        NavigationLink {
                            CharacterSettingsView(onRunDreaming: {
                                await probe.runDreamingNow(reason: "設定画面から手動実行")
                            })
                        } label: {
                            Label("キャラクター設定", systemImage: "person.text.rectangle")
                        }
                        Toggle("TTS 感情連動（声の高さ・速度調整）", isOn: $ttsEmotionProsodyEnabled)
                        Text("顔文字・絵文字・感情注釈は常に読み上げテキストから除外されます。OFF にすると声の高さ・話速の感情変化だけを無効化できます（iPhone標準・Kokoro・PocketTTS 対応）。")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Toggle("思考・検索中の短い相槌（フィラー）", isOn: $fillerEnabled)
                        Text("Web検索や思考モードが動いたときに「少し調べてみますね」等の短い相槌を先に出して無音の間を減らします。")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }

                    Section("AI・推論・Web検索") {
                        NavigationLink {
                            Form {
                                Section("LLM 推論・コンテキスト・サンプラー設定") {
                                    LLMInferenceSettingsContent(includeThinkingToggle: true)
                                }
                            }
                            .navigationTitle("LLM 推論設定")
                            .navigationBarTitleDisplayMode(.inline)
                        } label: {
                            HStack {
                                Label("LLM 推論・コンテキスト・サンプラー", systemImage: "slider.horizontal.3")
                                Spacer()
                                Text("ctx \(LLMGenerationSettings.load().contextSizeTokens)")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        }

                        NavigationLink {
                            Form {
                                Section("Web検索ツール（DuckDuckGo・APIキー不要）") {
                                    WebSearchSettingsContent(detectedDialect: probe.loadedToolDialect)
                                }
                            }
                            .navigationTitle("Web検索ツール")
                            .navigationBarTitleDisplayMode(.inline)
                        } label: {
                            HStack {
                                Label("Web検索ツール（DuckDuckGo）", systemImage: "globe")
                                Spacer()
                                Text(WebSearchSettings.load().mode.shortLabel)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }

                    Section("メモリ・パフォーマンス") {
                        CombinedMemoryBarView(
                            asrBytes: probe.estimatedASRBytes,
                            llmBytes: probe.estimatedLLMBytes,
                            ttsBytes: probe.estimatedTTSBytes,
                            snapshot: DeviceMemorySnapshot.capture(),
                            isSequentialOffload: probe.shouldOffloadBetweenStages
                        )

                        Picker("実行モード", selection: $memoryModeRaw) {
                            ForEach(MemoryManagementMode.allCases) { mode in
                                Text(mode.label).tag(mode.rawValue)
                            }
                        }
                        .pickerStyle(.segmented)
                        Text(memoryMode.description)
                            .font(.caption)
                            .foregroundStyle(.secondary)

                        Toggle("KVキャッシュ Q8_0 量子化", isOn: $kvCacheQuantized)
                        Text("Metal Flash Attention と組み合わせて KV キャッシュのメモリ消費を約半分に抑えます（次回のLLMロードから反映）。")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }

                    Section("テスト・端末情報") {
                        NavigationLink {
                            ComponentBenchmarkView(probe: probe, speechModels: speechModels)
                        } label: {
                            Label("ASR / LLM / TTS 単体性能テスト", systemImage: "gauge.with.dots.needle.67percent")
                        }

                        let mem = DeviceMemorySnapshot.capture()
                        LabeledContent("物理メモリ", value: modelBytes(mem.physicalMemory))
                        LabeledContent("アプリ実使用メモリ", value: modelBytes(mem.appFootprint))
                        if mem.availableBudget > 0 {
                            LabeledContent("残り利用可能メモリ", value: modelBytes(mem.availableBudget))
                        }
                        LabeledContent("空きストレージ", value: probe.freeStorage.map(modelBytes) ?? "取得できません")
                    }
                }
                .navigationTitle("設定")
            }
            .tabItem { Label("設定", systemImage: "gearshape") }
            .tag(4)
        }
        .onChange(of: scenePhase, initial: true) { _, phase in
            guard phase == .active else { return }
            probe.refreshSpeechAuthorization()
            probe.refreshStorage()
        }
        .overlay {
            if let loading = activeLoadingOverlay {
                ModelLoadingOverlay(
                    title: loading.title,
                    detail: loading.detail,
                    progress: loading.progress,
                    estimatedSeconds: loading.estimatedSeconds,
                    startedAt: loading.startedAt
                )
                .transition(.opacity)
            }
        }
        .animation(.easeInOut(duration: 0.2), value: activeLoadingOverlay?.title)
    }
}

struct LLMInferenceSettingsContent: View {
    var includeThinkingToggle: Bool = true
    @AppStorage(LLMGenerationSettings.autoContextSizeKey) private var autoContextSize = true
    @AppStorage(LLMGenerationSettings.contextSizeTokensKey) private var contextSizeTokens = LLMGenerationSettings.defaultContextSizeTokens
    @AppStorage(LLMGenerationSettings.thinkingEnabledKey) private var thinkingEnabled = false
    @AppStorage(LLMGenerationSettings.thinkingBudgetTokensKey) private var thinkingBudgetTokens = LLMGenerationSettings.defaultThinkingBudgetTokens
    @AppStorage(LLMGenerationSettings.maxResponseTokensKey) private var maxResponseTokens = LLMGenerationSettings.defaultMaxResponseTokens
    @AppStorage(LLMGenerationSettings.temperatureKey) private var temperature = LLMSamplingPreset.natural.values.temperature
    @AppStorage(LLMGenerationSettings.topPKey) private var topP = LLMSamplingPreset.natural.values.topP
    @AppStorage(LLMGenerationSettings.topKKey) private var topK = LLMSamplingPreset.natural.values.topK
    @AppStorage(LLMGenerationSettings.minPKey) private var minP = LLMSamplingPreset.natural.values.minP
    @AppStorage(LLMGenerationSettings.repeatPenaltyKey) private var repeatPenalty = LLMSamplingPreset.natural.values.repeatPenalty
    @State private var showSamplerDetails = false

    private var effectiveContextSize: Int {
        autoContextSize ? LLMGenerationSettings.recommendedContextSize() : contextSizeTokens
    }

    private var currentSettings: LLMGenerationSettings {
        LLMGenerationSettings(
            autoContextSize: autoContextSize,
            contextSizeTokens: effectiveContextSize,
            thinkingEnabled: thinkingEnabled,
            thinkingBudgetTokens: thinkingBudgetTokens,
            maxResponseTokens: maxResponseTokens,
            temperature: temperature,
            topP: topP,
            topK: topK,
            minP: minP,
            repeatPenalty: repeatPenalty
        )
    }

    private func apply(_ preset: LLMSamplingPreset) {
        let v = preset.values
        temperature = v.temperature
        topP = v.topP
        topK = v.topK
        minP = v.minP
        repeatPenalty = v.repeatPenalty
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            VStack(alignment: .leading, spacing: 6) {
                Toggle("コンテキスト長を端末・空きメモリで自動調整", isOn: $autoContextSize)
                    .font(.subheadline)

                HStack {
                    Text("コンテキストサイズ (n_ctx)")
                        .font(.subheadline)
                    Spacer()
                    Text(autoContextSize ? "自動（現在目安 \(effectiveContextSize)）" : "\(contextSizeTokens) トークン")
                        .font(.caption.weight(.semibold).monospacedDigit())
                        .foregroundStyle(autoContextSize ? .teal : .secondary)
                }

                if !autoContextSize {
                    Picker("コンテキストサイズ", selection: $contextSizeTokens) {
                        ForEach(LLMGenerationSettings.contextSizeOptions, id: \.self) { size in
                            Text("\(size)").tag(size)
                        }
                    }
                    .pickerStyle(.segmented)
                }

                Text("自動ONでは端末RAMと空きメモリに応じて 2048〜8192 を自動選択し、Web検索時も入力と出力のトークン枠を動的に配分します（次回LLMロード時に反映）。")
                    .font(.caption)
                    .foregroundStyle(.secondary)

                let snapshot = DeviceMemorySnapshot.capture()
                let kvQuantized = UserDefaults.standard.object(forKey: "llm.kvCacheQuantized") as? Bool ?? true
                let estimatedKV = ModelMemoryEstimator.kvCacheBytes(contextSize: contextSizeTokens, kvQuantized: kvQuantized)
                let isLowRAMDevice = snapshot.physicalMemory <= 4_600_000_000
                if (isLowRAMDevice && contextSizeTokens >= 4096)
                    || (snapshot.availableBudget > 0 && estimatedKV + 320 * 1_048_576 > snapshot.availableBudget) {
                    Label(
                        "現在の端末メモリに対して \(contextSizeTokens) は大きめです（KV目安 \(modelBytes(estimatedKV))）。ロード時に空きが足りない場合は 2048/1024 へ自動で安全調整されます。",
                        systemImage: "exclamationmark.triangle.fill"
                    )
                    .font(.caption)
                    .foregroundStyle(.orange)
                }
            }

            ContextAllocationBarView(
                budget: ConversationBudgetEstimate.estimate(
                    systemPrompt: UserDefaults.standard.string(forKey: "character.systemPrompt") ?? "",
                    history: [],
                    settings: currentSettings
                ),
                compact: true
            )

            if includeThinkingToggle {
                Toggle("思考モード（Thinking）", isOn: $thinkingEnabled)
                Text(
                    thinkingEnabled
                        ? "Qwen3 などの思考対応モデルで <think> 推論を有効にします。しりとり等のルール理解が上がりますが、応答が数秒長くなります。"
                        : "思考ブロックをスキップして高速に応答します。しりとり等で頭を使わせたいときは ON にしてください。"
                )
                .font(.caption)
                .foregroundStyle(.secondary)
            }

            if thinkingEnabled {
                Stepper(value: $thinkingBudgetTokens, in: 128...2048, step: 64) {
                    HStack {
                        Text("思考トークン上限")
                            .font(.subheadline)
                        Spacer()
                        Text("+\(thinkingBudgetTokens)")
                            .font(.subheadline.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                }
                Text("思考モード ON 時に <think> ブロックへ追加確保するトークン枠です（標準 +384）。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Stepper(value: $maxResponseTokens, in: 64...2048, step: 32) {
                HStack {
                    Text("応答上限トークン")
                        .font(.subheadline)
                    Spacer()
                    Text("\(maxResponseTokens)")
                        .font(.subheadline.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
            }
            Text("1回の返答で生成する最大トークン数（標準 192）。長くすると詳しい回答になりますが、コンテキスト枠と読み上げ時間も増えます。")
                .font(.caption)
                .foregroundStyle(.secondary)

            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Text("サンプラー方式")
                        .font(.subheadline)
                    Spacer()
                    Text(currentSettings.matchedPreset?.label ?? "カスタム")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                }

                HStack(spacing: 6) {
                    ForEach(LLMSamplingPreset.allCases) { preset in
                        let isSelected = currentSettings.matchedPreset == preset
                        Button {
                            apply(preset)
                        } label: {
                            Text(preset.label.replacingOccurrences(of: "（推奨）", with: ""))
                                .font(.caption2.weight(.semibold))
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 6)
                        }
                        .buttonStyle(.bordered)
                        .tint(isSelected ? .accentColor : .secondary)
                    }
                }

                Text(currentSettings.matchedPreset?.summary ?? "詳細パラメータをカスタム調整中です。次の応答から即座に反映されます。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            DisclosureGroup("サンプラー詳細パラメータ", isExpanded: $showSamplerDetails) {
                VStack(alignment: .leading, spacing: 12) {
                    sliderRow(
                        title: "Temperature（温度）",
                        valueText: temperature <= 0.001 ? "0.00 (Greedy)" : String(format: "%.2f", temperature),
                        value: $temperature,
                        range: 0.0...1.5,
                        step: 0.05
                    )
                    sliderRow(
                        title: "Top-P",
                        valueText: String(format: "%.2f", topP),
                        value: $topP,
                        range: 0.1...1.0,
                        step: 0.05
                    )
                    VStack(alignment: .leading, spacing: 4) {
                        HStack {
                            Text("Top-K")
                                .font(.caption.weight(.medium))
                            Spacer()
                            Text(topK == 0 ? "無効 (0)" : "\(topK)")
                                .font(.caption.monospacedDigit())
                                .foregroundStyle(.secondary)
                        }
                        Slider(
                            value: Binding(
                                get: { Double(topK) },
                                set: { topK = Int($0.rounded()) }
                            ),
                            in: 0...100,
                            step: 5
                        )
                    }
                    sliderRow(
                        title: "Min-P",
                        valueText: String(format: "%.2f", minP),
                        value: $minP,
                        range: 0.0...0.5,
                        step: 0.01
                    )
                    sliderRow(
                        title: "Repeat Penalty（繰り返し抑制）",
                        valueText: String(format: "%.2f", repeatPenalty),
                        value: $repeatPenalty,
                        range: 1.0...1.5,
                        step: 0.02
                    )

                    Button {
                        apply(.natural)
                        maxResponseTokens = LLMGenerationSettings.defaultMaxResponseTokens
                        thinkingBudgetTokens = LLMGenerationSettings.defaultThinkingBudgetTokens
                        thinkingEnabled = false
                    } label: {
                        Label("推奨設定にリセット", systemImage: "arrow.counterclockwise")
                            .font(.caption.weight(.medium))
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }
                .padding(.vertical, 4)
            }
            .font(.subheadline)
        }
        .padding(.vertical, 2)
    }

    private func sliderRow(
        title: String,
        valueText: String,
        value: Binding<Double>,
        range: ClosedRange<Double>,
        step: Double
    ) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(title)
                    .font(.caption.weight(.medium))
                Spacer()
                Text(valueText)
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
            }
            Slider(value: value, in: range, step: step)
        }
    }
}

struct WebSearchSettingsContent: View {
    var detectedDialect: ToolCallDialect?
    @AppStorage(WebSearchSettings.modeKey) private var modeRaw = WebSearchMode.auto.rawValue
    @AppStorage(WebSearchSettings.strategyKey) private var strategyRaw = WebSearchJudgeStrategy.nativeToolFirst.rawValue
    @AppStorage(WebSearchSettings.maxResultsKey) private var maxResults = WebSearchSettings.defaultMaxResults
    @State private var showDetails = false

    private var mode: WebSearchMode {
        WebSearchMode(rawValue: modeRaw) ?? .auto
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Picker("Web検索モード", selection: $modeRaw) {
                ForEach(WebSearchMode.allCases) { item in
                    Text(item.shortLabel).tag(item.rawValue)
                }
            }
            .pickerStyle(.segmented)

            Text(modeDescription)
                .font(.caption)
                .foregroundStyle(.secondary)

            if mode != .off {
                if let dialect = detectedDialect {
                    HStack(spacing: 6) {
                        Label("検出形式", systemImage: "wrench.and.screwdriver")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Spacer()
                        StatusBadge(
                            text: dialect.displayName,
                            color: dialect.supportsNativeLazyGrammar ? .teal : .orange
                        )
                    }
                }

                DisclosureGroup("詳細（判定方式・採用件数）", isExpanded: $showDetails) {
                    VStack(alignment: .leading, spacing: 10) {
                        if mode == .auto {
                            Picker("検索判定方式", selection: $strategyRaw) {
                                ForEach(WebSearchJudgeStrategy.allCases) { item in
                                    Text(item.shortLabel).tag(item.rawValue)
                                }
                            }
                            .pickerStyle(.segmented)

                            Text(
                                (WebSearchJudgeStrategy(rawValue: strategyRaw) ?? .nativeToolFirst) == .nativeToolFirst
                                    ? "ロード中モデルのチャットテンプレートから呼び出しタグを動的検出し、Lazy GBNF 制約で安全に Tool Calling します（未対応モデルは自動で GBNF ルーターへ切替）。"
                                    : "全モデル共通で、本回答前に GBNF 制約付き JSON ルーター（5〜25トークン）で検索要否とクエリを判定します。"
                            )
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        }

                        Stepper(value: $maxResults, in: 2...8, step: 1) {
                            HStack {
                                Text("DuckDuckGo 上位採用件数")
                                    .font(.subheadline)
                                Spacer()
                                Text("\(maxResults) 件")
                                    .font(.subheadline.monospacedDigit())
                                    .foregroundStyle(.secondary)
                            }
                        }
                        Text("多いほど情報量が増えますがコンテキストを消費します。4GB 端末では 2〜4 件がおすすめです。")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    .padding(.vertical, 4)
                }
                .font(.caption.weight(.medium))
            }
        }
        .padding(.vertical, 2)
    }

    private var modeDescription: String {
        switch mode {
        case .off:
            return "完全オフラインで回答します（DuckDuckGo への通信は行いません）。"
        case .auto:
            return "最新情報・天気・ニュース等が必要と判断したときだけ DuckDuckGo（APIキー不要）で検索して回答します。"
        case .always:
            return "毎回 DuckDuckGo で検索してから回答します（連続実行時はクールダウン保護あり）。"
        }
    }
}

struct WebSearchOutcomeCard: View {
    let outcome: WebSearchOutcome
    var isBusy: Bool = false
    var onRetry: (() -> Void)? = nil

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Image(systemName: outcome.didSearch ? "globe" : (outcome.cooldownRemainingSeconds != nil ? "clock.badge.exclamationmark" : "sparkles"))
                    .font(.caption)
                    .foregroundStyle(outcome.didSearch ? .teal : (outcome.cooldownRemainingSeconds != nil ? .orange : .secondary))
                Text(outcome.didSearch ? "Web検索を使用" : (outcome.cooldownRemainingSeconds != nil ? "検索クールダウン中" : "検索不要と判断"))
                    .font(.caption.weight(.semibold))
                Spacer()
                StatusBadge(text: outcome.strategyLabel, color: outcome.didSearch ? .teal : .secondary)
            }

            if let query = outcome.query, !query.isEmpty {
                Label("クエリ: \(query)", systemImage: "magnifyingglass")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
            }

            if !outcome.hits.isEmpty {
                VStack(alignment: .leading, spacing: 5) {
                    Text("採用ソース（上位 \(outcome.hits.count) 件・タップで開く）")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(.secondary)
                    ForEach(Array(outcome.hits.enumerated()), id: \.element.id) { index, hit in
                        if let url = hit.resolvedURL {
                            Link(destination: url) {
                                HStack(alignment: .firstTextBaseline, spacing: 4) {
                                    Text("\(index + 1). \(hit.title)")
                                        .font(.caption2.weight(.medium))
                                        .foregroundStyle(Color.accentColor)
                                        .lineLimit(2)
                                        .multilineTextAlignment(.leading)
                                    Spacer(minLength: 4)
                                    if let host = hit.displayHost {
                                        Text(host)
                                            .font(.caption2)
                                            .foregroundStyle(.secondary)
                                            .lineLimit(1)
                                    }
                                    Image(systemName: "arrow.up.right.square")
                                        .font(.caption2)
                                        .foregroundStyle(Color.accentColor)
                                }
                            }
                            .buttonStyle(.plain)
                        } else {
                            Text("\(index + 1). \(hit.title)")
                                .font(.caption2)
                                .foregroundStyle(.primary.opacity(0.85))
                                .lineLimit(1)
                        }
                    }
                }
            }

            if let notice = outcome.fallbackNotice, !notice.isEmpty {
                Label(notice, systemImage: "exclamationmark.triangle.fill")
                    .font(.caption2)
                    .foregroundStyle(.orange)
            }

            if outcome.canRetrySearch, let onRetry {
                Button(action: onRetry) {
                    Label(
                        outcome.cooldownRemainingSeconds.map { "クールダウン後に再検索して再回答（目安 \($0)秒）" }
                            ?? "もう一度 Web 検索して再回答",
                        systemImage: "arrow.clockwise"
                    )
                    .font(.caption.weight(.semibold))
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .tint(.orange)
                .disabled(isBusy)
            }
        }
        .padding(8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color(.tertiarySystemBackground), in: RoundedRectangle(cornerRadius: 8))
    }
}

private struct LLMInferenceSettingsSection: View {
    var body: some View {
        Section {
            LLMInferenceSettingsContent(includeThinkingToggle: true)
        } header: {
            Text("LLM推論・品質設定（再ロード不要）")
        }

        Section {
            WebSearchSettingsContent(detectedDialect: nil)
        } header: {
            Text("Web検索ツール（DuckDuckGo・APIキー不要）")
        }
    }
}

private struct ModelLoadingOverlay: View {
    let title: String
    let detail: String?
    let progress: Double?
    let estimatedSeconds: Double?
    let startedAt: Date?

    @State private var fallbackStart = Date()

    var body: some View {
        TimelineView(.periodic(from: .now, by: 0.25)) { context in
            let start = startedAt ?? fallbackStart
            let elapsed = max(0, context.date.timeIntervalSince(start))
            let est = max(1.0, estimatedSeconds ?? 8.0)
            let smoothElapsedFraction = min(0.92, max(0.04, 1.0 - exp(-(elapsed / est) * 1.8)))
            let displayFraction: Double = {
                if let progress {
                    // Combine real stage milestones with gentle elapsed interpolation so the bar never stalls.
                    let floorVal = max(0.02, min(0.98, progress))
                    let ceilingVal = min(0.98, floorVal + 0.14)
                    return min(ceilingVal, max(floorVal, smoothElapsedFraction))
                }
                return smoothElapsedFraction
            }()
            // Keep remaining-time estimate monotonically non-increasing so the ETA never jumps upward mid-load.
            let remaining: Double? = {
                let rem = est - elapsed
                return rem > 0.5 ? rem : nil
            }()

            ZStack {
                Color.black.opacity(0.38)
                    .ignoresSafeArea()
                    .contentShape(Rectangle())

                VStack(spacing: 12) {
                    ProgressView()
                        .controlSize(.large)
                        .tint(.accentColor)

                    Text(title)
                        .font(.headline)
                        .multilineTextAlignment(.center)

                    if let detail, !detail.isEmpty {
                        Text(detail)
                            .font(.subheadline.weight(.medium))
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.center)
                            .lineLimit(4)
                    }

                    VStack(spacing: 6) {
                        ProgressView(value: displayFraction)
                            .progressViewStyle(.linear)
                            .tint(.accentColor)

                        HStack {
                            Text(String(format: "経過 %.1f 秒", elapsed))
                                .font(.caption2.monospacedDigit())
                                .foregroundStyle(.secondary)
                            Spacer()
                            if let remaining {
                                Text(String(format: "残り目安 約%.0f秒", ceil(remaining)))
                                    .font(.caption2.monospacedDigit())
                                    .foregroundStyle(.secondary)
                            } else {
                                Text("まもなく完了…")
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                            }
                            Text("\(Int((displayFraction * 100).rounded()))%")
                                .font(.caption2.monospacedDigit().weight(.semibold))
                                .foregroundStyle(.primary)
                        }
                    }
                    .padding(.top, 2)

                    if elapsed >= 15.0 {
                        Text("初回またはアップデート直後の ANE 最適化中です。\n最大 1〜2 分ほどかかる場合がありますが、次回以降は数秒で完了します。")
                            .font(.caption)
                            .foregroundStyle(.orange)
                            .multilineTextAlignment(.center)
                    } else {
                        Text("メモリにロードしています。\n完了までそのままお待ちください。")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.center)
                    }
                }
                .padding(.horizontal, 24)
                .padding(.vertical, 22)
                .frame(maxWidth: 320)
                .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
                .shadow(color: .black.opacity(0.25), radius: 20, y: 8)
                .padding(24)
            }
            .accessibilityElement(children: .combine)
            .accessibilityAddTraits(.isModal)
        }
        .onAppear { fallbackStart = Date() }
    }
}

// MARK: - Active Models Dashboard

struct ActiveModelsSummaryCard: View {
    @ObservedObject var probe: AudioProbe
    @ObservedObject var speechModels: SpeechModelStore
    var allowQuickLoad: Bool = false

    private var isBusy: Bool {
        probe.isPreparingModel || speechModels.isPreparing
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            modelRow(
                icon: "waveform",
                role: "ASR",
                name: probe.useDirectAudioInput ? "スキップ（LLMへ直接入力）" : speechModels.activeASRDisplayName,
                badgeText: asrBadge.text,
                badgeColor: asrBadge.color,
                canLoad: allowQuickLoad && !probe.useDirectAudioInput && speechModels.needsASRLoad,
                canUnload: allowQuickLoad && speechModels.isASRLoaded,
                onLoad: { Task { await speechModels.loadActiveASR() } },
                onUnload: { speechModels.unloadASR() }
            )
            Divider()
            modelRow(
                icon: "brain",
                role: "LLM",
                name: probe.activeLLMDisplayName,
                detail: llmDetail,
                badgeText: llmBadge.text,
                badgeColor: llmBadge.color,
                canLoad: allowQuickLoad && probe.needsLLMLoad,
                canUnload: allowQuickLoad && probe.isLLMLoaded,
                onLoad: { Task { await probe.loadActiveLLM() } },
                onUnload: { Task { await probe.unloadModel() } }
            )
            Divider()
            modelRow(
                icon: "speaker.wave.2.fill",
                role: "TTS",
                name: probe.skipDeviceTTSForUSB ? "PC側でTTS（iPhone側スキップ）" : speechModels.activeTTSDisplayName,
                badgeText: ttsBadge.text,
                badgeColor: ttsBadge.color,
                canLoad: allowQuickLoad && !probe.skipDeviceTTSForUSB && speechModels.needsTTSLoad,
                canUnload: allowQuickLoad && speechModels.isTTSLoaded,
                onLoad: { Task { await speechModels.loadActiveTTS() } },
                onUnload: { speechModels.unloadTTS() }
            )

            if allowQuickLoad && (probe.hasAnyPendingModelLoad || probe.hasAnyLoadedModel) {
                Divider()
                if probe.shouldOffloadBetweenStages {
                    Label("高知能モード中：推論ごとにASR→LLM→TTSを順番にロード・解放します。", systemImage: "brain.head.profile")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                HStack(spacing: 8) {
                    if probe.hasAnyPendingModelLoad {
                        Button {
                            Task { await probe.loadAllPendingModels() }
                        } label: {
                            HStack(spacing: 4) {
                                if isBusy {
                                    ProgressView()
                                        .controlSize(.small)
                                } else {
                                    Image(systemName: "arrow.down.to.line.circle.fill")
                                }
                                Text(isBusy ? "ロード中..." : "すべてロード")
                                    .font(.caption.weight(.semibold))
                            }
                            .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        .disabled(isBusy || probe.isStandaloneBusy)
                    }

                    if probe.hasAnyLoadedModel {
                        Button(role: .destructive) {
                            Task { await probe.unloadAllForFullDuplex() }
                        } label: {
                            Label("すべて解放", systemImage: "eject.fill")
                                .font(.caption.weight(.semibold))
                                .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        .disabled(isBusy || probe.isStandaloneBusy)
                    }
                }
            }
        }
        .padding(.vertical, 4)
    }

    private var llmDetail: String? {
        var parts: [String] = []
        if let arch = probe.loadedArchitecture, !arch.isEmpty {
            parts.append(arch)
        }
        if probe.loadedLLMSupportsAudio {
            parts.append("直接音声入力対応")
        } else if probe.activeProjectorID != nil {
            parts.append("mmproj設定済")
        }
        return parts.isEmpty ? nil : parts.joined(separator: " ・ ")
    }

    private var asrBadge: (text: String, color: Color) {
        if probe.useDirectAudioInput {
            return ("直接入力", .purple)
        }
        if speechModels.transcriptionModel == nil {
            return ("標準", .teal)
        }
        return speechModels.isASRLoaded ? ("ロード済", .green) : ("未ロード", .blue)
    }

    private var llmBadge: (text: String, color: Color) {
        if probe.isLLMLoaded {
            return ("ロード済", .green)
        }
        if probe.hasSelectedLLMFile {
            return ("未ロード", .blue)
        }
        return ("未設定", .orange)
    }

    private var ttsBadge: (text: String, color: Color) {
        if probe.skipDeviceTTSForUSB {
            return ("PC側TTS", .indigo)
        }
        if speechModels.synthesisEngine == .apple {
            return ("標準", .teal)
        }
        return speechModels.isTTSLoaded ? ("ロード済", .green) : ("未ロード", .blue)
    }

    private func modelRow(
        icon: String,
        role: String,
        name: String,
        detail: String? = nil,
        badgeText: String,
        badgeColor: Color,
        canLoad: Bool,
        canUnload: Bool,
        onLoad: @escaping () -> Void,
        onUnload: @escaping () -> Void
    ) -> some View {
        HStack(spacing: 10) {
            Image(systemName: icon)
                .font(.subheadline)
                .foregroundStyle(badgeColor)
                .frame(width: 24)

            Text(role)
                .font(.caption.weight(.bold))
                .foregroundStyle(.secondary)
                .frame(width: 32, alignment: .leading)

            VStack(alignment: .leading, spacing: 2) {
                Text(name)
                    .font(.subheadline.weight(.medium))
                    .lineLimit(1)
                if let detail, !detail.isEmpty {
                    Text(detail)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
            }

            Spacer(minLength: 8)

            if canLoad {
                Button(action: onLoad) {
                    Label("ロード", systemImage: "play.fill")
                        .font(.caption2.weight(.semibold))
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.mini)
                .disabled(isBusy || probe.isStandaloneBusy)
            } else if canUnload {
                HStack(spacing: 6) {
                    StatusBadge(text: badgeText, color: badgeColor)
                    Button(role: .destructive, action: onUnload) {
                        Image(systemName: "eject.fill")
                            .font(.caption2)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.mini)
                    .disabled(isBusy || probe.isStandaloneBusy)
                    .accessibilityLabel("\(role)を解放")
                }
            } else {
                StatusBadge(text: badgeText, color: badgeColor)
            }
        }
    }
}

struct StatusBadge: View {
    let text: String
    let color: Color

    var body: some View {
        Text(text)
            .font(.caption2.weight(.semibold))
            .padding(.horizontal, 8)
            .padding(.vertical, 3)
            .background(color.opacity(0.14), in: Capsule())
            .foregroundStyle(color)
    }
}

// MARK: - Conversation Tab

private struct ConversationBudgetView: View {
    let budget: ConversationBudgetEstimate

    var body: some View {
        ContextAllocationBarView(budget: budget, compact: false)
    }
}

private struct ConversationTab: View {
    enum Mode: String, CaseIterable, Identifiable {
        case pipeline = "ASR+LLM+TTS"
        case fullDuplex = "Full-Duplex (Haru)"
        var id: String { rawValue }
    }

    @ObservedObject var probe: AudioProbe
    @ObservedObject var speechModels: SpeechModelStore
    @ObservedObject var fullDuplex: FullDuplexStore
    @AppStorage("conversation.language") private var language = "ja"
    @AppStorage("conversation.mode") private var modeRaw = Mode.pipeline.rawValue
    @AppStorage("memory.managementMode") private var memoryModeRaw = MemoryManagementMode.fastResponse.rawValue
    @AppStorage(LLMGenerationSettings.thinkingEnabledKey) private var thinkingEnabled = false
    @AppStorage(WebSearchSettings.modeKey) private var webSearchModeRaw = WebSearchMode.auto.rawValue
    @AppStorage("conversation.directAudioInput") private var directAudioInput = false
    @AppStorage(IrodoriCoreMLEngine.multiSpeakerCacheEnabledKey) private var multiSpeakerCacheEnabled = false
    @State private var showModelAndMemory = false

    private var selectedMode: Mode {
        Mode(rawValue: modeRaw) ?? .pipeline
    }

    private var memoryMode: MemoryManagementMode {
        MemoryManagementMode.resolve(memoryModeRaw)
    }

    private var fullDuplexIndicatorColor: Color {
        if probe.isCascadeFullDuplexActive {
            switch probe.cascadeFullDuplexState {
            case .idle: return .secondary.opacity(0.4)
            case .calibrating: return .yellow
            case .listening: return .green
            case .userSpeaking: return .blue
            case .aiThinking: return .orange
            case .aiSpeaking: return .purple
            case .bargeIn: return .pink
            }
        }
        return probe.isRecording ? .red : (probe.isStandaloneBusy ? .orange : .secondary.opacity(0.4))
    }

    var body: some View {
        List {
            Section {
                Picker("会話方式", selection: $modeRaw) {
                    ForEach(Mode.allCases) { mode in
                        Text(mode.rawValue).tag(mode.rawValue)
                    }
                }
                .pickerStyle(.segmented)
                .disabled(probe.isStandaloneBusy || probe.isRunning || probe.isCascadeFullDuplexActive || fullDuplex.isActiveSession)
            }

            if selectedMode == .fullDuplex {
                FullDuplexSectionView(store: fullDuplex, probe: probe)
            } else {
                pipelineContent
            }
        }
        .navigationTitle("会話")
    }

    @ViewBuilder
    private var pipelineContent: some View {
            if let progress = probe.downloadProgress ?? speechModels.downloadProgress {
                Section("モデル準備中") {
                    DownloadStatusView(progress: progress)
                }
            }

            if language == "ja" && !probe.useDirectAudioInput && speechModels.isActiveASREnglishOnly {
                Section {
                    Label(
                        "現在のASR（\(speechModels.activeASRDisplayName)）は英語専用モデルのため、日本語はローマ字や英語で認識されます。日本語には多言語モデルまたは iPhone標準を選んでください。",
                        systemImage: "exclamationmark.triangle.fill"
                    )
                    .font(.footnote)
                    .foregroundStyle(.orange)
                }
            }

            if !probe.hasSelectedLLMFile && !probe.isLLMLoaded {
                Section {
                    Label("「モデル」タブの「おすすめ」または「LLM」からモデルを準備してください。", systemImage: "exclamationmark.triangle.fill")
                        .font(.footnote)
                        .foregroundStyle(.orange)
                }
            }

            if (speechModels.synthesisEngine == .irodoriCoreML || speechModels.synthesisEngine == .irodoriV5),
               !speechModels.irodoriReferenceItems.isEmpty {
                Section {
                    let useRef = UserDefaults.standard.bool(forKey: IrodoriSynthesisConfig.useReferenceVoiceKey)
                    let activeName: String = {
                        guard useRef,
                              let activeID = speechModels.activeIrodoriReferenceID,
                              let item = speechModels.irodoriReferenceItems.first(where: { $0.id == activeID }) else {
                            return "標準ボイス（参照OFF）"
                        }
                        return item.name
                    }()
                    HStack {
                        Label("声（参照音声）", systemImage: "waveform")
                            .font(.subheadline)
                        Spacer()
                        Menu {
                            Button {
                                UserDefaults.standard.set(false, forKey: IrodoriSynthesisConfig.useReferenceVoiceKey)
                                speechModels.refreshInstalled()
                            } label: {
                                if !useRef {
                                    Label("標準ボイス（参照OFF）", systemImage: "checkmark")
                                } else {
                                    Text("標準ボイス（参照OFF）")
                                }
                            }
                            Divider()
                            ForEach(speechModels.irodoriReferenceItems) { item in
                                Button {
                                    Task { await speechModels.selectIrodoriReference(item) }
                                } label: {
                                    if useRef && speechModels.activeIrodoriReferenceID == item.id {
                                        Label(item.name, systemImage: "checkmark")
                                    } else {
                                        Text(item.name)
                                    }
                                }
                            }
                        } label: {
                            HStack(spacing: 4) {
                                Text(activeName)
                                    .font(.subheadline.weight(.semibold))
                                Image(systemName: "chevron.up.chevron.down")
                                    .font(.caption2)
                            }
                        }
                        .disabled(speechModels.isPreparing || probe.isStandaloneBusy)
                    }

                    if speechModels.synthesisEngine == .irodoriCoreML {
                        HStack {
                            Label("TTSモデル", systemImage: "cpu")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                            Spacer()
                            Text("\(IrodoriCoreMLEngine.displayName(for: speechModels.activeCoreMLModel))\(speechModels.useCoreMLFastDecoder ? " + Fast 24kHz" : " + 標準 48kHz")")
                                .font(.caption2.weight(.medium))
                                .foregroundStyle(.secondary)
                        }

                        Toggle(isOn: $multiSpeakerCacheEnabled) {
                            VStack(alignment: .leading, spacing: 2) {
                                Text("マルチ話者キャッシュ（掛け合い高速化）")
                                    .font(.caption.weight(.medium))
                                Text(multiSpeakerCacheEnabled
                                     ? "ON: 最大\(IrodoriCoreMLEngine.maxCachedSpeakers)話者を保持（現在 \(speechModels.cachedCoreMLSpeakerCount)話者）"
                                     : "OFF: 1話者固定（ANE・メモリ最優先で安定）")
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                            }
                        }
                        .disabled(probe.isStandaloneBusy || probe.isCascadeFullDuplexActive)

                        if multiSpeakerCacheEnabled {
                            MultiSpeakerSlotsView(
                                speechModels: speechModels,
                                isDisabled: speechModels.isPreparing || probe.isStandaloneBusy || probe.isCascadeFullDuplexActive
                            )
                        }
                    }
                }
            }

            if !probe.useDirectAudioInput && speechModels.transcriptionModel == nil && probe.speechAuthorization != .authorized {
                SpeechPermissionSection(probe: probe)
            }

            Section("iPhone単体で話す") {
                VStack(alignment: .leading, spacing: 10) {
                    HStack {
                        Circle()
                            .fill(fullDuplexIndicatorColor)
                            .frame(width: 10, height: 10)
                        Text(probe.standaloneStatus)
                            .font(.subheadline.weight(.medium))
                        Spacer()
                        if probe.isCascadeFullDuplexActive {
                            StatusBadge(
                                text: probe.cascadeFullDuplexAECActive ? "AEC ON" : "AEC OFF",
                                color: probe.cascadeFullDuplexAECActive ? .teal : .orange
                            )
                        } else {
                            StatusBadge(
                                text: memoryMode.shortBadge,
                                color: memoryMode == .fastResponse ? .green : .purple
                            )
                        }
                    }

                    // Keep waveform bar persistently visible (flat when silent) so the layout never jumps.
                    // Observes isolated `audioMeters` so 20Hz updates never re-render the chat log.
                    LivePlaybackWaveformView(
                        meters: probe.audioMeters,
                        forceSpeaking: probe.cascadeFullDuplexState == .aiSpeaking,
                        tint: probe.isCascadeFullDuplexActive ? .purple : .teal
                    )

                    // Primary Full-Duplex Hands-Free Button (Step 1: Hardware AEC + Barge-In)
                    Button {
                        Task { await probe.toggleCascadeFullDuplex() }
                    } label: {
                        HStack {
                            Image(systemName: probe.isCascadeFullDuplexActive ? "phone.down.circle.fill" : "waveform.and.mic")
                                .font(.title3)
                            Text(probe.isCascadeFullDuplexActive ? "全二重ハンズフリーを終了" : "全二重ハンズフリーで話す（割り込み対応）")
                                .font(.headline)
                        }
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 6)
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(probe.isCascadeFullDuplexActive ? .red : .teal)
                    .disabled((probe.isStandaloneBusy && !probe.isCascadeFullDuplexActive) || probe.isRecording)

                    if probe.isCascadeFullDuplexActive {
                        VStack(alignment: .leading, spacing: 8) {
                            LiveMicLevelBarView(
                                meters: probe.audioMeters,
                                tint: fullDuplexIndicatorColor
                            )

                            HStack(spacing: 8) {
                                StatusBadge(
                                    text: "割り込み \(probe.cascadeFullDuplexBargeInCount)回",
                                    color: probe.cascadeFullDuplexBargeInCount > 0 ? .pink : .secondary
                                )
                                StatusBadge(
                                    text: probe.cascadeFullDuplexASRMode,
                                    color: .blue
                                )
                                if let bc = probe.cascadeFullDuplexLastBackchannel {
                                    StatusBadge(text: "相槌「\(bc)」", color: .green)
                                }
                                if probe.cascadeFullDuplexProactiveCount > 0 {
                                    StatusBadge(text: "自発 \(probe.cascadeFullDuplexProactiveCount)回", color: .purple)
                                }
                                Spacer()
                                if probe.cascadeFullDuplexState == .userSpeaking {
                                    Button {
                                        probe.commitCascadeFullDuplexUtteranceNow()
                                    } label: {
                                        Label("今すぐ送る", systemImage: "paperplane.fill")
                                            .font(.caption.weight(.semibold))
                                    }
                                    .buttonStyle(.bordered)
                                    .controlSize(.small)
                                }
                            }

                            if !probe.cascadeFullDuplexTurnTelemetry.isEmpty {
                                Label(probe.cascadeFullDuplexTurnTelemetry, systemImage: "brain.head.profile")
                                    .font(.caption2.monospacedDigit())
                                    .foregroundStyle(.secondary)
                            }
                        }
                        .padding(10)
                        .background(Color.secondary.opacity(0.08), in: RoundedRectangle(cornerRadius: 10))
                    } else {
                        // Manual Push-to-Talk fallback button
                        Button {
                            Task { await probe.toggleStandaloneRecording() }
                        } label: {
                            HStack {
                                Image(systemName: probe.isRecording ? "stop.circle.fill" : "mic.fill")
                                    .font(.title3)
                                Text(probe.isRecording ? "録音を終えて送る" : "手動でマイク録音して話す")
                                    .font(.subheadline.weight(.semibold))
                            }
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 4)
                        }
                        .buttonStyle(.bordered)
                        .tint(probe.isRecording ? .red : .accentColor)
                        .disabled(probe.isStandaloneBusy && !probe.isRecording)

                        if probe.isStandaloneBusy && !probe.isRecording {
                            Button(role: .destructive) {
                                probe.cancelStandalonePlayback()
                            } label: {
                                Label(
                                    probe.isCancellingStandalone ? "中止処理中（現在の推論ステップ完了待ち）..." : "処理を中止",
                                    systemImage: probe.isCancellingStandalone ? "hourglass" : "xmark.circle"
                                )
                                .frame(maxWidth: .infinity)
                            }
                            .buttonStyle(.bordered)
                            .disabled(probe.isCancellingStandalone)
                        }
                    }

                    if let fdErr = probe.cascadeFullDuplexLastError, !fdErr.isEmpty {
                        Label(fdErr, systemImage: "exclamationmark.triangle.fill")
                            .font(.caption)
                            .foregroundStyle(.red)
                    }

                    // Compact Full-Duplex tuning controls
                    DisclosureGroup("全二重・相槌・自発発話設定") {
                        VStack(alignment: .leading, spacing: 10) {
                            HStack {
                                Text("割り込み感度（会話声量に自動適応）")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                Spacer()
                                Picker("割り込み感度", selection: $probe.cascadeFullDuplexBargeInSensitivity) {
                                    ForEach(BargeInSensitivity.allCases) { sens in
                                        Text(sens.shortLabel).tag(sens)
                                    }
                                }
                                .pickerStyle(.segmented)
                                .frame(width: 160)
                            }
                            VStack(alignment: .leading, spacing: 4) {
                                HStack {
                                    Text("発話終了の無音時間（フォールバック）")
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                    Spacer()
                                    Text("\(Int(probe.cascadeFullDuplexSilenceMs)) ms")
                                        .font(.caption.monospacedDigit().weight(.medium))
                                }
                                Slider(value: $probe.cascadeFullDuplexSilenceMs, in: 450...1500, step: 50)
                            }
                            Divider()
                            Toggle("相槌（Backchannel）を自動再生", isOn: $probe.cascadeFullDuplexBackchannelEnabled)
                                .font(.caption)
                            Toggle("無音時にAIから自発発話（Proactive）", isOn: $probe.cascadeFullDuplexProactiveEnabled)
                                .font(.caption)
                            if probe.cascadeFullDuplexProactiveEnabled {
                                VStack(alignment: .leading, spacing: 4) {
                                    HStack {
                                        Text("自発発話までの無音時間")
                                            .font(.caption)
                                            .foregroundStyle(.secondary)
                                        Spacer()
                                        Text("\(Int(probe.cascadeFullDuplexProactiveIdleSeconds)) 秒")
                                            .font(.caption.monospacedDigit().weight(.medium))
                                    }
                                    Slider(value: $probe.cascadeFullDuplexProactiveIdleSeconds, in: 10...45, step: 5)
                                }
                            }
                            Text("会話中の声量から割り込み閾値を自動学習し、長い話のポーズでは事前キャッシュしたキャラ声で即座に相槌を打ちます。")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                        .padding(.top, 6)
                    }
                    .font(.caption.weight(.medium))

                    if let latency = probe.lastLatencySummary {
                        HStack(spacing: 8) {
                            Label(latency, systemImage: "bolt.horizontal.circle")
                                .font(.caption.weight(.medium).monospacedDigit())
                                .foregroundStyle(.teal)
                            if probe.lastDetectedEmotion != .neutral {
                                StatusBadge(
                                    text: "\(probe.lastDetectedEmotion.emoji) \(probe.lastDetectedEmotion.label)",
                                    color: .pink
                                )
                            }
                        }
                    }
                }
                .padding(.vertical, 2)
            }

            if !probe.history.isEmpty || !probe.transcript.isEmpty || !probe.reply.isEmpty {
                Section("会話ログ（ウィンドウ内スクロール）") {
                    ScrollViewReader { proxy in
                        ScrollView(.vertical, showsIndicators: true) {
                            LazyVStack(alignment: .leading, spacing: 10) {
                                ForEach(Array(probe.history.enumerated()), id: \.element.id) { idx, turn in
                                    VStack(alignment: .leading, spacing: 8) {
                                        chatBubble(role: "あなた", text: turn.user, isUser: true)
                                        chatBubble(
                                            role: "AI",
                                            text: turn.assistant,
                                            isUser: false,
                                            turnID: turn.id,
                                            turnIndex: idx + 1
                                        )
                                    }
                                    .padding(.vertical, 2)
                                }

                                if !probe.transcript.isEmpty, probe.history.last?.user != probe.transcript {
                                    chatBubble(role: "あなた", text: probe.transcript, isUser: true)
                                }
                                if !probe.reply.isEmpty, probe.history.last?.assistant != probe.reply {
                                    chatBubble(role: "AI", text: probe.reply, isUser: false)
                                }

                                Color.clear
                                    .frame(height: 1)
                                    .id("chatLogBottom")
                            }
                            .padding(8)
                        }
                        .frame(height: 290)
                        .background(Color.secondary.opacity(0.06), in: RoundedRectangle(cornerRadius: 10))
                        .onChange(of: probe.history.count) { _, _ in
                            withAnimation(.easeOut(duration: 0.15)) {
                                proxy.scrollTo("chatLogBottom", anchor: .bottom)
                            }
                        }
                        .onChange(of: probe.reply) { _, _ in
                            proxy.scrollTo("chatLogBottom", anchor: .bottom)
                        }
                        .onChange(of: probe.transcript) { _, _ in
                            proxy.scrollTo("chatLogBottom", anchor: .bottom)
                        }
                    }

                    if let outcome = probe.lastWebSearchOutcome {
                        WebSearchOutcomeCard(
                            outcome: outcome,
                            isBusy: probe.isStandaloneBusy || probe.isRunning,
                            onRetry: {
                                Task { await probe.retryLastTurnWithWebSearch() }
                            }
                        )
                    }

                    HStack(spacing: 12) {
                        if probe.hasAnySavedConversationAudio {
                            AudioExportMenuButton(
                                title: "会話全体を保存 (WAV/MP4)",
                                suggestedName: "conversation_all",
                                wavProvider: { probe.allConversationAudioWAV() }
                            )
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                        }

                        Spacer()

                        Button(role: .destructive) {
                            probe.resetConversation()
                        } label: {
                            Label("会話履歴をリセット", systemImage: "trash")
                                .font(.caption)
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                    }
                }
            }

            Section("クイック切替") {
                Toggle("思考モード（Thinking）", isOn: $thinkingEnabled)
                    .disabled(probe.isStandaloneBusy)

                HStack {
                    Text("Web検索")
                        .font(.subheadline)
                    Spacer()
                    Picker("Web検索", selection: $webSearchModeRaw) {
                        ForEach(WebSearchMode.allCases) { item in
                            Text(item.shortLabel).tag(item.rawValue)
                        }
                    }
                    .pickerStyle(.segmented)
                    .frame(maxWidth: 210)
                }
                .disabled(probe.isStandaloneBusy)

                if probe.loadedLLMSupportsAudio || probe.activeProjectorID != nil {
                    Toggle("LLMへ直接音声入力（mmproj）", isOn: $directAudioInput)
                        .disabled(probe.isStandaloneBusy)
                }
            }

            Section {
                DisclosureGroup("現在のモデル構成・メモリ状況", isExpanded: $showModelAndMemory) {
                    VStack(alignment: .leading, spacing: 12) {
                        ActiveModelsSummaryCard(probe: probe, speechModels: speechModels, allowQuickLoad: true)
                        Divider()
                        CombinedMemoryBarView(
                            asrBytes: probe.estimatedASRBytes,
                            llmBytes: probe.estimatedLLMBytes,
                            ttsBytes: probe.estimatedTTSBytes,
                            snapshot: DeviceMemorySnapshot.capture(),
                            isSequentialOffload: probe.shouldOffloadBetweenStages
                        )
                        ConversationBudgetView(budget: probe.conversationBudget)
                    }
                    .padding(.vertical, 4)
                }
                .font(.subheadline.weight(.medium))

                NavigationLink {
                    ComponentBenchmarkView(probe: probe, speechModels: speechModels)
                } label: {
                    Label("ASR / LLM / TTS 単体性能テスト", systemImage: "gauge.with.dots.needle.67percent")
                        .font(.subheadline.weight(.medium))
                }
            } footer: {
                Text("詳細なサンプラー・コンテキスト設定は「設定」タブ、PC / ROS 2 連携は「接続」タブにまとめています。")
            }
    }

    private func chatBubble(
        role: String,
        text: String,
        isUser: Bool,
        turnID: UUID? = nil,
        turnIndex: Int? = nil
    ) -> some View {
        let displayText = isUser ? text : SpeechTextPreprocessor.cleanForDisplay(text)
        let savedWAV = turnID.flatMap { probe.turnAudioWAVs[$0] }
        return VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(role)
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(isUser ? Color.accentColor : Color.secondary)
                Spacer()
                if let turnID, let wav = savedWAV {
                    HStack(spacing: 8) {
                        Button {
                            Task { await probe.replayTurnAudio(turnID: turnID) }
                        } label: {
                            Image(systemName: "play.circle")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        .buttonStyle(.plain)

                        AudioExportMenuButton(
                            title: "保存",
                            suggestedName: "turn_\(turnIndex ?? 0)",
                            wavProvider: { wav },
                            compactIconOnly: true
                        )
                    }
                }
            }
            Text(displayText)
                .font(.subheadline)
                .textSelection(.enabled)
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            isUser ? Color.accentColor.opacity(0.10) : Color(.secondarySystemBackground),
            in: RoundedRectangle(cornerRadius: 10)
        )
    }
}

// MARK: - Models Tab

private struct ModelsTab: View {
    enum Category: String, CaseIterable, Identifiable {
        case presets = "おすすめ"
        case llm = "LLM"
        case asr = "ASR"
        case tts = "TTS"
        case fullDuplex = "Haru"
        var id: String { rawValue }
    }

    enum SavedLLMSort: String, CaseIterable, Identifiable {
        case downloadedNewest = "ダウンロード順"
        case nameAsc = "名前順"
        case paramsAsc = "パラメータ順"
        case sizeAsc = "容量が小さい順"
        var id: String { rawValue }
    }

    enum ActiveFileImport: Identifiable {
        case llm
        case pocketVoice
        case irodoriGGUF
        case irodoriRefVoice

        var id: Int { hashValue }

        var contentTypes: [UTType] {
            switch self {
            case .llm, .irodoriGGUF:
                return [.data]
            case .pocketVoice:
                return [.audio, .data]
            case .irodoriRefVoice:
                return [.audio, .movie, .mpeg4Movie, .data]
            }
        }
    }

    @ObservedObject var probe: AudioProbe
    @ObservedObject var speechModels: SpeechModelStore
    @ObservedObject var fullDuplex: FullDuplexStore
    @StateObject private var presetStore = PresetStore()
    @State private var selectedCategory: Category = .presets
    @State private var showModelSummary = true
    @State private var savedLLMSort: SavedLLMSort = .downloadedNewest
    @State private var savedLLMQuantFilter: GGUFQuantFilter = .all
    @State private var activeImport: ActiveFileImport?
    @State private var isFileImporterPresented = false
    @State private var editingPreset: RecommendedPreset?
    @State private var creatingPreset: RecommendedPreset?
    @AppStorage("llm.kvCacheQuantized") private var kvCacheQuantized = true

    private func startImport(_ kind: ActiveFileImport) {
        activeImport = kind
        isFileImporterPresented = true
    }

    private func buildPresetFromCurrentConfig() -> RecommendedPreset {
        let isHaru = (UserDefaults.standard.string(forKey: "conversation.mode") == "Full-Duplex (Haru)")
        if isHaru {
            return RecommendedPreset(
                id: "custom-" + UUID().uuidString,
                title: "現在の構成（Haru-4B）",
                badge: "カスタム",
                subtitle: "現在選択中の Full-Duplex 構成を保存したプリセットです。",
                estimatedMemoryBytes: ModelMemoryEstimator.haruMemoryBytes(),
                kind: .fullDuplex(engineRawValue: fullDuplex.selectedEngine == .speechCpp ? "speechcpp" : "mlx")
            )
        }
        let currentWhisper = speechModels.installedWhisperModels.first(where: { $0.id == speechModels.transcriptionModel })
        let currentMode = MemoryManagementMode.resolve(UserDefaults.standard.string(forKey: "memory.managementMode"))
        let totalMem = probe.estimatedASRBytes + probe.estimatedLLMBytes + probe.estimatedTTSBytes
        return RecommendedPreset(
            id: "custom-" + UUID().uuidString,
            title: "現在の構成（\(probe.activeLLMDisplayName)）",
            badge: "カスタム",
            subtitle: "現在選択中の ASR / LLM / TTS の組み合わせです。",
            estimatedMemoryBytes: max(800 * 1_048_576, totalMem),
            kind: .pipeline(RecommendedPreset.PipelineSpec(
                llmRepository: "unsloth/Qwen3-4B-GGUF",
                llmPreferredQuant: "q4_k_m",
                whisperRepository: currentWhisper?.repository,
                whisperFolder: currentWhisper?.displayName,
                ttsEngine: speechModels.synthesisEngine,
                irodoriRepository: speechModels.synthesisEngine == .irodoriV5 ? "sakasegawa/Irodori-TTS-v5-Small-GGUF" : nil,
                irodoriPreferredQuant: speechModels.synthesisEngine == .irodoriV5 ? "q4_k" : nil,
                recommendedMode: currentMode
            ))
        )
    }

    private var displayedInstalledModels: [InstalledLLM] {
        let filtered = probe.installedModels.filter { $0.matchesQuantFilter(savedLLMQuantFilter) }
        switch savedLLMSort {
        case .downloadedNewest:
            return filtered.sorted { lhs, rhs in
                if lhs.addedAt != rhs.addedAt { return lhs.addedAt > rhs.addedAt }
                return lhs.name.localizedStandardCompare(rhs.name) == .orderedAscending
            }
        case .nameAsc:
            return filtered.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        case .paramsAsc:
            return filtered.sorted { lhs, rhs in
                switch (lhs.estimatedParameterBillions, rhs.estimatedParameterBillions) {
                case let (a?, b?):
                    if abs(a - b) > 0.01 { return a < b }
                    return lhs.size < rhs.size
                case (_?, nil):
                    return true
                case (nil, _?):
                    return false
                case (nil, nil):
                    return lhs.size < rhs.size
                }
            }
        case .sizeAsc:
            return filtered.sorted { $0.size < $1.size }
        }
    }

    private var memorySnapshot: DeviceMemorySnapshot {
        DeviceMemorySnapshot.capture()
    }

    var body: some View {
        List {
            if probe.downloadProgress != nil || !probe.downloadQueue.isEmpty {
                Section("LLMダウンロード・キュー") {
                    LLMDownloadQueueCard(probe: probe)
                }
            } else if let progress = speechModels.downloadProgress ?? fullDuplex.downloadProgress {
                Section("進行中のダウンロード・準備") {
                    DownloadStatusView(progress: progress)
                }
            }

            Section {
                CombinedMemoryBarView(
                    asrBytes: probe.estimatedASRBytes,
                    llmBytes: probe.estimatedLLMBytes,
                    ttsBytes: probe.estimatedTTSBytes,
                    snapshot: memorySnapshot,
                    isSequentialOffload: probe.shouldOffloadBetweenStages
                )
                DisclosureGroup("現在のモデル構成を確認・操作", isExpanded: $showModelSummary) {
                    ActiveModelsSummaryCard(probe: probe, speechModels: speechModels, allowQuickLoad: true)
                }
                .font(.subheadline.weight(.medium))
                NavigationLink {
                    ComponentBenchmarkView(probe: probe, speechModels: speechModels)
                } label: {
                    Label("ASR / LLM / TTS 単体テスト", systemImage: "gauge.with.dots.needle.67percent")
                        .font(.subheadline.weight(.medium))
                }
                LabeledContent("端末の空きストレージ", value: probe.freeStorage.map(modelBytes) ?? "取得できません")
                    .font(.footnote)
            } header: {
                Text("メモリ・構成サマリー")
            }

            Section {
                Picker("カテゴリ", selection: $selectedCategory) {
                    ForEach(Category.allCases) { category in
                        Text(category.rawValue).tag(category)
                    }
                }
                .pickerStyle(.segmented)
            }

            switch selectedCategory {
            case .presets:
                presetSections
            case .llm:
                llmSections
            case .asr:
                asrSections
            case .tts:
                ttsSections
            case .fullDuplex:
                FullDuplexSectionView(store: fullDuplex, probe: probe)
            }
        }
        .navigationTitle("モデル")
        .onAppear { probe.refreshStorage() }
        .fileImporter(
            isPresented: $isFileImporterPresented,
            allowedContentTypes: activeImport?.contentTypes ?? [.data]
        ) { result in
            guard let kind = activeImport else { return }
            activeImport = nil
            switch kind {
            case .llm:
                Task { await probe.importModel(result) }
            case .pocketVoice:
                Task { await speechModels.importClonedVoice(result) }
            case .irodoriGGUF:
                Task { await speechModels.importIrodoriModel(result) }
            case .irodoriRefVoice:
                Task { await speechModels.importIrodoriReferenceVoice(result) }
            }
        }
        .sheet(item: $editingPreset) { preset in
            PresetEditorSheet(preset: preset) { updated in
                presetStore.save(updated)
            }
        }
        .sheet(item: $creatingPreset) { draft in
            PresetEditorSheet(preset: draft) { created in
                presetStore.save(created)
            }
        }
    }

    @ViewBuilder
    private var presetSections: some View {
        Section {
            if !probe.modelStatus.isEmpty {
                Text(probe.modelStatus)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }

            HStack(spacing: 8) {
                Button {
                    creatingPreset = buildPresetFromCurrentConfig()
                } label: {
                    Label("現在の構成を保存", systemImage: "square.and.arrow.down")
                        .font(.caption.weight(.semibold))
                }
                .buttonStyle(.bordered)
                .controlSize(.small)

                Button {
                    creatingPreset = RecommendedPreset(
                        id: "custom-" + UUID().uuidString,
                        title: "新しいプリセット",
                        badge: "カスタム",
                        subtitle: "",
                        estimatedMemoryBytes: 2_500 * 1_048_576,
                        kind: .pipeline(RecommendedPreset.PipelineSpec(
                            llmRepository: "unsloth/Qwen3-4B-GGUF",
                            llmPreferredQuant: "q4_k_m",
                            whisperRepository: nil,
                            whisperFolder: nil,
                            ttsEngine: .irodoriV5,
                            irodoriRepository: "sakasegawa/Irodori-TTS-v5-Small-GGUF",
                            irodoriPreferredQuant: "q4_k",
                            recommendedMode: .fastResponse
                        ))
                    )
                } label: {
                    Label("新規作成", systemImage: "plus")
                        .font(.caption.weight(.semibold))
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
            }

            ForEach(presetStore.presets) { preset in
                VStack(alignment: .leading, spacing: 8) {
                    HStack {
                        Text(preset.title)
                            .font(.subheadline.weight(.semibold))
                        Spacer()
                        StatusBadge(text: preset.badge, color: .accentColor)
                    }

                    if !preset.subtitle.isEmpty {
                        Text(preset.subtitle)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }

                    Text(preset.summaryLine)
                        .font(.caption2.weight(.medium))
                        .foregroundStyle(.primary.opacity(0.85))

                    ModelMemoryBar(
                        estimatedBytes: preset.estimatedMemoryBytes,
                        limitBytes: memorySnapshot.processLimit,
                        label: "構成メモリ目安"
                    )

                    HStack(spacing: 8) {
                        Button {
                            Task { await probe.applyPreset(preset) }
                        } label: {
                            Label("適用", systemImage: "wand.and.stars")
                                .font(.caption.weight(.semibold))
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                        .disabled(probe.isPreparingModel || speechModels.isPreparing || fullDuplex.isDownloading)

                        Button {
                            editingPreset = preset
                        } label: {
                            Label("編集", systemImage: "pencil")
                                .font(.caption)
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)

                        Spacer()

                        Button(role: .destructive) {
                            presetStore.delete(id: preset.id)
                        } label: {
                            Image(systemName: "trash")
                                .font(.caption)
                        }
                        .buttonStyle(.borderless)
                    }
                }
                .padding(.vertical, 4)
            }

            Button(role: .destructive) {
                presetStore.resetToDefaults()
            } label: {
                Label("初期プリセットに戻す", systemImage: "arrow.counterclockwise")
                    .font(.caption)
            }
        } header: {
            Text("おすすめプリセット（編集・追加可能）")
        } footer: {
            Text("プリセットは自由に編集・新規作成できます。未保存のモデルは適用時に自動でダウンロード・設定されます。")
        }
    }

    @ViewBuilder
    private var llmSections: some View {
        Section {
            if !probe.modelStatus.isEmpty {
                Text(probe.modelStatus)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }

            if probe.installedModels.isEmpty {
                Text("GGUFモデルがまだ保存されていません。下のHugging Face検索またはスターターモデルから取得できます。")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            } else {
                Picker("並び替え", selection: $savedLLMSort) {
                    ForEach(SavedLLMSort.allCases) { sort in
                        Text(sort.rawValue).tag(sort)
                    }
                }

                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 6) {
                        ForEach(GGUFQuantFilter.allCases) { filter in
                            Button {
                                savedLLMQuantFilter = filter
                            } label: {
                                Text(filter.shortLabel)
                                    .font(.caption.weight(.medium))
                                    .padding(.horizontal, 10)
                                    .padding(.vertical, 5)
                                    .background(
                                        savedLLMQuantFilter == filter
                                            ? Color.teal
                                            : Color(.secondarySystemFill),
                                        in: Capsule()
                                    )
                                    .foregroundStyle(
                                        savedLLMQuantFilter == filter
                                            ? Color.white
                                            : Color.primary
                                    )
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
                .padding(.vertical, 2)

                if displayedInstalledModels.isEmpty {
                    Label("「\(savedLLMQuantFilter.shortLabel)」に一致する保存済みLLMがありません。", systemImage: "line.3.horizontal.decrease.circle")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
            }

            ForEach(displayedInstalledModels) { model in
                let isLoaded = probe.loadedModelID == model.id
                let isSelected = probe.activeModelID == model.id
                VStack(alignment: .leading, spacing: 8) {
                    HStack(alignment: .top) {
                        Text(model.name)
                            .font(.subheadline.weight(.semibold))
                            .lineLimit(2)
                        Spacer(minLength: 8)
                        if isLoaded {
                            StatusBadge(text: "ロード済", color: .green)
                        } else if isSelected {
                            StatusBadge(text: "選択中", color: .blue)
                        }
                    }

                    HStack(spacing: 6) {
                        Text(modelBytes(model.size))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        if let params = model.parameterBadge {
                            StatusBadge(text: params, color: .purple)
                        }
                        if let quant = model.quantTag {
                            StatusBadge(text: quant, color: .teal)
                        }
                        StatusBadge(
                            text: model.fit.label,
                            color: model.fit == .comfortable ? .green : (model.fit == .tight ? .orange : .red)
                        )
                        if isLoaded, let arch = probe.loadedArchitecture {
                            StatusBadge(text: arch, color: .indigo)
                        }
                    }

                    FastResponseFitView(
                        candidateBytes: ModelMemoryEstimator.llmMemoryBytes(fileSize: model.size, kvQuantized: kvCacheQuantized),
                        otherModelsBytes: probe.estimatedASRBytes + probe.estimatedTTSBytes,
                        limitBytes: memorySnapshot.processLimit
                    )

                    HStack(spacing: 10) {
                        if isLoaded {
                            Button(role: .destructive) {
                                Task { await probe.unloadModel() }
                            } label: {
                                Label("メモリから解放", systemImage: "eject")
                                    .font(.caption.weight(.medium))
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                            .disabled(probe.isPreparingModel)
                        } else {
                            Button {
                                Task { await probe.selectModel(model) }
                            } label: {
                                Label("このモデルをロード", systemImage: "play.fill")
                                    .font(.caption.weight(.medium))
                            }
                            .buttonStyle(.borderedProminent)
                            .controlSize(.small)
                            .disabled(probe.isPreparingModel)
                        }
                    }
                }
                .padding(.vertical, 4)
                .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                    Button(role: .destructive) {
                        Task { await probe.deleteModel(model) }
                    } label: {
                        Label("削除", systemImage: "trash")
                    }
                    .disabled(probe.isPreparingModel)
                }
            }
        } header: {
            Text("保存済みLLM（左スワイプで削除）")
        }

        if !probe.installedProjectors.isEmpty {
            Section {
                ForEach(probe.installedProjectors) { proj in
                    let isSelected = probe.activeProjectorID == proj.id
                    VStack(alignment: .leading, spacing: 6) {
                        HStack {
                            Text(proj.name)
                                .font(.subheadline.weight(.medium))
                                .lineLimit(2)
                            Spacer()
                            if isSelected {
                                StatusBadge(text: "設定中", color: .purple)
                            }
                        }
                        Text(modelBytes(proj.size))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        HStack(spacing: 10) {
                            if isSelected {
                                Button(role: .destructive) {
                                    Task { await probe.selectProjector(nil) }
                                } label: {
                                    Label("解除", systemImage: "xmark.circle")
                                        .font(.caption.weight(.medium))
                                }
                                .buttonStyle(.bordered)
                                .controlSize(.small)
                                .disabled(probe.isPreparingModel)
                            } else {
                                Button {
                                    Task { await probe.selectProjector(proj) }
                                } label: {
                                    Label("このプロジェクタを使う", systemImage: "waveform.badge.plus")
                                        .font(.caption.weight(.medium))
                                }
                                .buttonStyle(.borderedProminent)
                                .controlSize(.small)
                                .disabled(probe.isPreparingModel)
                            }
                        }
                    }
                    .padding(.vertical, 2)
                    .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                        Button(role: .destructive) {
                            Task { await probe.deleteModel(proj) }
                        } label: {
                            Label("削除", systemImage: "trash")
                        }
                        .disabled(probe.isPreparingModel)
                    }
                }
            } header: {
                Text("音声プロジェクタ mmproj（左スワイプで削除）")
            } footer: {
                Text("設定後に対象LLMをロードすると、会話タブで「LLMへ直接音声入力（ASRをスキップ）」を切り替えられます。")
            }
        }

        Section("LLMを追加") {
            NavigationLink {
                HubBrowser(probe: probe)
            } label: {
                Label("Hugging Faceでモデルを検索", systemImage: "magnifyingglass")
            }

            Button {
                startImport(.llm)
            } label: {
                Label("ファイルからGGUFを読み込む", systemImage: "folder")
            }
            .disabled(probe.isPreparingModel)
        }
    }

    @ViewBuilder
    private var asrSections: some View {
        Section("音声認識（ASR）") {
            if !speechModels.status.isEmpty {
                Text(speechModels.status)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }

            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text("iPhone標準（オンデバイス）")
                        .font(.subheadline.weight(.semibold))
                    Text("追加ダウンロード不要・省メモリ")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                if speechModels.transcriptionModel == nil {
                    StatusBadge(text: "使用中", color: .teal)
                } else {
                    Button("使う") {
                        speechModels.useAppleRecognition()
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .disabled(speechModels.isPreparing)
                }
            }
            .padding(.vertical, 2)

            ForEach(speechModels.installedWhisperModels) { model in
                let isSelected = speechModels.transcriptionModel == model.id
                let isLoaded = isSelected && speechModels.isASRLoaded
                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Text(model.displayName)
                            .font(.subheadline.weight(.semibold))
                        Spacer()
                        if isLoaded {
                            StatusBadge(text: "ロード済", color: .green)
                        } else if isSelected {
                            StatusBadge(text: "選択中", color: .blue)
                        }
                    }
                    HStack(spacing: 8) {
                        StatusBadge(
                            text: model.isEnglishOnly ? "英語専用" : "多言語対応",
                            color: model.isEnglishOnly ? .orange : .teal
                        )
                        Text(model.repository)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                        if model.size > 0 {
                            Text(modelBytes(model.size))
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                    FastResponseFitView(
                        candidateBytes: ModelMemoryEstimator.asrMemoryBytes(modelLabel: model.id, installedSize: model.size),
                        otherModelsBytes: probe.estimatedLLMBytes + probe.estimatedTTSBytes,
                        limitBytes: memorySnapshot.processLimit
                    )
                    HStack(spacing: 10) {
                        if isLoaded {
                            Button(role: .destructive) {
                                speechModels.unloadASR()
                            } label: {
                                Label("メモリから解放", systemImage: "eject")
                                    .font(.caption.weight(.medium))
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                            .disabled(speechModels.isPreparing)
                        } else {
                            Button {
                                Task { await speechModels.selectInstalledWhisper(model) }
                            } label: {
                                Label("ロードして使う", systemImage: "play.fill")
                                    .font(.caption.weight(.medium))
                            }
                            .buttonStyle(.borderedProminent)
                            .controlSize(.small)
                            .disabled(speechModels.isPreparing)
                        }
                    }
                }
                .padding(.vertical, 4)
                .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                    Button(role: .destructive) {
                        speechModels.deleteInstalledWhisper(model)
                    } label: {
                        Label("削除", systemImage: "trash")
                    }
                    .disabled(speechModels.isPreparing)
                }
            }
        }

        Section {
            NavigationLink {
                WhisperHubBrowser(
                    models: speechModels,
                    otherModelsBytes: probe.estimatedLLMBytes + probe.estimatedTTSBytes
                )
            } label: {
                Label("Hugging FaceでWhisperKitを検索", systemImage: "magnifyingglass")
            }
            .disabled(speechModels.isPreparing)
        } header: {
            Text("WhisperKitモデルを追加")
        } footer: {
            Text("WhisperKit は Core ML / Apple Neural Engine (ANE) に最適化されており、CPU・GPUの負荷を抑えながらオフラインで高精度・高速に認識できるためおすすめです。")
        }
    }

    @ViewBuilder
    private var ttsSections: some View {
        Section("音声合成（TTS）") {
            if !speechModels.status.isEmpty {
                Text(speechModels.status)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }

            ForEach(SynthesisEngine.allCases) { engine in
                let isSelected = speechModels.synthesisEngine == engine
                let isLoaded = isSelected && (engine.isBuiltIn || speechModels.isTTSLoaded)
                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Text(engine.rawValue)
                            .font(.subheadline.weight(.semibold))
                        Spacer()
                        if isLoaded {
                            StatusBadge(text: engine.isBuiltIn ? "使用中" : "ロード済", color: engine.isBuiltIn ? .teal : .green)
                        } else if isSelected {
                            StatusBadge(text: "選択中", color: .blue)
                        }
                    }

                    Text(engine.subtitle)
                        .font(.caption)
                        .foregroundStyle(.secondary)

                    FastResponseFitView(
                        candidateBytes: ModelMemoryEstimator.ttsMemoryBytes(engine: engine),
                        otherModelsBytes: probe.estimatedASRBytes + probe.estimatedLLMBytes,
                        limitBytes: memorySnapshot.processLimit
                    )

                    HStack(spacing: 10) {
                        if isLoaded && !engine.isBuiltIn {
                            Button(role: .destructive) {
                                speechModels.unloadTTS()
                            } label: {
                                Label("メモリから解放", systemImage: "eject")
                                    .font(.caption.weight(.medium))
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                            .disabled(speechModels.isPreparing)
                        } else if !isLoaded {
                            Button {
                                Task { await speechModels.prepareSynthesis(engine) }
                            } label: {
                                Label(engine.isBuiltIn ? "切り替える" : "取得してロード", systemImage: engine.isBuiltIn ? "checkmark" : "arrow.down.circle.fill")
                                    .font(.caption.weight(.medium))
                            }
                            .buttonStyle(.borderedProminent)
                            .controlSize(.small)
                            .disabled(
                                speechModels.isPreparing
                                || (engine == .pocketClone && !speechModels.hasClonedVoice)
                                || (engine == .irodoriV5 && speechModels.installedIrodoriModels.isEmpty)
                                || (engine == .irodoriCoreML && speechModels.installedCoreMLModels.isEmpty)
                            )
                        }
                    }
                    if engine == .irodoriCoreML && speechModels.installedCoreMLModels.isEmpty {
                        Text("下の「Irodori-TTS Core ML（超高速）」セクションから PDD2 等を取得すると選択できます。")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                    if engine == .irodoriV5 && speechModels.installedIrodoriModels.isEmpty {
                        Text("下の「Irodori-TTS v5（GGUF）」セクションからモデルを取得すると選択できます。")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                }
                .padding(.vertical, 4)
            }
        }

        Section("Irodori-TTS Core ML（超高速・ANE / DeNA PDD2）") {
            IrodoriCoreMLManagementView(speechModels: speechModels)
        }

        Section("Irodori-TTS v5（GGUF / speech.cpp v0.20）") {
            NavigationLink {
                IrodoriModelBrowser(speechModels: speechModels)
            } label: {
                Label("Hugging Face から Irodori GGUF を探す", systemImage: "magnifyingglass")
                    .font(.subheadline.weight(.medium))
            }

            Button {
                startImport(.irodoriGGUF)
            } label: {
                Label("ローカルの .gguf をインポート", systemImage: "folder.badge.plus")
                    .font(.subheadline)
            }
            .disabled(speechModels.isPreparing)

            if speechModels.installedIrodoriModels.isEmpty {
                Text("まだ Irodori-TTS の GGUF モデルが保存されていません。sakasegawa/Irodori-TTS-v5-Small-GGUF の Q4_K (約1.1GB) がおすすめです。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else {
                ForEach(speechModels.installedIrodoriModels) { model in
                    let isActive = (speechModels.synthesisEngine == .irodoriV5 && speechModels.activeIrodoriModelID == model.id)
                    let isLoaded = isActive && speechModels.isIrodoriLoaded
                    VStack(alignment: .leading, spacing: 6) {
                        HStack(spacing: 6) {
                            Text(model.name)
                                .font(.subheadline.weight(.semibold))
                                .lineLimit(2)
                            Spacer(minLength: 4)
                            if isLoaded {
                                StatusBadge(text: "ロード済", color: .green)
                            } else if isActive {
                                StatusBadge(text: "選択中", color: .blue)
                            }
                        }

                        HStack(spacing: 8) {
                            Text(modelBytes(model.size))
                                .font(.caption.monospacedDigit())
                                .foregroundStyle(.secondary)
                            if let quant = model.quantTag {
                                StatusBadge(text: quant, color: .secondary)
                            }
                            if model.isPDD {
                                StatusBadge(text: "PDD 蒸留", color: .orange)
                            } else if model.isMeanFlow {
                                StatusBadge(text: "MeanFlow 高速", color: .orange)
                            }
                            if model.isSref {
                                StatusBadge(text: "Sref 声クローン", color: .purple)
                            }
                            Text(model.fit.label)
                                .font(.caption2)
                                .foregroundStyle(model.fit.color)
                        }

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
                            } else {
                                Button {
                                    Task { await speechModels.selectIrodoriModel(model) }
                                } label: {
                                    Label("ロードして使用", systemImage: "play.fill")
                                        .font(.caption.weight(.semibold))
                                }
                                .buttonStyle(.borderedProminent)
                                .controlSize(.small)
                                .disabled(speechModels.isPreparing)
                            }

                            Spacer()

                            Button(role: .destructive) {
                                Task { await speechModels.deleteIrodoriModel(model) }
                            } label: {
                                Image(systemName: "trash")
                                    .font(.caption)
                            }
                            .buttonStyle(.borderless)
                            .disabled(speechModels.isPreparing)
                        }
                    }
                    .padding(.vertical, 4)
                }
            }

            IrodoriTTSSettingsView(speechModels: speechModels) {
                startImport(.irodoriRefVoice)
            }
        }

        Section("ボイスクローニング（英語 / PocketTTS）") {
            Button {
                startImport(.pocketVoice)
            } label: {
                Label("声を複製する（音声 / PocketTTS .bin）", systemImage: "waveform.badge.plus")
            }
            .disabled(speechModels.isPreparing)

            if speechModels.hasClonedVoice {
                Label("複製音声データ登録済み", systemImage: "checkmark.circle.fill")
                    .font(.caption)
                    .foregroundStyle(.green)
            }

            Text("PocketTTSの複製音声は英語用です。自分の声、または利用許諾のある音声を選んでください。")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }
}

// MARK: - Connection Tab

private struct ConnectionTab: View {
    @ObservedObject var probe: AudioProbe
    @ObservedObject var speechModels: SpeechModelStore
    @State private var showPCGuide = false

    var body: some View {
        Form {
            ROSConnectionSection(rosBridge: probe.rosBridge)

            Section("PC連携サーバー（USB / Wi-Fi :8765）") {
                HStack {
                    Circle()
                        .fill(probe.isRunning ? Color.green : Color.secondary.opacity(0.4))
                        .frame(width: 10, height: 10)
                    LabeledContent("状態", value: probe.status)
                }
                if probe.sseClientCount > 0 {
                    LabeledContent("リアルタイムJSON受信クライアント", value: "\(probe.sseClientCount) 台接続中")
                }
                ConnectionButton(probe: probe)
                Toggle("同一Wi-Fiからの接続も許可する", isOn: $probe.allowWiFiAccess)
                Toggle("PC側でTTSを行う（iPhoneのTTSをロードしない）", isOn: $probe.skipDeviceTTSForUSB)
                    .disabled(probe.isStandaloneBusy)
                Text("ON にすると iPhone の TTS を解放して LLM メモリを節約し、会話結果の JSON を HTTP / SSE および ROS 2 へ配信します。")
                    .font(.caption)
                    .foregroundStyle(.secondary)

                if probe.isRunning {
                    USBConnectionGuideCard(probe: probe)
                } else {
                    DisclosureGroup("PC側で行う手順・共有メニューを確認", isExpanded: $showPCGuide) {
                        USBConnectionGuideCard(probe: probe)
                    }
                    .font(.caption.weight(.medium))
                }
            }

            if !probe.history.isEmpty || !probe.transcript.isEmpty || !probe.reply.isEmpty {
                Section("直近の連携会話ログ") {
                    if !probe.transcript.isEmpty {
                        LabeledContent("認識", value: probe.transcript)
                    }
                    if !probe.reply.isEmpty {
                        LabeledContent("応答", value: probe.reply)
                    }
                    Button(role: .destructive) {
                        probe.resetConversation()
                    } label: {
                        Label("会話履歴をリセット（\(probe.history.count)ターン）", systemImage: "trash")
                    }
                }
            }
        }
        .navigationTitle("接続")
    }
}

private struct PipelineControlSection: View {
    @ObservedObject var probe: AudioProbe
    @AppStorage("memory.managementMode") private var memoryModeRaw = MemoryManagementMode.fastResponse.rawValue
    @AppStorage("conversation.directAudioInput") private var directAudioInput = false
    @AppStorage(LLMGenerationSettings.contextSizeTokensKey) private var contextSizeTokens = LLMGenerationSettings.defaultContextSizeTokens
    @AppStorage(LLMGenerationSettings.thinkingEnabledKey) private var thinkingEnabled = false
    @AppStorage(LLMGenerationSettings.thinkingBudgetTokensKey) private var thinkingBudgetTokens = LLMGenerationSettings.defaultThinkingBudgetTokens
    @AppStorage(LLMGenerationSettings.maxResponseTokensKey) private var maxResponseTokens = LLMGenerationSettings.defaultMaxResponseTokens
    @AppStorage(LLMGenerationSettings.temperatureKey) private var temperature = LLMSamplingPreset.natural.values.temperature
    @State private var showModeGuide = false
    @State private var showInferenceSettings = false

    private var memoryMode: MemoryManagementMode {
        MemoryManagementMode.resolve(memoryModeRaw)
    }

    var body: some View {
        Section("メモリ・実行モード") {
            CombinedMemoryBarView(
                asrBytes: probe.estimatedASRBytes,
                llmBytes: probe.estimatedLLMBytes,
                ttsBytes: probe.estimatedTTSBytes,
                snapshot: DeviceMemorySnapshot.capture(),
                isSequentialOffload: probe.shouldOffloadBetweenStages
            )
            VStack(alignment: .leading, spacing: 6) {
                ConversationBudgetView(budget: probe.conversationBudget)
                if let loadedCtx = probe.loadedContextSize, loadedCtx != contextSizeTokens {
                    HStack {
                        Label("ロード中: ctx \(loadedCtx) → 設定: \(contextSizeTokens)", systemImage: "arrow.triangle.2.circlepath")
                            .font(.caption2)
                            .foregroundStyle(.orange)
                        Spacer()
                        Button("再ロード") {
                            Task { await probe.loadActiveLLM() }
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.mini)
                        .disabled(probe.isPreparingModel || probe.isStandaloneBusy)
                    }
                }
            }

            Picker("実行モード", selection: $memoryModeRaw) {
                ForEach(MemoryManagementMode.allCases) { mode in
                    Text(mode.label).tag(mode.rawValue)
                }
            }
            .pickerStyle(.segmented)
            .disabled(probe.isStandaloneBusy)

            DisclosureGroup("モードの解説", isExpanded: $showModeGuide) {
                HStack(alignment: .top, spacing: 8) {
                    Image(systemName: memoryMode == .fastResponse ? "bolt.fill" : "brain.head.profile")
                        .foregroundStyle(memoryMode == .fastResponse ? .green : .purple)
                        .padding(.top, 2)
                    Text(memoryMode.description)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                .padding(.vertical, 2)
            }
            .font(.caption.weight(.medium))

            if probe.loadedLLMSupportsAudio || probe.activeProjectorID != nil {
                Toggle("LLMへ直接音声入力（ASRをスキップ）", isOn: $directAudioInput)
                    .disabled(probe.isStandaloneBusy)
                Text("音声対応 mmproj を使って ASR なしで直接応答します（最大30秒）。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Toggle("思考モード（Thinking）", isOn: $thinkingEnabled)
                .disabled(probe.isStandaloneBusy)
            Text(
                thinkingEnabled
                    ? String(format: "ON（思考 +%d / 応答 %d トークン ・ 温度 %.2f）", thinkingBudgetTokens, maxResponseTokens, temperature)
                    : String(format: "OFF（高速 ・ 応答 %d トークン ・ 温度 %.2f）", maxResponseTokens, temperature)
            )
            .font(.caption)
            .foregroundStyle(.secondary)

            DisclosureGroup("推論・思考トークン・サンプラー設定", isExpanded: $showInferenceSettings) {
                LLMInferenceSettingsContent(includeThinkingToggle: false)
            }
            .font(.caption.weight(.medium))
            .disabled(probe.isStandaloneBusy)
        }

        Section("Web検索ツール（DuckDuckGo・APIキー不要）") {
            WebSearchSettingsContent(detectedDialect: probe.loadedToolDialect)
                .disabled(probe.isStandaloneBusy)
        }
    }
}

// MARK: - Shared Controls

private struct USBConnectionGuideCard: View {
    @ObservedObject var probe: AudioProbe
    @State private var copiedCommand: String?
    @State private var showBridgeUsage = false

    private var primaryBaseURL: String {
        if probe.allowWiFiAccess, let ip = probe.wifiIPAddress, !ip.isEmpty {
            return "http://\(ip):8765"
        }
        return "http://127.0.0.1:8765"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 6) {
                Image(systemName: "desktopcomputer")
                    .foregroundStyle(Color.accentColor)
                Text("PC連携ガイド（アプリ単体完結・リポジトリ不要）")
                    .font(.caption.weight(.bold))
                Spacer()
                if copiedCommand != nil {
                    StatusBadge(text: "コピー済", color: .green)
                }
            }

            if probe.allowWiFiAccess, let ip = probe.wifiIPAddress, !ip.isEmpty {
                stepRow(
                    number: "Wi-Fi",
                    title: "同一Wi-FiのPCブラウザから開く（USB不要）",
                    command: "http://\(ip):8765"
                )
            }

            stepRow(
                number: "USB",
                title: "USBケーブル接続時はPC側でポート転送を起動 → http://127.0.0.1:8765",
                command: "iproxy 8765 8765"
            )

            stepRow(
                number: "JSON",
                title: "リアルタイムJSON受信（SSE・既存プログラムから直接読む場合）",
                command: "curl -N \(primaryBaseURL)/events"
            )

            stepRow(
                number: "最新",
                title: "直近ターンのJSONを取得（履歴は /history.json）",
                command: "curl \(primaryBaseURL)/latest.json"
            )

            Divider()

            VStack(alignment: .leading, spacing: 8) {
                Label("PC用受信スクリプト（bridge.py）の取り出し・使い方", systemImage: "doc.badge.gearshape")
                    .font(.caption.weight(.bold))

                Text("PC側に受信プログラムがまだ無い場合に、iPhoneアプリから直接取り出してPC上で実行できるPython 3スクリプトです（標準ライブラリのみで動作・任意利用）。")
                    .font(.caption2)
                    .foregroundStyle(.secondary)

                VStack(alignment: .leading, spacing: 3) {
                    Text("取り出し方（どれでもOK）:")
                        .font(.caption2.weight(.semibold))
                    Text("・下の「bridge.py を共有」で AirDrop / ファイル保存してPCへ渡す")
                    Text("・PCのブラウザで \(primaryBaseURL) を開き「bridge.py 取得」を押す")
                    Text("・PCのターミナルで下の curl コマンドを実行して取得する")
                }
                .font(.caption2)
                .foregroundStyle(.secondary)

                stepRow(
                    number: "取得",
                    title: "PCのターミナルから直接ダウンロードする場合",
                    command: "curl -O \(primaryBaseURL)/bridge.py"
                )

                HStack(spacing: 8) {
                    if let bridgeURL = LocalHTTPBridge.writeShareFile(
                        named: "bridge.py",
                        content: LocalHTTPBridge.bridgePythonScript
                    ) {
                        ShareLink(item: bridgeURL) {
                            Label("bridge.py を共有", systemImage: "square.and.arrow.up")
                                .font(.caption2.weight(.semibold))
                                .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                    }

                    if let historyURL = LocalHTTPBridge.writeShareFile(
                        named: "talkwithai_history.json",
                        content: LocalHTTPBridge.exportHistoryJSON(probe.history)
                    ) {
                        ShareLink(item: historyURL) {
                            Label("会話JSONを書き出す", systemImage: "doc.text")
                                .font(.caption2.weight(.semibold))
                                .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                    }
                }

                DisclosureGroup("取り出した bridge.py の使い方（PC側コマンド例）", isExpanded: $showBridgeUsage) {
                    VStack(alignment: .leading, spacing: 8) {
                        stepRow(
                            number: "保存",
                            title: "標準出力＋最新応答をJSONファイルへ毎回上書き保存",
                            command: "python3 bridge.py --url \(primaryBaseURL) --json-file latest_reply.json"
                        )
                        stepRow(
                            number: "VOICEVOX",
                            title: "PCのVOICEVOX Engineでそのまま読み上げる（speaker番号は変更可）",
                            command: "python3 bridge.py --url \(primaryBaseURL) --voicevox http://127.0.0.1:50021 --speaker 1"
                        )
                        stepRow(
                            number: "ROS 2",
                            title: "PCのROS 2環境（rclpy）で /talk_with_ai/reply へ配信する",
                            command: "python3 bridge.py --url \(primaryBaseURL) --ros2"
                        )
                    }
                    .padding(.top, 4)
                }
                .font(.caption2.weight(.semibold))
            }

            Text(
                probe.skipDeviceTTSForUSB
                    ? "PC側TTSモード ON：iPhoneで話すか POST /api/chat へ送ると、TTSをスキップして JSON イベントのみ即座に配信します。"
                    : "iPhone単体で話した会話も、サーバー開始中ならリアルタイムで /events・/latest.json へ配信されます。"
            )
            .font(.caption2)
            .foregroundStyle(.secondary)
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color(.secondarySystemBackground), in: RoundedRectangle(cornerRadius: 10))
    }

    private func stepRow(number: String, title: String, command: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("[\(number)] \(title)")
                .font(.caption2.weight(.semibold))
                .foregroundStyle(.primary)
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
                .accessibilityLabel("コマンドをコピー")
            }
            .padding(6)
            .background(Color(.tertiarySystemBackground), in: RoundedRectangle(cornerRadius: 6))
        }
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
                  systemImage: probe.isRunning ? "stop.circle.fill" : "play.circle.fill")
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

struct LLMDownloadQueueCard: View {
    @ObservedObject var probe: AudioProbe

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            if let progress = probe.downloadProgress {
                DownloadStatusView(progress: progress)

                HStack(spacing: 8) {
                    if probe.isDownloadPaused {
                        Button {
                            probe.resumeDownload()
                        } label: {
                            Label("再開", systemImage: "play.fill")
                                .font(.caption.weight(.semibold))
                                .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                    } else {
                        Button {
                            probe.pauseDownload()
                        } label: {
                            Label("一時停止", systemImage: "pause.fill")
                                .font(.caption.weight(.semibold))
                                .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                    }

                    Button(role: .destructive) {
                        probe.cancelAndDeleteDownload()
                    } label: {
                        Label("中止して削除", systemImage: "trash.fill")
                            .font(.caption.weight(.semibold))
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }
            }

            if !probe.downloadQueue.isEmpty {
                Divider()
                Text("次にダウンロード待機中（\(probe.downloadQueue.count)件）")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                ForEach(probe.downloadQueue) { queued in
                    HStack(spacing: 8) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(queued.name)
                                .font(.caption.weight(.medium))
                                .lineLimit(1)
                            Text(modelBytes(queued.size))
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        Button(role: .destructive) {
                            probe.removeFromDownloadQueue(queued)
                        } label: {
                            Image(systemName: "xmark.circle.fill")
                                .foregroundStyle(.secondary)
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("\(queued.name) をキューから削除")
                    }
                }
            }
        }
        .padding(.vertical, 2)
    }
}

struct DownloadStatusView: View {
    let progress: ModelDownloadProgress

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if !progress.title.isEmpty {
                Text(progress.title)
                    .font(.subheadline.weight(.semibold))
                    .lineLimit(2)
            }

            if let fraction = progress.fraction {
                ProgressView(value: fraction) {
                    Text(progress.phase)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                } currentValueLabel: {
                    Text(fraction.formatted(.percent.precision(.fractionLength(0))))
                        .font(.caption.weight(.semibold))
                        .monospacedDigit()
                }
            } else {
                HStack(spacing: 10) {
                    ProgressView()
                    Text(progress.phase)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }

            if let total = progress.total {
                LabeledContent("受信済み", value: "\(modelBytes(progress.received)) / \(modelBytes(total))")
                    .font(.caption)
            } else if progress.received > 0 {
                LabeledContent("受信済み", value: modelBytes(progress.received))
                    .font(.caption)
            }

            if let rate = progress.bytesPerSecond, rate > 0 {
                let perSecond = modelBytes(Int64(rate))
                LabeledContent("転送速度", value: "\(perSecond)/秒")
                    .font(.caption)
            }

            if let remaining = progress.secondsRemaining {
                let estimate = Date().addingTimeInterval(remaining)
                let seconds = Int(ceil(remaining))
                LabeledContent("残り時間", value: Duration.seconds(seconds).formatted(.units()))
                    .font(.caption)
                LabeledContent("完了予定", value: estimate.formatted(date: .omitted, time: .shortened))
                    .font(.caption)
            } else if let fraction = progress.fraction {
                LabeledContent("完了予定", value: fraction >= 1 ? "受信完了・準備中" : "転送速度を測定中")
                    .font(.caption)
            }
        }
        .padding(.vertical, 4)
    }
}

func modelBytes(_ count: Int64) -> String {
    ByteCountFormatter.string(fromByteCount: count, countStyle: .file)
}

/// Multi-speaker reference slot picker shown when multi-speaker cache is enabled.
/// Lets users assign any registered reference voice to 話者1 / 話者2 (/ 話者3) and switch with one tap.
private struct MultiSpeakerSlotsView: View {
    @ObservedObject var speechModels: SpeechModelStore
    let isDisabled: Bool
    @State private var slotIDs: [String] = IrodoriCoreMLEngine.loadSpeakerSlotIDs()

    private var slotCount: Int {
        max(2, IrodoriCoreMLEngine.maxCachedSpeakers)
    }

    private func normalizedSlotIDs() -> [String] {
        var ids = slotIDs
        let available = speechModels.irodoriReferenceItems.map { $0.id.uuidString }
        while ids.count < slotCount {
            let fallback = available.first(where: { !ids.contains($0) }) ?? available.first ?? ""
            ids.append(fallback)
        }
        return Array(ids.prefix(slotCount))
    }

    private func item(for id: String) -> IrodoriReferenceItem? {
        speechModels.irodoriReferenceItems.first(where: { $0.id.uuidString == id })
    }

    var body: some View {
        let currentSlots = normalizedSlotIDs()
        VStack(alignment: .leading, spacing: 6) {
            ForEach(0..<slotCount, id: \.self) { index in
                let assignedID = currentSlots[index]
                let assignedItem = item(for: assignedID)
                let isActive = (speechModels.activeIrodoriReferenceID?.uuidString == assignedID) && UserDefaults.standard.bool(forKey: IrodoriSynthesisConfig.useReferenceVoiceKey)

                HStack(spacing: 8) {
                    Button {
                        if let assignedItem {
                            Task { await speechModels.selectIrodoriReference(assignedItem) }
                        }
                    } label: {
                        HStack(spacing: 4) {
                            Image(systemName: isActive ? "checkmark.circle.fill" : "circle")
                                .foregroundStyle(isActive ? .teal : .secondary)
                            Text("話者\(index + 1)")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(isActive ? .teal : .primary)
                        }
                    }
                    .buttonStyle(.plain)
                    .disabled(isDisabled || assignedItem == nil)

                    Spacer()

                    Menu {
                        ForEach(speechModels.irodoriReferenceItems) { candidate in
                            Button {
                                var updated = normalizedSlotIDs()
                                updated[index] = candidate.id.uuidString
                                slotIDs = updated
                                IrodoriCoreMLEngine.saveSpeakerSlotIDs(updated)
                                Task { await speechModels.selectIrodoriReference(candidate) }
                            } label: {
                                if candidate.id.uuidString == assignedID {
                                    Label(candidate.name, systemImage: "checkmark")
                                } else {
                                    Text(candidate.name)
                                }
                            }
                        }
                    } label: {
                        HStack(spacing: 4) {
                            Text(assignedItem?.name ?? "未割当")
                                .font(.caption.weight(.medium))
                            Image(systemName: "chevron.up.chevron.down")
                                .font(.caption2)
                        }
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4)
                        .background(Color.secondary.opacity(0.12), in: Capsule())
                    }
                    .disabled(isDisabled || speechModels.irodoriReferenceItems.isEmpty)
                }
            }
        }
        .padding(.top, 4)
        .onAppear {
            let normalized = normalizedSlotIDs()
            slotIDs = normalized
            IrodoriCoreMLEngine.saveSpeakerSlotIDs(normalized)
        }
    }
}

/// Isolated real-time microphone level meter so 15Hz updates do not re-render ConversationTab.
private struct LiveMicLevelBarView: View {
    @ObservedObject var meters: LiveAudioMeterState
    let tint: Color

    var body: some View {
        HStack(spacing: 8) {
            GeometryReader { geo in
                ZStack(alignment: .leading) {
                    Capsule()
                        .fill(Color.secondary.opacity(0.18))
                    Capsule()
                        .fill(tint)
                        .frame(width: max(4, geo.size.width * CGFloat(meters.inputLevel)))
                        .animation(.linear(duration: 0.06), value: meters.inputLevel)
                }
            }
            .frame(height: 8)

            Text(String(format: "床 %.0fdB", meters.noiseFloorDB))
                .font(.caption2.monospacedDigit())
                .foregroundStyle(.secondary)
                .frame(width: 58, alignment: .trailing)
        }
    }
}

/// Real-time animated waveform bar displayed persistently in the conversation tab
/// (stays flat during silence so the UI never jumps up and down, and observes isolated `LiveAudioMeterState`).
private struct LivePlaybackWaveformView: View {
    @ObservedObject var meters: LiveAudioMeterState
    let forceSpeaking: Bool
    let tint: Color

    @State private var history: [Float] = Array(repeating: 0.0, count: 24)

    private var isSpeaking: Bool {
        meters.isPlayingTTSAudio || forceSpeaking
    }

    var body: some View {
        HStack(alignment: .center, spacing: 3) {
            ForEach(Array(history.enumerated()), id: \.offset) { idx, val in
                let centerDistance = abs(Float(idx) - Float(history.count - 1) / 2.0) / (Float(history.count) / 2.0)
                let envelope = max(0.35, 1.0 - centerDistance * 0.55)
                let activeVal = isSpeaking ? val : 0
                let barHeight = max(3.0, CGFloat(activeVal * envelope) * 24.0)
                Capsule()
                    .fill(isSpeaking ? tint.opacity(0.45 + Double(activeVal) * 0.55) : Color.secondary.opacity(0.28))
                    .frame(width: 3, height: barHeight)
            }
        }
        .frame(maxWidth: .infinity)
        .frame(height: 26)
        .padding(.horizontal, 10)
        .padding(.vertical, 4)
        .background((isSpeaking ? tint.opacity(0.08) : Color.secondary.opacity(0.06)), in: RoundedRectangle(cornerRadius: 8))
        .onChange(of: meters.playbackAudioLevel) { _, newValue in
            var next = history
            next.removeFirst()
            next.append(max(0.0, min(1.0, newValue)))
            withAnimation(.linear(duration: 0.05)) {
                history = next
            }
        }
        .onChange(of: isSpeaking) { _, speaking in
            if !speaking {
                withAnimation(.easeOut(duration: 0.18)) {
                    history = Array(repeating: 0.0, count: 24)
                }
            }
        }
    }
}
