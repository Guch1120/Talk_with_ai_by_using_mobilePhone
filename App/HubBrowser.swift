import SwiftUI

struct HubBrowser: View {
    @ObservedObject var probe: AudioProbe
    @State private var query = ""
    @State private var repositories: [HubRepository] = []
    @State private var message: String?
    @State private var loading = false

    var body: some View {
        List {
            if loading { ProgressView("検索中") }
            if let message { Text(message).foregroundStyle(.secondary) }
            ForEach(repositories) { repository in
                NavigationLink(repository.id) {
                    HubRepositoryFiles(repository: repository, probe: probe)
                }
            }
        }
        .navigationTitle("Hugging FaceのLLM")
        .searchable(text: $query, prompt: "モデル名で検索")
        .onSubmit(of: .search) { Task { await search() } }
        .toolbar {
            Button("検索") { Task { await search() } }.disabled(loading)
        }
        .task { await search() }
    }

    private func search() async {
        guard !loading else { return }
        loading = true
        message = nil
        defer { loading = false }
        do {
            repositories = try await HuggingFaceCatalog.search(query)
            if repositories.isEmpty { message = "公開GGUFの検索結果がありません" }
        } catch {
            if !Task.isCancelled { message = error.localizedDescription }
        }
    }
}

private struct HubRepositoryFiles: View {
    let repository: HubRepository
    @ObservedObject var probe: AudioProbe
    @State private var files: [HubModelFile] = []
    @State private var message: String?

    var body: some View {
        List {
            if let message {
                Text(message).foregroundStyle(.secondary)
            } else if files.isEmpty {
                ProgressView("ファイルを取得中")
            }
            if let progress = probe.downloadProgress { DownloadStatusView(progress: progress) }
            if let size = probe.freeStorage {
                LabeledContent("端末の空き容量", value: modelBytes(size))
            }
            ForEach(files) { file in
                VStack(alignment: .leading, spacing: 8) {
                    Text(file.name).font(.subheadline.weight(.medium))
                    Text(modelBytes(file.size)).font(.caption).foregroundStyle(.secondary)
                    Button("ダウンロード") { Task { await probe.downloadModel(file) } }
                        .disabled(probe.isPreparingModel)
                }
            }
            if !probe.modelStatus.isEmpty { Text(probe.modelStatus).font(.footnote) }
        }
        .navigationTitle(repository.id)
        .navigationBarTitleDisplayMode(.inline)
        .task {
            do {
                files = try await HuggingFaceCatalog.files(in: repository.id)
                if files.isEmpty { message = "単一ファイルのGGUFがありません" }
            } catch {
                if !Task.isCancelled { message = error.localizedDescription }
            }
        }
    }
}
