import Foundation
import IrodoriTTSV5
import SwiftUI

struct TTSBenchmarkPreset: Identifiable, Codable, Equatable, Sendable {
    enum Mode: String, Codable, CaseIterable, Identifiable, Sendable {
        case single = "single"
        case dialogue = "dialogue"

        var id: String { rawValue }
        var label: String {
            switch self {
            case .single: return "単発テキスト"
            case .dialogue: return "複数キャラ掛け合い"
            }
        }
    }

    struct DialogueLine: Identifiable, Codable, Equatable, Sendable {
        var id: UUID = UUID()
        var speakerName: String
        var text: String
    }

    var id: UUID = UUID()
    var name: String
    var modelKind: String // "pdd2", "int8", "fp16"
    var useFastDecoder: Bool
    var useReferenceVoice: Bool
    var mode: Mode
    var singleSpeakerName: String
    var singleText: String
    var dialogueLines: [DialogueLine]

    var modelLabel: String {
        switch modelKind {
        case "pdd2": return "PDD2"
        case "int8": return "Small MF INT8"
        case "fp16": return "Small MF FP16"
        default: return modelKind.uppercased()
        }
    }

    var summaryBadge: String {
        let dec = useFastDecoder ? "Fast 24kHz" : "標準 48kHz"
        let modeText = mode == .dialogue ? "掛け合い(\(dialogueLines.count)文)" : "単発"
        return "\(modelLabel) · \(dec) · \(modeText)"
    }

    static let defaults: [TTSBenchmarkPreset] = [
        TTSBenchmarkPreset(
            name: "PDD2 標準48kHz（演技タグ比較）",
            modelKind: "pdd2",
            useFastDecoder: false,
            useReferenceVoice: true,
            mode: .single,
            singleSpeakerName: "",
            singleText: "[warm, smiling tone]こんにちは。今日はね、<whisper>ここだけの秘密なんだけど</whisper>、すごく嬉しいことがあったの。",
            dialogueLines: []
        ),
        TTSBenchmarkPreset(
            name: "PDD2 Fast 24kHz（最速比較）",
            modelKind: "pdd2",
            useFastDecoder: true,
            useReferenceVoice: true,
            mode: .single,
            singleSpeakerName: "",
            singleText: "[warm, smiling tone]こんにちは。今日はね、<whisper>ここだけの秘密なんだけど</whisper>、すごく嬉しいことがあったの。",
            dialogueLines: []
        ),
        TTSBenchmarkPreset(
            name: "Small MF INT8 標準48kHz（4step音質比較）",
            modelKind: "int8",
            useFastDecoder: false,
            useReferenceVoice: true,
            mode: .single,
            singleSpeakerName: "",
            singleText: "[warm, smiling tone]こんにちは。今日はね、<whisper>ここだけの秘密なんだけど</whisper>、すごく嬉しいことがあったの。",
            dialogueLines: []
        ),
        TTSBenchmarkPreset(
            name: "エウルア × フリーナ 掛け合い",
            modelKind: "pdd2",
            useFastDecoder: false,
            useReferenceVoice: true,
            mode: .dialogue,
            singleSpeakerName: "",
            singleText: "",
            dialogueLines: [
                DialogueLine(speakerName: "エウルア", text: "フリーナ、準備はいいかしら？今日は大事な舞台よ。"),
                DialogueLine(speakerName: "フリーナ", text: "ふふん、ボクに任せて！最高のパフォーマンスを見せてあげるよ！"),
                DialogueLine(speakerName: "エウルア", text: "その自信は認めるわ。でも油断は禁物よ。"),
                DialogueLine(speakerName: "フリーナ", text: "わかってるってば！終わったら美味しいケーキを食べに行こうね！"),
            ]
        ),
    ]
}

@MainActor
final class TTSBenchmarkPresetStore: ObservableObject {
    private static let storageKey = "tts.benchmarkPresets.v1"

    @Published var presets: [TTSBenchmarkPreset] = []

    init() {
        load()
    }

    func load() {
        if let data = UserDefaults.standard.data(forKey: Self.storageKey),
           let decoded = try? JSONDecoder().decode([TTSBenchmarkPreset].self, from: data),
           !decoded.isEmpty {
            presets = decoded
        } else {
            presets = TTSBenchmarkPreset.defaults
        }
    }

    func save() {
        if let data = try? JSONEncoder().encode(presets) {
            UserDefaults.standard.set(data, forKey: Self.storageKey)
        }
    }

