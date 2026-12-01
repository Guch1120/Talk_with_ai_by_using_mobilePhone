import SwiftUI

struct ComponentBenchmarkView: View {
    enum Target: String, CaseIterable, Identifiable {
        case asr = "ASR単体"
        case llm = "LLM単体"
        case tts = "TTS単体"
        var id: String { rawValue }
    }

    @ObservedObject var probe: AudioProbe
    @ObservedObject var speechModels: SpeechModelStore
    @State private var selectedTarget: Target = .llm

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
    @State private var isRunningLLM = false
    @State private var isRecordingDirectAudio = false
    @State private var llmResultText = ""
    @State private var llmElapsedMs: Double?
    @State private var llmError: String?

    // TTS test state
    @State private var ttsInput = "こんにちは、iPhoneのオンデバイスAIとKokoroのテストです。Gemma 4やLLMの読み上げを確認します。"
    @State private var isRunningTTS = false
    @State private var ttsSpokenText = ""
    @State private var ttsElapsedMs: Double?
    @State private var ttsWavBytes: Int?
    @State private var ttsError: String?

    private let quickLLMPrompts: [(label: String, prompt: String)] = [
        ("しりとり", "しりとりをしよう！私から言うね。「りんご」"),
        ("自己紹介", "ロボットの会話AIとして、日本語で2文以内で自己紹介して。"),
        ("英単語テスト", "iPhoneで動くGemma 4とWhisperの利点を短く教えて。"),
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
        .navigationBarTitleDisplayMode(.inline)
    }

    private var isAnyBusy: Bool {
        isRecordingASR || isRunningASR || isRunningLLM || isRecordingDirectAudio || isRunningTTS
    }

    // MARK: - ASR Section

    @ViewBuilder
    private var asrSection: some View {
        Section("使用中のASRモデル") {
            LabeledContent("ASR", value: speechModels.activeASRDisplayName)
            LabeledContent("状態", value: speechModels.transcriptionModel == nil ? "標準" : (speechModels.isASRLoaded ? "ロード済" : "未ロード（実行時ロード）"))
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
        Section("使用中のLLM・推論設定") {
            LabeledContent("LLM", value: probe.activeLLMDisplayName)
            let settings = LLMGenerationSettings.load()
            LabeledContent(
                "思考 / 上限",
                value: settings.thinkingEnabled
                    ? "ON (+\(settings.thinkingBudgetTokens)) / 応答 \(settings.maxResponseTokens)"
                    : "OFF / 応答 \(settings.maxResponseTokens)"
            )
            LabeledContent(
                "サンプラー",
                value: String(format: "%@ (T=%.2f)", settings.matchedPreset?.label ?? "カスタム", settings.temperature)
            )
        }

        Section("LLM単体テスト（ASR・TTSは動かさない）") {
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

            TextField("LLMへの入力テキスト", text: $llmPrompt, axis: .vertical)
                .lineLimit(2...6)

            Toggle("キャラクター設定・システムプロンプトを含める", isOn: $llmIncludeSystemPrompt)

            Button {
                Task { await runLLMTextTest() }
            } label: {
                HStack {
                    Image(systemName: "paperplane.fill")
                    Text("テキストでLLM生成テスト")
                        .font(.headline)
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 6)
            }
            .buttonStyle(.borderedProminent)
            .disabled(isAnyBusy || probe.isRunning || probe.isStandaloneBusy)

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
                    Text("LLMが応答を生成中...")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
            }

            if let llmError {
                Label(llmError, systemImage: "exclamationmark.triangle.fill")
                    .font(.footnote)
                    .foregroundStyle(.red)
            }

            if !llmResultText.isEmpty || llmElapsedMs != nil {
                VStack(alignment: .leading, spacing: 8) {
                    if let ms = llmElapsedMs {
                        HStack {
                            StatusBadge(text: String(format: "%.0f ms", ms), color: .purple)
                            StatusBadge(text: "\(llmResultText.count) 文字", color: .teal)
                            if ms > 0 {
                                let cps = Double(llmResultText.count) / (ms / 1000.0)
                                StatusBadge(text: String(format: "%.1f 文字/秒", cps), color: .blue)
                            }
                        }
                    }
                    Text(llmResultText)
                        .font(.body)
                        .textSelection(.enabled)
                }
                .padding(.vertical, 4)
            }
        }
    }

    // MARK: - TTS Section

    @ViewBuilder
    private var ttsSection: some View {
        Section("使用中のTTSモデル") {
            LabeledContent("TTS", value: speechModels.activeTTSDisplayName)
            LabeledContent("状態", value: speechModels.synthesisEngine.isBuiltIn ? "標準" : (speechModels.isTTSLoaded ? "ロード済" : "未ロード（実行時ロード）"))
        }

        Section("TTS単体テスト（ASR・LLMは動かさない）") {
            TextField("読み上げるテキスト", text: $ttsInput, axis: .vertical)
                .lineLimit(2...6)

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
            .disabled(isAnyBusy || probe.isRunning || probe.isStandaloneBusy)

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
                        }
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
        llmError = nil
        isRunningLLM = true
        defer { isRunningLLM = false }
        do {
            let result = try await probe.runLLMBenchmark(
                prompt: llmPrompt,
                includeSystemPrompt: llmIncludeSystemPrompt
            )
            llmResultText = result.reply
            llmElapsedMs = result.elapsedMs
        } catch {
            llmError = error.localizedDescription
        }
    }

    private func toggleDirectAudioTest() async {
        llmError = nil
        if isRecordingDirectAudio {
            isRecordingDirectAudio = false
            isRunningLLM = true
            defer { isRunningLLM = false }
            do {
                let pcm = try probe.stopBenchmarkRecording()
                let result = try await probe.runLLMDirectAudioBenchmark(pcm: pcm)
                llmResultText = result.reply
                llmElapsedMs = result.elapsedMs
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

    private func runTTSTest() async {
        ttsError = nil
        isRunningTTS = true
        defer { isRunningTTS = false }
        do {
            let result = try await probe.runTTSBenchmark(text: ttsInput, playAudio: true)
            ttsSpokenText = result.spokenText
            ttsElapsedMs = result.elapsedMs
            ttsWavBytes = result.wavBytes
        } catch {
            ttsError = error.localizedDescription
        }
    }
}
