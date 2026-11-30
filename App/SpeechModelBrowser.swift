import SwiftUI
import UniformTypeIdentifiers

struct SpeechModelBrowser: View {
    @ObservedObject var models: SpeechModelStore
    @State private var repository = "argmaxinc/whisperkit-coreml"
    @State private var query = ""
    @State private var repositoryQuery = "whisperkit"
    @State private var repositories: [HubRepository] = []
    @State private var variants: [WhisperVariant] = []
    @State private var loading = false
    @State private var importingVoice = false
    @State private var message: String?

    var body: some View {
        Form {
            Section("使用中") {
                LabeledContent("音声認識", value: models.transcriptionModel ?? "iPhone標準")
                LabeledContent("音声合成", value: models.synthesisEngine.rawValue)
                if !models.status.isEmpty { Text(models.status).font(.footnote) }
                if let progress = models.progress {
                    ProgressView(value: progress)
                } else if models.isPreparing {
                    ProgressView()
                }
            }

            Section("Hugging Faceの音声認識モデル") {
                TextField("リポジトリを検索", text: $repositoryQuery)
                    .textInputAutocapitalization(.never)
                Button("Hugging Faceで検索") { Task { await searchRepositories() } }.disabled(loading)
                ForEach(repositories) { match in
                    Button(match.id) {
                        repository = match.id
                        Task { await search() }
                    }
                    .disabled(loading)
                }
                TextField("ユーザー名/リポジトリ名", text: $repository)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                Button("モデルを検索") { Task { await search() } }.disabled(loading)
                if loading { ProgressView() }
                if let message { Text(message).foregroundStyle(.secondary) }
                if !variants.isEmpty {
                    TextField("モデル名で絞り込み", text: $query)
                        .textInputAutocapitalization(.never)
                    ForEach(variants.filter { query.isEmpty || $0.folder.localizedCaseInsensitiveContains(query) }) { model in
                        Button(model.folder) { Task { await models.prepare(model) } }
                    }
                }
                Button("iPhone標準の音声認識を使う") { models.useAppleRecognition() }
            }
            .disabled(models.isPreparing)

            Section("音声合成モデル") {
                ForEach(SynthesisEngine.allCases) { engine in
                    Button(engine.rawValue) { Task { await models.prepareSynthesis(engine) } }
                }
                Button("声を複製する（音声／PocketTTS .bin）") { importingVoice = true }
                Text("PocketTTSの複製音声は英語用です。自分の声、または利用許諾のある音声を選びます。")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
            .disabled(models.isPreparing)
        }
        .navigationTitle("音声モデル")
        .fileImporter(isPresented: $importingVoice, allowedContentTypes: [.audio, .data]) { result in
            Task { await models.importClonedVoice(result) }
        }
    }

    private func searchRepositories() async {
        guard !loading else { return }
        loading = true
        defer { loading = false }
        message = nil
        repositories = []
        do {
            repositories = try await HuggingFaceCatalog.whisperRepositories(repositoryQuery)
            if repositories.isEmpty { message = "公開ASRリポジトリが見つかりません" }
        } catch {
            message = error.localizedDescription
        }
    }

    private func search() async {
        guard !loading else { return }
        loading = true
        defer { loading = false }
        message = nil
        variants = []
        do {
            variants = try await HuggingFaceCatalog.whisperVariants(in: repository.trimmingCharacters(in: .whitespaces))
            if variants.isEmpty { message = "WhisperKit形式のモデルが見つかりません" }
        } catch {
            message = error.localizedDescription
        }
    }
}
