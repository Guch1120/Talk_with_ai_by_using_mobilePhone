import SwiftUI
import Translation

struct HubBrowser: View {
    @ObservedObject var probe: AudioProbe
    @State private var query = ""
    @State private var sortOrder: HubSortOrder = .downloads
    @State private var taskFilter: LLMTaskFilter = .all
    @State private var styleFilter: LLMStyleFilter = .all
    @State private var parameterFilter: LLMParameterFilter = .all
    @State private var quantFilter: GGUFQuantFilter = .all
    @State private var repositories: [HubRepository] = []
    @State private var message: String?
    @State private var loading = false

    private var displayedRepositories: [HubRepository] {
        repositories.filter { parameterFilter.matches($0) && quantFilter.matchesRepository($0) }
    }

    private let quickTags: [(label: String, query: String)] = [
        ("Gemma 4", "gemma-4"),
        ("Qwen3", "qwen3"),
        ("LFM2", "lfm2"),
        ("Phi-4", "phi-4-mini"),
        ("Llama 3.2", "llama-3.2"),
        ("SmolLM3", "smollm3"),
        ("QAT", "qat"),
        ("無検閲", "abliterated"),
        ("日本語", "japanese")
    ]

    var body: some View {
        List {
            Section("クイック検索タグ") {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        ForEach(quickTags, id: \.label) { tag in
                            Button {
                                query = tag.query
                                Task { await search() }
                            } label: {
                                Text(tag.label)
                                    .font(.caption.weight(.medium))
                                    .padding(.horizontal, 10)
                                    .padding(.vertical, 5)
                                    .background(
                                        query.localizedCaseInsensitiveContains(tag.query)
                                            ? Color.accentColor
                                            : Color(.secondarySystemFill),
                                        in: Capsule()
                                    )
                                    .foregroundStyle(
                                        query.localizedCaseInsensitiveContains(tag.query)
                                            ? Color.white
                                            : Color.primary
                                    )
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .padding(.vertical, 2)
                }
            }

            Section("絞り込み・並び替え") {
                Picker("用途", selection: $taskFilter) {
                    ForEach(LLMTaskFilter.allCases) { filter in
                        Text(filter.label).tag(filter)
                    }
                }
                .pickerStyle(.segmented)

                Picker("種類・タグ", selection: $styleFilter) {
                    ForEach(LLMStyleFilter.allCases) { style in
                        Text(style.label).tag(style)
                    }
                }
                .pickerStyle(.segmented)

                VStack(alignment: .leading, spacing: 6) {
                    Text("パラメータ数（サイズ目安）")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 6) {
                            ForEach(LLMParameterFilter.allCases) { filter in
                                Button {
                                    parameterFilter = filter
                                } label: {
                                    Text(filter.label)
                                        .font(.caption.weight(.medium))
                                        .padding(.horizontal, 10)
                                        .padding(.vertical, 5)
                                        .background(
                                            parameterFilter == filter
                                                ? Color.accentColor
                                                : Color(.secondarySystemFill),
                                            in: Capsule()
                                        )
                                        .foregroundStyle(
                                            parameterFilter == filter
                                                ? Color.white
                                                : Color.primary
                                        )
                                }
                                .buttonStyle(.plain)
                            }
                        }
                    }
                }
                .padding(.vertical, 2)

                VStack(alignment: .leading, spacing: 6) {
                    Text("量子化（圧縮方式・詳細画面にも自動適用）")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 6) {
                            ForEach(GGUFQuantFilter.allCases) { filter in
                                Button {
                                    quantFilter = filter
                                } label: {
                                    Text(filter.shortLabel)
                                        .font(.caption.weight(.medium))
                                        .padding(.horizontal, 10)
                                        .padding(.vertical, 5)
                                        .background(
                                            quantFilter == filter
                                                ? Color.teal
                                                : Color(.secondarySystemFill),
                                            in: Capsule()
                                        )
                                        .foregroundStyle(
                                            quantFilter == filter
                                                ? Color.white
                                                : Color.primary
                                        )
                                }
                                .buttonStyle(.plain)
                            }
                        }
                    }
                }
                .padding(.vertical, 2)

