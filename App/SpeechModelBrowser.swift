import SwiftUI
import UniformTypeIdentifiers

struct WhisperHubBrowser: View {
    @ObservedObject var models: SpeechModelStore
    var otherModelsBytes: Int64 = 0
    @State private var query = "whisperkit"
    @State private var sortOrder: HubSortOrder = .downloads
    @State private var languageFilter: ASRLanguageFilter = .all
    @State private var repositories: [HubRepository] = []
    @State private var manualRepository = "argmaxinc/whisperkit-coreml"
    @State private var loading = false
    @State private var message: String?

    var body: some View {
        List {
            if let progress = models.downloadProgress {
                Section("ダウンロード・準備中") {
                    DownloadStatusView(progress: progress)
                }
            }

            Section {
                Picker("対応言語", selection: $languageFilter) {
                    ForEach(ASRLanguageFilter.allCases) { filter in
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

            Section {
                NavigationLink {
                    WhisperRepositoryDetailView(
                        repository: HubRepository(id: manualRepository.trimmingCharacters(in: .whitespaces)),
                        models: models,
                        otherModelsBytes: otherModelsBytes
                    )
                } label: {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("公式 WhisperKit CoreML（ANE最適化）")
                            .font(.subheadline.weight(.semibold))
                        Text("argmaxinc/whisperkit-coreml")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }

                HStack {
                    TextField("owner/repo を直接入力", text: $manualRepository)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .font(.subheadline)
                    NavigationLink("開く") {
                        WhisperRepositoryDetailView(
                            repository: HubRepository(id: manualRepository.trimmingCharacters(in: .whitespaces)),
                            models: models,
                            otherModelsBytes: otherModelsBytes
                        )
                    }
                    .disabled(manualRepository.trimmingCharacters(in: .whitespaces).isEmpty)
                }
            } header: {
                Text("おすすめ・直接指定")
            } footer: {
                Text("WhisperKit は Core ML / Apple Neural Engine (ANE) 向けに最適化されており、CPU・GPU の負荷を抑えつつオフラインで高精度・高速に音声認識できます。")
            }

            Section("検索結果（\(sortOrder.label)）") {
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
                        WhisperRepositoryDetailView(
                            repository: repository,
                            models: models,
                            otherModelsBytes: otherModelsBytes
                        )
                    } label: {
                        HubRepositoryRow(repository: repository)
                    }
                }
            }
        }
        .navigationTitle("Hugging Face ASR")
        .keyboardDismissToolbar()
        .navigationBarTitleDisplayMode(.inline)
        .searchable(text: $query, placement: .navigationBarDrawer(displayMode: .always), prompt: "WhisperKitリポジトリを検索")
        .textInputAutocapitalization(.never)
        .autocorrectionDisabled()
        .onSubmit(of: .search) { Task { await searchRepositories() } }
        .onChange(of: sortOrder) { _, _ in Task { await searchRepositories() } }
        .onChange(of: languageFilter) { _, _ in Task { await searchRepositories() } }
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button("検索") { Task { await searchRepositories() } }
                    .disabled(loading)
            }
        }
        .task {
            if repositories.isEmpty {
                await searchRepositories()
            }
        }
    }

    private func searchRepositories() async {
        loading = true
        message = nil
        defer { loading = false }
        do {
            repositories = try await HuggingFaceCatalog.whisperRepositories(
                query,
                sort: sortOrder,
                languageFilter: languageFilter
            )
            if repositories.isEmpty {
                message = "公開ASRリポジトリが見つかりません"
            }
        } catch {
            if !Task.isCancelled {
                message = error.localizedDescription
            }
        }
    }
}

private struct WhisperRepositoryDetailView: View {
    enum Tab: String, CaseIterable, Identifiable {
        case variants = "モデル一覧"
        case readme = "モデル説明"
        var id: String { rawValue }
    }

    enum VariantLanguageFilter: String, CaseIterable, Identifiable {
        case multilingual = "多言語（日本語OK）"
        case englishOnly = "英語専用"
        case all = "すべて"
        var id: String { rawValue }
    }

