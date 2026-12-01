import SwiftUI
import Translation

struct HubBrowser: View {
    @ObservedObject var probe: AudioProbe
    @State private var query = ""
    @State private var sortOrder: HubSortOrder = .downloads
    @State private var taskFilter: LLMTaskFilter = .all
    @State private var styleFilter: LLMStyleFilter = .all
    @State private var parameterFilter: LLMParameterFilter = .all
    @State private var repositories: [HubRepository] = []
    @State private var message: String?
    @State private var loading = false

    private var displayedRepositories: [HubRepository] {
        repositories.filter { parameterFilter.matches($0) }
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

                Picker("並び替え", selection: $sortOrder) {
                    ForEach(HubSortOrder.allCases) { order in
                        Text(order.label).tag(order)
                    }
                }
            }

            if let progress = probe.downloadProgress {
                Section("ダウンロード中") {
                    DownloadStatusView(progress: progress)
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
                        HubRepositoryDetailView(repository: repository, probe: probe)
                    } label: {
                        HubRepositoryRow(repository: repository)
                    }
                }
            } header: {
                let baseTitle = query.trimmingCharacters(in: .whitespaces).isEmpty ? sortOrder.label : "検索結果（\(sortOrder.label)）"
                Text(parameterFilter == .all ? baseTitle : "\(baseTitle) ・ \(parameterFilter.label) (\(displayedRepositories.count)件)")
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
                styleFilter: styleFilter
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
    @State private var quantFilter: GGUFQuantFilter = .all
    @State private var fileSort: GGUFFileSort = .sizeAsc
    @State private var files: [HubModelFile] = []
    @State private var filesLoading = false
    @State private var filesMessage: String?
    @State private var readmeText: String?
    @State private var translatedReadmeText: String?
    @State private var showTranslatedReadme = false
    @State private var isTranslatingReadme = false
    @State private var translationError: String?
    @State private var translationConfig: TranslationSession.Configuration?
    @State private var readmeLoading = false
    @State private var readmeError: String?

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

            if let progress = probe.downloadProgress {
                Section("ダウンロード中") {
                    DownloadStatusView(progress: progress)
                }
            }

            if !probe.modelStatus.isEmpty {
                Section("ステータス") {
                    Text(probe.modelStatus)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
            }

            if !projectorFiles.isEmpty {
                Section {
                    ForEach(projectorFiles) { file in
                        let isInstalled = probe.installedProjectors.contains { $0.id == file.name }
                        VStack(alignment: .leading, spacing: 6) {
                            HStack {
                                Text(file.name)
                                    .font(.subheadline.weight(.medium))
                                    .lineLimit(2)
                                Spacer()
                                if isInstalled {
                                    StatusBadge(text: "保存済", color: .green)
                                }
                            }
                            Text(modelBytes(file.size))
                                .font(.caption)
                                .foregroundStyle(.secondary)
                            Button {
                                Task { await probe.downloadModel(file) }
                            } label: {
                                Label(isInstalled ? "再ダウンロード" : "プロジェクタをダウンロード", systemImage: "waveform.badge.plus")
                                    .font(.caption.weight(.semibold))
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                            .disabled(probe.isPreparingModel)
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
                    let estMem = ModelMemoryEstimator.llmMemoryBytes(fileSize: file.size, kvQuantized: kvQuantized)
                    VStack(alignment: .leading, spacing: 8) {
                        Text(file.name)
                            .font(.subheadline.weight(.medium))
                            .lineLimit(2)

                        HStack(spacing: 6) {
                            Text(modelBytes(file.size))
                                .font(.caption)
                                .foregroundStyle(.secondary)

                            if let quant = file.quantTag {
                                StatusBadge(text: quant, color: .indigo)
                            }
                            if file.isQAT {
                                StatusBadge(text: "QAT", color: .purple)
                            }
                            if isInstalled {
                                StatusBadge(text: "保存済", color: .green)
                            }
                        }

                        FastResponseFitView(
                            candidateBytes: estMem,
                            otherModelsBytes: otherModelsBytes,
                            limitBytes: memSnapshot.processLimit
                        )

                        Button {
                            Task { await probe.downloadModel(file) }
                        } label: {
                            Label(isInstalled ? "再ダウンロード" : "ダウンロード", systemImage: "arrow.down.circle.fill")
                                .font(.subheadline.weight(.medium))
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                        .disabled(probe.isPreparingModel)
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
                            Text("日本語に翻訳中...")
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
            translationError = nil
        }
        defer {
            Task { @MainActor in
                isTranslatingReadme = false
            }
        }

        // Split by blank lines while keeping fenced code blocks intact so markdown formatting survives.
        let blocks = Self.splitMarkdownForTranslation(source)
        var requests: [TranslationSession.Request] = []
        for (index, block) in blocks.enumerated() where block.translatable {
            requests.append(
                TranslationSession.Request(
                    sourceText: block.text,
                    clientIdentifier: String(index)
                )
            )
        }

        var translated = blocks.map(\.text)
        do {
            let responses = session.translate(batch: requests)
            for try await response in responses {
                if let id = response.clientIdentifier, let idx = Int(id), idx < translated.count {
                    translated[idx] = response.targetText
                }
            }
            let joined = translated.joined(separator: "\n")
            await MainActor.run {
                translatedReadmeText = joined
                showTranslatedReadme = true
            }
        } catch {
            await MainActor.run {
                translationError = "翻訳できませんでした: \(error.localizedDescription)"
            }
        }
    }

    private static func splitMarkdownForTranslation(_ markdown: String) -> [(text: String, translatable: Bool)] {
        let lines = markdown.components(separatedBy: .newlines)
        var result: [(String, Bool)] = []
        var inCodeBlock = false
        var paragraphBuffer: [String] = []

        func flushParagraph() {
            guard !paragraphBuffer.isEmpty else { return }
            let joined = paragraphBuffer.joined(separator: "\n")
            let trimmed = joined.trimmingCharacters(in: .whitespacesAndNewlines)
            let isNonTranslatable = trimmed.isEmpty
                || trimmed.hasPrefix("http://")
                || trimmed.hasPrefix("https://")
                || trimmed.hasPrefix("![")
                || trimmed.hasPrefix("<img")
                || trimmed.hasPrefix("---")
            result.append((joined, !isNonTranslatable))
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
            if trimmed.isEmpty || trimmed.hasPrefix("|") || trimmed.hasPrefix("---") {
                flushParagraph()
                result.append((line, false))
            } else if trimmed.hasPrefix("#") || trimmed.hasPrefix("- ") || trimmed.hasPrefix("* ") {
                flushParagraph()
                result.append((line, true))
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