                Picker("並び替え", selection: $sortOrder) {
                    ForEach(HubSortOrder.allCases) { order in
                        Text(order.label).tag(order)
                    }
                }
            }

            if probe.downloadProgress != nil || !probe.downloadQueue.isEmpty {
                Section("ダウンロード・キュー") {
                    LLMDownloadQueueCard(probe: probe)
                }
            }

            Section {
                if loading {
                    HStack(spacing: 10) {
                        ProgressView()
                        Text("Hugging Faceを検索中...")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    }
                }
                if let message {
                    Label(message, systemImage: "info.circle")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                } else if !loading, !repositories.isEmpty, displayedRepositories.isEmpty {
                    Label("「\(parameterFilter.label)」に一致するモデルが現在の検索結果に見つかりません。検索語を変えるか「すべて」に戻してください。", systemImage: "line.3.horizontal.decrease.circle")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
                ForEach(displayedRepositories) { repository in
                    NavigationLink {
                        HubRepositoryDetailView(
                            repository: repository,
                            probe: probe,
                            initialQuantFilter: quantFilter
                        )
                    } label: {
                        HubRepositoryRow(repository: repository)
                    }
                }
            } header: {
                let baseTitle = query.trimmingCharacters(in: .whitespaces).isEmpty ? sortOrder.label : "検索結果（\(sortOrder.label)）"
                let filters = [
                    parameterFilter == .all ? nil : parameterFilter.label,
                    quantFilter == .all ? nil : quantFilter.shortLabel
                ].compactMap { $0 }.joined(separator: "・")
                Text(filters.isEmpty ? "\(baseTitle) (\(displayedRepositories.count)件)" : "\(baseTitle) ・ \(filters) (\(displayedRepositories.count)件)")
            }
        }
        .navigationTitle("Hugging Face LLM")
        .navigationBarTitleDisplayMode(.inline)
        .searchable(text: $query, placement: .navigationBarDrawer(displayMode: .always), prompt: "例: gemma-4, qwen3, lfm2, qat, abliterated")
        .textInputAutocapitalization(.never)
        .autocorrectionDisabled()
        .onSubmit(of: .search) { Task { await search() } }
        .onChange(of: sortOrder) { _, _ in Task { await search() } }
        .onChange(of: taskFilter) { _, _ in Task { await search() } }
        .onChange(of: styleFilter) { _, _ in Task { await search() } }
        .onChange(of: parameterFilter) { _, _ in Task { await search() } }
        .onChange(of: quantFilter) { _, _ in Task { await search() } }
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button("検索") { Task { await search() } }
                    .disabled(loading)
            }
        }
        .task {
            if repositories.isEmpty {
                await search()
            }
        }
    }

    private func search() async {
        loading = true
        message = nil
        defer { loading = false }
        do {
            repositories = try await HuggingFaceCatalog.search(
                query,
                sort: sortOrder,
                taskFilter: taskFilter,
                styleFilter: styleFilter,
                parameterFilter: parameterFilter,
                quantFilter: quantFilter
            )
            if repositories.isEmpty {
                message = "公開GGUFの検索結果がありません"
            }
        } catch {
            if !Task.isCancelled {
                message = error.localizedDescription
            }
        }
    }
}

struct HubRepositoryRow: View {
    let repository: HubRepository

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(repository.id)
                .font(.subheadline.weight(.semibold))
                .lineLimit(2)

            HStack(spacing: 12) {
                Label(HuggingFaceCatalog.compactCount(repository.downloads), systemImage: "arrow.down.circle")
                Label(HuggingFaceCatalog.compactCount(repository.likes), systemImage: "heart")
                if let date = repository.shortModifiedDate {
                    Label(date, systemImage: "clock")
                }
            }
            .font(.caption)
            .foregroundStyle(.secondary)

            HStack(spacing: 6) {
                if let params = repository.parameterBadge {
                    Text(params)
                        .font(.caption2.weight(.semibold))
                        .padding(.horizontal, 7)
                        .padding(.vertical, 2)
                        .background(Color.purple.opacity(0.14), in: Capsule())
                        .foregroundStyle(Color.purple)
                }
                if let tag = repository.pipelineTag {
                    Text(tag)
                        .font(.caption2.weight(.medium))
                        .padding(.horizontal, 7)
                        .padding(.vertical, 2)
                        .background(Color.accentColor.opacity(0.12), in: Capsule())
                        .foregroundStyle(Color.accentColor)
                }
            }
        }
        .padding(.vertical, 2)
    }
}