    let repository: HubRepository
    @ObservedObject var models: SpeechModelStore
    var otherModelsBytes: Int64 = 0
    @AppStorage("conversation.language") private var conversationLanguage = "ja"
    @State private var selectedTab: Tab = .variants
    @State private var variantLanguageFilter: VariantLanguageFilter = .multilingual
    @State private var variants: [WhisperVariant] = []
    @State private var filterText = ""
    @State private var loading = false
    @State private var message: String?
    @State private var readmeText: String?
    @State private var readmeLoading = false
    @State private var readmeError: String?

    private var filteredVariants: [WhisperVariant] {
        variants.filter { variant in
            let matchesLanguage: Bool
            switch variantLanguageFilter {
            case .multilingual: matchesLanguage = !variant.isEnglishOnly
            case .englishOnly: matchesLanguage = variant.isEnglishOnly
            case .all: matchesLanguage = true
            }
            let matchesQuery = filterText.isEmpty || variant.folder.localizedCaseInsensitiveContains(filterText)
            return matchesLanguage && matchesQuery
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

            if selectedTab == .variants {
                variantsContent
            } else {
                readmeContent
            }
        }
        .navigationTitle(repository.id.split(separator: "/").last.map(String.init) ?? repository.id)
        .keyboardDismissToolbar()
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
            if conversationLanguage != "ja" {
                variantLanguageFilter = .all
            }
            await loadVariants()
        }
        .onChange(of: selectedTab) { _, tab in
            if tab == .readme, readmeText == nil, readmeError == nil, !readmeLoading {
                Task { await loadReadme() }
            }
        }
    }

    private var variantsContent: some View {
        List {
            if let progress = models.downloadProgress {
                Section("ダウンロード・ロード中") {
                    DownloadStatusView(progress: progress)
                }
            }

            if !models.status.isEmpty {
                Section("ステータス") {
                    Text(models.status)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
            }

            Section("WhisperKit バリアント") {
                if !variants.isEmpty {
                    Picker("対応言語", selection: $variantLanguageFilter) {
                        ForEach(VariantLanguageFilter.allCases) { filter in
                            Text(filter.rawValue).tag(filter)
                        }
                    }
                    .pickerStyle(.segmented)

                    TextField("バリアント名で絞り込み（例: tiny, small, turbo）", text: $filterText)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                }
                if loading {
                    ProgressView("モデル一覧を取得中...")
                } else if let message {
                    Text(message)
                        .foregroundStyle(.secondary)
                }

                ForEach(filteredVariants) { variant in
                    let isSelected = models.transcriptionModel == variant.id
                    let isLoaded = isSelected && models.isASRLoaded
                    VStack(alignment: .leading, spacing: 8) {
                        HStack {
                            Text(variant.folder)
                                .font(.subheadline.weight(.medium))
                            Spacer()
                            if isLoaded {
                                StatusBadge(text: "ロード済", color: .green)
                            } else if isSelected {
                                StatusBadge(text: "選択中", color: .blue)
                            }
                        }

                        HStack(spacing: 6) {
                            StatusBadge(
                                text: variant.isEnglishOnly ? "英語専用" : "多言語対応",
                                color: variant.isEnglishOnly ? .orange : .teal
                            )
                        }

                        FastResponseFitView(
                            candidateBytes: ModelMemoryEstimator.asrMemoryBytes(modelLabel: variant.folder, installedSize: nil),
                            otherModelsBytes: otherModelsBytes,
                            limitBytes: DeviceMemorySnapshot.capture().processLimit
                        )

                        Button {
                            Task { await models.prepare(variant) }
                        } label: {
                            Label(isLoaded ? "再ロード" : "ダウンロードしてロード", systemImage: "arrow.down.circle.fill")
                                .font(.subheadline.weight(.medium))
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                        .disabled(models.isPreparing)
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

    private func loadVariants() async {
        guard variants.isEmpty, !loading else { return }
        loading = true
        message = nil
        defer { loading = false }
        do {
            variants = try await HuggingFaceCatalog.whisperVariants(in: repository.id)
            if variants.isEmpty {
                message = "WhisperKit形式のモデルが見つかりません"
            }
        } catch {
            if !Task.isCancelled {
                message = error.localizedDescription
            }
        }
    }

    private func loadReadme() async {
        readmeLoading = true
        readmeError = nil
        defer { readmeLoading = false }
        do {
            readmeText = try await HuggingFaceCatalog.readme(for: repository.id)
        } catch {
            if !Task.isCancelled {
                readmeError = error.localizedDescription
            }
        }
    }
}
