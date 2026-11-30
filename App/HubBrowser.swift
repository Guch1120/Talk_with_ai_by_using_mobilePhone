import SwiftUI

struct HubBrowser: View {
    @ObservedObject var probe: AudioProbe
    @State private var query = ""
    @State private var sortOrder: HubSortOrder = .downloads
    @State private var taskFilter: LLMTaskFilter = .all
    @State private var repositories: [HubRepository] = []
    @State private var message: String?
    @State private var loading = false

    var body: some View {
        List {
            Section {
                Picker("用途", selection: $taskFilter) {
                    ForEach(LLMTaskFilter.allCases) { filter in
                        Text(filter.label).tag(filter)
                    }
                }
                .pickerStyle(.segmented)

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
                }
                ForEach(repositories) { repository in
                    NavigationLink {
                        HubRepositoryDetailView(repository: repository, probe: probe)
                    } label: {
                        HubRepositoryRow(repository: repository)
                    }
                }
            } header: {
                Text(query.trimmingCharacters(in: .whitespaces).isEmpty ? sortOrder.label : "検索結果（\(sortOrder.label)）")
            }
        }
        .navigationTitle("Hugging Face LLM")
        .navigationBarTitleDisplayMode(.inline)
        .searchable(text: $query, placement: .navigationBarDrawer(displayMode: .always), prompt: "例: gemma-4, qwen2.5, lfm")
        .textInputAutocapitalization(.never)
        .autocorrectionDisabled()
        .onSubmit(of: .search) { Task { await search() } }
        .onChange(of: sortOrder) { _, _ in Task { await search() } }
        .onChange(of: taskFilter) { _, _ in Task { await search() } }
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
            repositories = try await HuggingFaceCatalog.search(query, sort: sortOrder, taskFilter: taskFilter)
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

            if let tag = repository.pipelineTag {
                Text(tag)
                    .font(.caption2.weight(.medium))
                    .padding(.horizontal, 7)
                    .padding(.vertical, 2)
                    .background(Color.accentColor.opacity(0.12), in: Capsule())
                    .foregroundStyle(Color.accentColor)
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
    @State private var files: [HubModelFile] = []
    @State private var filesLoading = false
    @State private var filesMessage: String?
    @State private var readmeText: String?
    @State private var readmeLoading = false
    @State private var readmeError: String?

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
        List {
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

            Section("GGUFファイル") {
                if filesLoading {
                    ProgressView("ファイル一覧を取得中...")
                } else if let filesMessage {
                    Text(filesMessage)
                        .foregroundStyle(.secondary)
                }

                ForEach(files) { file in
                    let isInstalled = probe.installedModels.contains { $0.id == file.name }
                    let kvQuantized = UserDefaults.standard.object(forKey: "llm.kvCacheQuantized") as? Bool ?? true
                    let memLimit = DeviceMemorySnapshot.capture().processLimit
                    let estMem = ModelMemoryEstimator.llmMemoryBytes(fileSize: file.size, kvQuantized: kvQuantized)
                    VStack(alignment: .leading, spacing: 8) {
                        Text(file.name)
                            .font(.subheadline.weight(.medium))
                            .lineLimit(2)

                        HStack(spacing: 8) {
                            Text(modelBytes(file.size))
                                .font(.caption)
                                .foregroundStyle(.secondary)

                            StatusBadge(
                                text: file.fit.label,
                                color: fitColor(file.fit)
                            )

                            if isInstalled {
                                StatusBadge(text: "保存済", color: .green)
                            }
                        }

                        ModelMemoryBar(estimatedBytes: estMem, limitBytes: memLimit, label: "ロード時メモリ目安")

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
                    MarkdownDocumentView(markdown: readmeText)
                }
            }
            .padding()
        }
        .background(Color(.systemBackground))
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

    private func fitColor(_ fit: ModelMemoryFit) -> Color {
        switch fit {
        case .comfortable: return .green
        case .tight: return .orange
        case .tooLarge: return .red
        }
    }
}