private struct HubRepositoryDetailView: View {
    enum Tab: String, CaseIterable, Identifiable {
        case files = "ファイル"
        case readme = "モデル説明"
        var id: String { rawValue }
    }

    let repository: HubRepository
    @ObservedObject var probe: AudioProbe
    @State private var selectedTab: Tab = .files
    @State private var quantFilter: GGUFQuantFilter
    @State private var fileSort: GGUFFileSort = .sizeAsc

    init(repository: HubRepository, probe: AudioProbe, initialQuantFilter: GGUFQuantFilter = .all) {
        self.repository = repository
        self.probe = probe
        self._quantFilter = State(initialValue: initialQuantFilter)
    }
    @State private var files: [HubModelFile] = []
    @State private var filesLoading = false
    @State private var filesMessage: String?
    @State private var readmeText: String?
    @State private var translatedReadmeText: String?
    @State private var showTranslatedReadme = false
    @State private var isTranslatingReadme = false
    @State private var translationProgressText = ""
    @State private var translationError: String?
    @State private var translationConfig: TranslationSession.Configuration?
    @State private var readmeLoading = false
    @State private var readmeError: String?
    @State private var showQuantGuide = false

    private var projectorFiles: [HubModelFile] {
        files.filter(\.isProjector).sorted { $0.size < $1.size }
    }

