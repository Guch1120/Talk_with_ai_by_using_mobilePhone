import SwiftUI

struct PresetEditorSheet: View {
    @Environment(\.dismiss) private var dismiss

    private let existingID: String?
    private let onSave: (RecommendedPreset) -> Void

    @State private var title: String
    @State private var badge: String
    @State private var subtitle: String
    @State private var isFullDuplex: Bool
    @State private var haruEngineRaw: String
    @State private var llmRepository: String
    @State private var llmPreferredQuant: String
    @State private var useWhisperASR: Bool
    @State private var whisperRepository: String
    @State private var whisperFolder: String
    @State private var ttsEngine: SynthesisEngine
    @State private var irodoriRepository: String
    @State private var irodoriPreferredQuant: String
    @State private var recommendedMode: MemoryManagementMode
    @State private var estimatedMemoryMB: Int

    init(preset: RecommendedPreset?, onSave: @escaping (RecommendedPreset) -> Void) {
        self.existingID = preset?.id
        self.onSave = onSave
        _title = State(initialValue: preset?.title ?? "マイプリセット")
        _badge = State(initialValue: preset?.badge ?? "カスタム")
        _subtitle = State(initialValue: preset?.subtitle ?? "お気に入りのモデル構成です。")
        _estimatedMemoryMB = State(initialValue: Int((preset?.estimatedMemoryBytes ?? 2_000 * 1_048_576) / 1_048_576))

        switch preset?.kind {
        case let .fullDuplex(engineRaw):
            _isFullDuplex = State(initialValue: true)
            _haruEngineRaw = State(initialValue: engineRaw)
            _llmRepository = State(initialValue: "unsloth/Qwen3-4B-GGUF")
            _llmPreferredQuant = State(initialValue: "q4_k_m")
            _useWhisperASR = State(initialValue: false)
            _whisperRepository = State(initialValue: "argmaxinc/whisperkit-coreml")
            _whisperFolder = State(initialValue: "openai_whisper-small")
            _ttsEngine = State(initialValue: .kokoroJapanese)
            _irodoriRepository = State(initialValue: "sakasegawa/Irodori-TTS-v5-Small-GGUF")
            _irodoriPreferredQuant = State(initialValue: "q4_k")
            _recommendedMode = State(initialValue: .fastResponse)
        case let .pipeline(spec):
            _isFullDuplex = State(initialValue: false)
            _haruEngineRaw = State(initialValue: "mlx")
            _llmRepository = State(initialValue: spec.llmRepository)
            _llmPreferredQuant = State(initialValue: spec.llmPreferredQuant)
            _useWhisperASR = State(initialValue: spec.whisperVariant != nil)
            _whisperRepository = State(initialValue: spec.whisperRepository ?? "argmaxinc/whisperkit-coreml")
            _whisperFolder = State(initialValue: spec.whisperFolder ?? "openai_whisper-small")
            _ttsEngine = State(initialValue: spec.ttsEngine)
            _irodoriRepository = State(initialValue: spec.irodoriRepository ?? "sakasegawa/Irodori-TTS-v5-Small-GGUF")
            _irodoriPreferredQuant = State(initialValue: spec.irodoriPreferredQuant ?? "q4_k")
            _recommendedMode = State(initialValue: spec.recommendedMode)
        case nil:
            _isFullDuplex = State(initialValue: false)
            _haruEngineRaw = State(initialValue: "mlx")
            _llmRepository = State(initialValue: "unsloth/Qwen3-4B-GGUF")
            _llmPreferredQuant = State(initialValue: "q4_k_m")
            _useWhisperASR = State(initialValue: false)
            _whisperRepository = State(initialValue: "argmaxinc/whisperkit-coreml")
            _whisperFolder = State(initialValue: "openai_whisper-small")
            _ttsEngine = State(initialValue: .irodoriV5)
            _irodoriRepository = State(initialValue: "sakasegawa/Irodori-TTS-v5-Small-GGUF")
            _irodoriPreferredQuant = State(initialValue: "q4_k")
            _recommendedMode = State(initialValue: .fastResponse)
        }
    }