    func upsert(_ preset: TTSBenchmarkPreset) {
        if let idx = presets.firstIndex(where: { $0.id == preset.id }) {
            presets[idx] = preset
        } else {
            presets.append(preset)
        }
        save()
    }

    func delete(_ preset: TTSBenchmarkPreset) {
        presets.removeAll { $0.id == preset.id }
        save()
    }

    func resetToDefaults() {
        presets = TTSBenchmarkPreset.defaults
        save()
    }
}

struct TTSPresetEditorSheet: View {
    @Environment(\.dismiss) private var dismiss
    let availableSpeakers: [String]
    let onSave: (TTSBenchmarkPreset) -> Void

    @State private var draft: TTSBenchmarkPreset

    init(
        preset: TTSBenchmarkPreset,
        availableSpeakers: [String],
        onSave: @escaping (TTSBenchmarkPreset) -> Void
    ) {
        self.availableSpeakers = availableSpeakers
        self.onSave = onSave
        _draft = State(initialValue: preset)
    }

    var body: some View {
        NavigationStack {
            Form {
                Section("基本設定") {
                    TextField("プリセット名", text: $draft.name)

                    Picker("モデル", selection: $draft.modelKind) {
                        Text("DeNA PDD2（2ステップ・最速）").tag("pdd2")
                        Text("Small MF INT8（4ステップ）").tag("int8")
                        Text("Small MF FP16（4ステップ・高精度）").tag("fp16")
                    }

                    Toggle("Fast Decoder (24 kHz ANE) を使用", isOn: $draft.useFastDecoder)
                    Toggle("参照音声を使う", isOn: $draft.useReferenceVoice)

                    Picker("モード", selection: $draft.mode) {
                        ForEach(TTSBenchmarkPreset.Mode.allCases) { m in
                            Text(m.label).tag(m)
                        }
                    }
                    .pickerStyle(.segmented)
                }

                if draft.mode == .single {
                    Section("単発テキスト設定") {
                        if draft.useReferenceVoice {
                            Picker("参照話者", selection: $draft.singleSpeakerName) {
                                Text("現在の選択話者").tag("")
                                ForEach(availableSpeakers, id: \.self) { sp in
                                    Text(sp).tag(sp)
                                }
                            }
                        }
                        TextField("読み上げるテキスト（タグ可）", text: $draft.singleText, axis: .vertical)
                            .lineLimit(3...8)
                    }
                } else {
                    Section("掛け合い台本（\(draft.dialogueLines.count)セリフ）") {
                        ForEach($draft.dialogueLines) { $line in
                            VStack(alignment: .leading, spacing: 6) {
                                HStack {
                                    Picker("話者", selection: $line.speakerName) {
                                        Text("現在の選択話者").tag("")
                                        ForEach(availableSpeakers, id: \.self) { sp in
                                            Text(sp).tag(sp)
                                        }
                                    }
                                    .labelsHidden()
                                    .pickerStyle(.menu)
                                    Spacer()
                                    Button(role: .destructive) {
                                        let id = line.id
                                        draft.dialogueLines.removeAll { $0.id == id }
                                    } label: {
                                        Image(systemName: "trash")
                                            .font(.caption)
                                    }
                                    .buttonStyle(.borderless)
                                }
                                TextField("セリフを入力", text: $line.text, axis: .vertical)
                                    .lineLimit(2...5)
                                    .font(.subheadline)
                            }
                            .padding(.vertical, 2)
                        }

                        Button {
                            let nextSpeaker = availableSpeakers.isEmpty
                                ? ""
                                : availableSpeakers[draft.dialogueLines.count % availableSpeakers.count]
                            draft.dialogueLines.append(
                                TTSBenchmarkPreset.DialogueLine(speakerName: nextSpeaker, text: "")
                            )
                        } label: {
                            Label("セリフを追加", systemImage: "plus.circle")
                        }
                    }
                }
            }
            .navigationTitle("TTS比較プリセット編集")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("キャンセル") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("保存") {
                        var cleaned = draft
                        cleaned.name = cleaned.name.trimmingCharacters(in: .whitespacesAndNewlines)
                        if cleaned.name.isEmpty { cleaned.name = "\(cleaned.modelLabel) 比較" }
                        onSave(cleaned)
                        dismiss()
                    }
                    .fontWeight(.semibold)
                }
            }
        }
    }
}