    private var displayedFiles: [HubModelFile] {
        let filtered = files.filter { !$0.isProjector && quantFilter.matches($0) }
        switch fileSort {
        case .sizeAsc:
            return filtered.sorted { $0.size < $1.size }
        case .sizeDesc:
            return filtered.sorted { $0.size > $1.size }
        case .nameAsc:
            return filtered.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            Picker("表示", selection: $selectedTab) {
                ForEach(Tab.allCases) { tab in
                    Text(tab.rawValue).tag(tab)
                }
            }
            .pickerStyle(.segmented)
            .padding(.horizontal)
            .padding(.vertical, 8)
            .background(Color(.systemGroupedBackground))

            if selectedTab == .files {
                filesContent
            } else {
                readmeContent
            }
        }
        .navigationTitle(repository.id.split(separator: "/").last.map(String.init) ?? repository.id)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if let webURL = HuggingFaceCatalog.webURL(for: repository.id) {
                ToolbarItem(placement: .topBarTrailing) {
                    Link(destination: webURL) {
                        Image(systemName: "safari")
                    }
                    .accessibilityLabel("Hugging Faceで開く")
                }
            }
        }
        .task {
            await loadFiles()
        }
        .onChange(of: selectedTab) { _, tab in
            if tab == .readme, readmeText == nil, readmeError == nil, !readmeLoading {
                Task { await loadReadme() }
            }
        }
    }

    private var filesContent: some View {
        let memSnapshot = DeviceMemorySnapshot.capture()
        let otherModelsBytes = probe.estimatedASRBytes + probe.estimatedTTSBytes
        let kvQuantized = UserDefaults.standard.object(forKey: "llm.kvCacheQuantized") as? Bool ?? true

        return List {
            Section {
                VStack(alignment: .leading, spacing: 6) {
                    Text(repository.id)
                        .font(.subheadline.weight(.semibold))
                    HStack(spacing: 12) {
                        Label(HuggingFaceCatalog.compactCount(repository.downloads), systemImage: "arrow.down.circle")
                        Label(HuggingFaceCatalog.compactCount(repository.likes), systemImage: "heart")
                        if let date = repository.shortModifiedDate {
                            Label(date, systemImage: "clock")
                        }
                    }
                    .font(.caption)
                    .foregroundStyle(.secondary)
                }
                if let size = probe.freeStorage {
                    LabeledContent("端末の空き容量", value: modelBytes(size))
                }
                LabeledContent(
                    "現在のASR+TTS推定メモリ",
                    value: modelBytes(otherModelsBytes)
                )
                .font(.caption)
            }

            if probe.downloadProgress != nil || !probe.downloadQueue.isEmpty {
                Section("ダウンロード・キュー") {
                    LLMDownloadQueueCard(probe: probe)
                }
            }

            if !probe.modelStatus.isEmpty {
                Section("ステータス") {
                    Text(probe.modelStatus)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
            }

            Section {
                DisclosureGroup("どれを選べばいい？（量子化・mmprojガイド）", isExpanded: $showQuantGuide) {
                    VStack(alignment: .leading, spacing: 8) {
                        Text("• Q4_K_M / Q4（4bit）: 迷ったらこれ。軽さと賢さのバランスが最も良く、iPhoneで実用的です。")
                        Text("• IQ4（特殊4bit）: 通常4bitよりさらに省メモリ。空きメモリが厳しい端末向け。")
                        Text("• Q5 / Q6 / Q8: より高品質ですがメモリ消費が増えます。余裕がある端末向け。")
                        Text("• Q2 / Q3 / IQ2: 極小ですが日本語が不自然になりやすいです。")
                        Text("• F16 / BF16 / F32: 未圧縮の巨大版。メインLLMではiPhone非推奨ですが、mmproj（音声・画像プロジェクタ）では F16 / BF16 が標準のおすすめです。")
                        Text("• QAT: 圧縮による劣化を抑える学習を行った高品質版です。")
                    }
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .padding(.vertical, 4)
                }
                .font(.subheadline.weight(.medium))
            }

            if !projectorFiles.isEmpty {
                Section {
                    ForEach(projectorFiles) { file in
                        let isInstalled = probe.installedProjectors.contains { $0.id == file.name }
                        let isQueued = probe.isQueuedOrDownloading(file)
                        let guide = file.friendlyQuantSummary
                        VStack(alignment: .leading, spacing: 6) {
                            HStack {
                                Text(file.name)
                                    .font(.subheadline.weight(.medium))
                                    .lineLimit(2)
                                Spacer()
                                if isInstalled {
                                    StatusBadge(text: "保存済", color: .green)
                                } else if isQueued {
                                    StatusBadge(text: probe.activeDownloadFile?.id == file.id ? "DL中" : "待機中", color: .blue)
                                }
                            }
                            HStack(spacing: 6) {
                                Text(modelBytes(file.size))
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                StatusBadge(text: guide.badge, color: guide.isRecommended ? .teal : .secondary)
                            }
                            Text(guide.description)
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                            Button {
                                probe.enqueueDownload(file)
                            } label: {
                                Label(
                                    isQueued
                                        ? "キューに追加済み"
                                        : (probe.activeDownloadFile != nil
                                            ? "キューに追加"
                                            : (isInstalled ? "再ダウンロード" : "プロジェクタをダウンロード")),
                                    systemImage: probe.activeDownloadFile != nil ? "text.badge.plus" : "waveform.badge.plus"
                                )
                                .font(.caption.weight(.semibold))
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                            .disabled(isQueued)
                        }
                        .padding(.vertical, 2)
                    }
                } header: {
                    Text("音声・マルチモーダル用プロジェクタ (mmproj)")
                } footer: {
                    Text("Gemma 4 などの音声対応モデルと一緒にダウンロードしてモデルタブで設定すると、ASRを通さずに音声を直接LLMへ入力できます。")
                }
            }

            Section("GGUFファイル") {
                if !files.isEmpty {
                    Picker("量子化フィルタ", selection: $quantFilter) {
                        ForEach(GGUFQuantFilter.allCases) { filter in
                            Text(filter.label).tag(filter)
                        }
                    }
                    Picker("並び替え", selection: $fileSort) {
                        ForEach(GGUFFileSort.allCases) { sort in
                            Text(sort.label).tag(sort)
                        }
                    }
                }

                if filesLoading {
                    ProgressView("ファイル一覧を取得中...")
                } else if let filesMessage {
                    Text(filesMessage)
                        .foregroundStyle(.secondary)
                } else if !files.isEmpty && displayedFiles.isEmpty {
                    Text("選択した量子化フィルタに一致するファイルがありません。「すべて」に切り替えてください。")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }

                ForEach(displayedFiles) { file in
                    let isInstalled = probe.installedModels.contains { $0.id == file.name }
                    let isQueued = probe.isQueuedOrDownloading(file)
                    let estMem = ModelMemoryEstimator.llmMemoryBytes(fileSize: file.size, kvQuantized: kvQuantized)
                    let guide = file.friendlyQuantSummary
                    VStack(alignment: .leading, spacing: 8) {
                        Text(file.name)
                            .font(.subheadline.weight(.medium))
                            .lineLimit(2)

                        HStack(spacing: 6) {
                            Text(modelBytes(file.size))
                                .font(.caption)
                                .foregroundStyle(.secondary)

                            StatusBadge(text: guide.badge, color: guide.isRecommended ? .green : .secondary)

                            if let quant = file.quantTag {
                                StatusBadge(text: quant, color: .indigo)
                            }
                            if file.isQAT {
                                StatusBadge(text: "QAT", color: .purple)
                            }
                            if isInstalled {
                                StatusBadge(text: "保存済", color: .green)
                            } else if isQueued {
                                StatusBadge(text: probe.activeDownloadFile?.id == file.id ? "DL中" : "待機中", color: .blue)
                            }
                        }

                        Text(guide.description)
                            .font(.caption2)
                            .foregroundStyle(.secondary)

                        FastResponseFitView(
                            candidateBytes: estMem,
                            otherModelsBytes: otherModelsBytes,
                            limitBytes: memSnapshot.processLimit
                        )

                        Button {
                            probe.enqueueDownload(file)
                        } label: {
                            Label(
                                isQueued
                                    ? "キューに追加済み"
                                    : (probe.activeDownloadFile != nil
                                        ? "次にダウンロード（キューに追加）"
                                        : (isInstalled ? "再ダウンロード" : "ダウンロード")),
                                systemImage: probe.activeDownloadFile != nil ? "text.badge.plus" : "arrow.down.circle.fill"
                            )
                            .font(.subheadline.weight(.medium))
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                        .disabled(isQueued)
                    }
                    .padding(.vertical, 4)
                }
            }
        }
    }

    private var readmeContent: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                if readmeLoading {
                    HStack(spacing: 10) {
                        ProgressView()
                        Text("モデル説明 (README.md) を読み込み中...")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                } else if let readmeError {
                    Label(readmeError, systemImage: "doc.text.magnifyingglass")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                } else if let readmeText {
                    HStack(spacing: 10) {
                        if isTranslatingReadme {
                            ProgressView()
                                .controlSize(.small)
                            Text(translationProgressText.isEmpty ? "日本語に翻訳中..." : translationProgressText)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        } else if showTranslatedReadme, translatedReadmeText != nil {
                            Button {
                                showTranslatedReadme = false
                            } label: {
                                Label("原文を表示", systemImage: "doc.plaintext")
                                    .font(.caption.weight(.semibold))
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)

                            StatusBadge(text: "日本語翻訳", color: .green)
                        } else {
                            Button {
                                triggerReadmeTranslation()
                            } label: {
                                Label("日本語に翻訳（端末内）", systemImage: "translate")
                                    .font(.caption.weight(.semibold))
                            }
                            .buttonStyle(.borderedProminent)
                            .controlSize(.small)
                        }
                        Spacer()
                    }

                    if let translationError {
                        Label(translationError, systemImage: "exclamationmark.triangle")
                            .font(.caption)
                            .foregroundStyle(.orange)
                    }

                    MarkdownDocumentView(
                        markdown: (showTranslatedReadme ? translatedReadmeText : nil) ?? readmeText
                    )
                }
            }
            .padding()
        }
        .background(Color(.systemBackground))
        .translationTask(translationConfig) { session in
            await performReadmeTranslation(using: session)
        }
    }

    private func triggerReadmeTranslation() {
        if translatedReadmeText != nil {
            showTranslatedReadme = true
            return
        }
        translationError = nil
        if translationConfig == nil {
            translationConfig = TranslationSession.Configuration(
                source: Locale.Language(identifier: "en"),
                target: Locale.Language(identifier: "ja")
            )
        } else {
            translationConfig?.invalidate()
        }
    }

    private func performReadmeTranslation(using session: TranslationSession) async {
        guard let source = readmeText, !source.isEmpty else { return }
        await MainActor.run {
            isTranslatingReadme = true
            translationProgressText = "翻訳パックを確認中..."
            translationError = nil
        }
        defer {
            Task { @MainActor in
                isTranslatingReadme = false
                translationProgressText = ""
            }
        }

        do {
            try await session.prepareTranslation()
        } catch {
            await MainActor.run {
                translationError = "翻訳パックを準備できませんでした。iPhoneの「設定 → 一般 → 言語と地域 → 翻訳言語」で英語・日本語をダウンロードしてください。（\(error.localizedDescription)）"
            }
            return
        }

        let blocks = Self.splitMarkdownForTranslation(source)
        let translatableIndices = blocks.indices.filter { blocks[$0].translatable }.prefix(50)
        var translated = blocks.map(\.text)
        let total = translatableIndices.count
        guard total > 0 else {
            await MainActor.run {
                translatedReadmeText = source
                showTranslatedReadme = true
            }
            return
        }

        let chunkSize = 10
        var completed = 0
        var succeededAny = false
        var lastError: Error?

        let indexArray = Array(translatableIndices)
        var start = 0
        while start < indexArray.count {
            let end = min(start + chunkSize, indexArray.count)
            let slice = indexArray[start..<end]
            let requests = slice.map { idx in
                TranslationSession.Request(
                    sourceText: String(blocks[idx].text.prefix(800)),
                    clientIdentifier: String(idx)
                )
            }
            await MainActor.run {
                translationProgressText = "日本語に翻訳中... (\(completed)/\(total))"
            }
            do {
                let responses = try await session.translations(from: requests)
                for response in responses {
                    if let id = response.clientIdentifier, let idx = Int(id), idx < translated.count {
                        translated[idx] = response.targetText
                        succeededAny = true
                    }
                }
            } catch {
                lastError = error
            }
            completed += slice.count
            let partial = translated.joined(separator: "\n")
            await MainActor.run {
                if succeededAny {
                    translatedReadmeText = partial
                    showTranslatedReadme = true
                }
            }
            start = end
        }

        if !succeededAny, let lastError {
            await MainActor.run {
                translationError = "翻訳に失敗しました。iPhoneの「設定 → 一般 → 言語と地域 → 翻訳言語」で英語・日本語をダウンロードしてください。（\(lastError.localizedDescription)）"
            }
        }
    }

    private static func splitMarkdownForTranslation(_ markdown: String) -> [(text: String, translatable: Bool)] {
        let lines = markdown.components(separatedBy: .newlines)
        var result: [(String, Bool)] = []
        var inCodeBlock = false
        var paragraphBuffer: [String] = []

        func isTranslatableText(_ text: String) -> Bool {
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard trimmed.count >= 4 else { return false }
            if trimmed.hasPrefix("http://") || trimmed.hasPrefix("https://")
                || trimmed.hasPrefix("![") || trimmed.hasPrefix("[![")
                || trimmed.hasPrefix("<") || trimmed.hasPrefix("---") {
                return false
            }
            // Only translate lines that actually contain ASCII letters (skip pure numbers/symbols/Japanese).
            return trimmed.unicodeScalars.contains { ($0.value >= 65 && $0.value <= 90) || ($0.value >= 97 && $0.value <= 122) }
        }

        func flushParagraph() {
            guard !paragraphBuffer.isEmpty else { return }
            let joined = paragraphBuffer.joined(separator: "\n")
            result.append((joined, isTranslatableText(joined)))
            paragraphBuffer.removeAll()
        }

        for line in lines {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("```") {
                flushParagraph()
                inCodeBlock.toggle()
                result.append((line, false))
                continue
            }
            if inCodeBlock {
                result.append((line, false))
                continue
            }
            if trimmed.isEmpty || trimmed.hasPrefix("|") || trimmed.hasPrefix("---") || trimmed.hasPrefix("<") || trimmed.hasPrefix("![") || trimmed.hasPrefix("[![") {
                flushParagraph()
                result.append((line, false))
            } else if trimmed.hasPrefix("#") || trimmed.hasPrefix("- ") || trimmed.hasPrefix("* ") {
                flushParagraph()
                result.append((line, isTranslatableText(trimmed)))
            } else {
                paragraphBuffer.append(line)
            }
        }
        flushParagraph()
        return result
    }

    private func loadFiles() async {
        guard files.isEmpty, !filesLoading else { return }
        filesLoading = true
        filesMessage = nil
        defer { filesLoading = false }
        do {
            files = try await HuggingFaceCatalog.files(in: repository.id)
            if files.isEmpty {
                filesMessage = "単一ファイルのGGUFが見つかりませんでした"
            }
        } catch {
            if !Task.isCancelled {
                filesMessage = error.localizedDescription
            }
        }
    }

    private func loadReadme() async {
        readmeLoading = true
        readmeError = nil
        defer { readmeLoading = false }
        do {
            let revision = files.first?.revision ?? "main"
            readmeText = try await HuggingFaceCatalog.readme(for: repository.id, revision: revision)
        } catch {
            if !Task.isCancelled {
                readmeError = error.localizedDescription
            }
        }
    }
}