    var body: some View {
        NavigationStack {
            Form {
                Section("基本情報") {
                    TextField("プリセット名", text: $title)
                    TextField("バッジ（例: iPhone 16 / お気に入り）", text: $badge)
                    TextField("説明", text: $subtitle, axis: .vertical)
                        .lineLimit(2...4)
                    Stepper("メモリ目安: \(estimatedMemoryMB) MB", value: $estimatedMemoryMB, in: 400...8000, step: 100)
                }

                Section("会話アーキテクチャ") {
                    Picker("方式", selection: $isFullDuplex) {
                        Text("ASR + LLM + TTS").tag(false)
                        Text("Full-Duplex (Haru)").tag(true)
                    }
                    .pickerStyle(.segmented)
                }

                if isFullDuplex {
                    Section("Full-Duplex 設定") {
                        Picker("Haru エンジン", selection: $haruEngineRaw) {
                            Text("MLX").tag("mlx")
                            Text("speech.cpp").tag("speechcpp")
                        }
                        .pickerStyle(.segmented)
                    }
                } else {
                    Section("LLM（Hugging Face GGUF リポジトリ）") {
                        TextField("例: unsloth/Qwen3-4B-GGUF", text: $llmRepository)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                        TextField("推奨量子化（例: q4_k_m, iq4_xs）", text: $llmPreferredQuant)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                    }

                    Section("ASR（音声認識）") {
                        Toggle("WhisperKit を使用する", isOn: $useWhisperASR)
                        if useWhisperASR {
                            TextField("Whisper リポジトリ", text: $whisperRepository)
                                .textInputAutocapitalization(.never)
                                .autocorrectionDisabled()
                            TextField("フォルダ名（例: openai_whisper-small）", text: $whisperFolder)
                                .textInputAutocapitalization(.never)
                                .autocorrectionDisabled()
                        } else {
                            Text("iPhone 標準のオンデバイス音声認識を使用します。")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }

                    Section("TTS（音声合成）") {
                        Picker("TTS エンジン", selection: $ttsEngine) {
                            ForEach(SynthesisEngine.allCases) { engine in
                                Text(engine.rawValue).tag(engine)
                            }
                        }
                        if ttsEngine == .irodoriV5 {
                            TextField("Irodori GGUF リポジトリ", text: $irodoriRepository)
                                .textInputAutocapitalization(.never)
                                .autocorrectionDisabled()
                            TextField("推奨量子化（例: q4_k, q8_0）", text: $irodoriPreferredQuant)
                                .textInputAutocapitalization(.never)
                                .autocorrectionDisabled()
                        }
                    }

                    Section("メモリ管理モード") {
                        Picker("推奨モード", selection: $recommendedMode) {
                            ForEach(MemoryManagementMode.allCases) { mode in
                                Text(mode.label).tag(mode)
                            }
                        }
                        .pickerStyle(.segmented)
                    }
                }
            }
            .navigationTitle(existingID == nil ? "新規プリセット" : "プリセット編集")
            .keyboardDismissToolbar()
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("キャンセル") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("保存") {
                        save()
                    }
                    .disabled(title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
        }
    }

    private func save() {
        let trimmedTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedBadge = badge.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedSubtitle = subtitle.trimmingCharacters(in: .whitespacesAndNewlines)
        let kind: RecommendedPreset.Kind
        if isFullDuplex {
            kind = .fullDuplex(engineRawValue: haruEngineRaw)
        } else {
            let spec = RecommendedPreset.PipelineSpec(
                llmRepository: llmRepository.trimmingCharacters(in: .whitespacesAndNewlines),
                llmPreferredQuant: llmPreferredQuant.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
                whisperRepository: useWhisperASR ? whisperRepository.trimmingCharacters(in: .whitespacesAndNewlines) : nil,
                whisperFolder: useWhisperASR ? whisperFolder.trimmingCharacters(in: .whitespacesAndNewlines) : nil,
                ttsEngine: ttsEngine,
                irodoriRepository: ttsEngine == .irodoriV5 ? irodoriRepository.trimmingCharacters(in: .whitespacesAndNewlines) : nil,
                irodoriPreferredQuant: ttsEngine == .irodoriV5 ? irodoriPreferredQuant.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() : nil,
                recommendedMode: recommendedMode
            )
            kind = .pipeline(spec)
        }
        let preset = RecommendedPreset(
            id: existingID ?? "custom-" + UUID().uuidString,
            title: trimmedTitle.isEmpty ? "カスタムプリセット" : trimmedTitle,
            badge: trimmedBadge.isEmpty ? "カスタム" : trimmedBadge,
            subtitle: trimmedSubtitle,
            estimatedMemoryBytes: Int64(estimatedMemoryMB) * 1_048_576,
            kind: kind
        )
        onSave(preset)
        dismiss()
    }
}
