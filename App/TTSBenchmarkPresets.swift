import Foundation
import IrodoriTTSV5
import SwiftUI

enum TTSWaveformExtractor {
    /// Downsamples one or more 16-bit PCM WAV buffers into `barCount` normalized peak amplitudes (0...1).
    static func extractBars(from wavs: [Data], barCount: Int = 48) -> [Float] {
        guard barCount > 0 else { return [] }
        var allSamples: [Float] = []
        for wav in wavs {
            guard wav.count > 44 else { continue }
            // Find "data" chunk offset (usually byte 36..44, but scan safely).
            var dataOffset = 44
            if let range = wav.range(of: Data("data".utf8)), range.upperBound + 4 <= wav.count {
                dataOffset = range.upperBound + 4
            }
            let sampleCount = (wav.count - dataOffset) / 2
            guard sampleCount > 0 else { continue }
            allSamples.reserveCapacity(allSamples.count + sampleCount)
            wav.withUnsafeBytes { raw in
                let base = raw.baseAddress!.advanced(by: dataOffset)
                for i in 0..<sampleCount {
                    let s = base.loadUnaligned(fromByteOffset: i * 2, as: Int16.self)
                    allSamples.append(abs(Float(Int16(littleEndian: s)) / 32768.0))
                }
            }
        }
        guard !allSamples.isEmpty else { return [] }
        let step = max(1, allSamples.count / barCount)
        var bars: [Float] = []
        bars.reserveCapacity(barCount)
        for i in 0..<barCount {
            let start = i * step
            if start >= allSamples.count {
                bars.append(0.05)
                continue
            }
            let end = min(allSamples.count, start + step)
            var peak: Float = 0
            for j in start..<end {
                if allSamples[j] > peak { peak = allSamples[j] }
            }
            bars.append(peak)
        }
        let maxPeak = max(0.05, bars.max() ?? 1.0)
        return bars.map { max(0.06, min(1.0, $0 / maxPeak)) }
    }
}

struct TTSMiniWaveformView: View {
    let bars: [Float]

    var body: some View {
        if !bars.isEmpty {
            HStack(alignment: .center, spacing: 2) {
                ForEach(Array(bars.enumerated()), id: \.offset) { _, value in
                    Capsule()
                        .fill(Color.accentColor.opacity(0.35 + Double(value) * 0.65))
                        .frame(maxWidth: .infinity)
                        .frame(height: max(3, CGFloat(value) * 24))
                }
            }
            .frame(height: 26)
            .padding(.horizontal, 6)
            .padding(.vertical, 3)
            .background(Color(.systemBackground).opacity(0.55), in: RoundedRectangle(cornerRadius: 6))
            .accessibilityHidden(true)
        }
    }
}

struct TTSPresetRunResult: Sendable, Equatable {
    let modelSummary: String
    let spokenText: String
    let loadMs: Double
    let refMs: Double
    let ditMs: Double
    let decMs: Double
    let synthMs: Double
    let totalMs: Double
    let audioSeconds: Double
    let waveform: [Float]
    let wavData: Data?

    var synthRTF: Double {
        audioSeconds > 0 ? (synthMs / 1000.0) / audioSeconds : 0
    }

    var totalRTF: Double {
        audioSeconds > 0 ? (totalMs / 1000.0) / audioSeconds : 0
    }
}

struct TTSPresetBreakdownBar: View {
    let result: TTSPresetRunResult

    var body: some View {
        let total = max(1.0, result.totalMs)
        let loadFrac = max(0, min(1, result.loadMs / total))
        let refFrac = max(0, min(1 - loadFrac, result.refMs / total))
        let ditFrac = max(0, min(1 - loadFrac - refFrac, result.ditMs / total))
        let decFrac = max(0, min(1 - loadFrac - refFrac - ditFrac, result.decMs / total))
        let otherFrac = max(0, 1.0 - loadFrac - refFrac - ditFrac - decFrac)

        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Text(String(format: "合計 %.0f ms", result.totalMs))
                    .font(.caption.monospacedDigit().weight(.semibold))
                    .lineLimit(1)
                Spacer(minLength: 4)
                Text(String(format: "合成 %.0f ms · RTF %.3f", result.synthMs, result.synthRTF))
                    .font(.caption.monospacedDigit().weight(.semibold))
                    .foregroundStyle(.green)
                    .lineLimit(1)
                    .minimumScaleFactor(0.85)
            }

            GeometryReader { geo in
                HStack(spacing: 1) {
                    if loadFrac > 0.005 {
                        Rectangle().fill(Color.orange).frame(width: geo.size.width * loadFrac)
                    }
                    if refFrac > 0.005 {
                        Rectangle().fill(Color.purple).frame(width: geo.size.width * refFrac)
                    }
                    if ditFrac > 0.005 {
                        Rectangle().fill(Color.blue).frame(width: geo.size.width * ditFrac)
                    }
                    if decFrac > 0.005 {
                        Rectangle().fill(Color.green).frame(width: geo.size.width * decFrac)
                    }
                    if otherFrac > 0.005 {
                        Rectangle().fill(Color.gray.opacity(0.45)).frame(width: geo.size.width * otherFrac)
                    }
                }
                .clipShape(Capsule())
            }
            .frame(height: 8)

            HStack(spacing: 8) {
                legendDot(.orange, String(format: "ロード %.0fms", result.loadMs))
                if result.refMs >= 1 {
                    legendDot(.purple, String(format: "参照 %.0fms", result.refMs))
                }
                Spacer(minLength: 4)
                Text(String(format: "音声 %.2fs", result.audioSeconds))
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }

            HStack(spacing: 10) {
                legendDot(.blue, String(format: "DiT %.0fms", result.ditMs))
                legendDot(.green, String(format: "Dec %.0fms", result.decMs))
                Spacer()
            }

            if !result.waveform.isEmpty {
                TTSMiniWaveformView(bars: result.waveform)
            }
        }
        .padding(8)
        .background(Color(.tertiarySystemFill).opacity(0.55), in: RoundedRectangle(cornerRadius: 8))
    }

    private func legendDot(_ color: Color, _ label: String) -> some View {
        HStack(spacing: 3) {
            Circle().fill(color).frame(width: 6, height: 6)
            Text(label)
                .font(.caption2.monospacedDigit())
                .foregroundStyle(.secondary)
                .lineLimit(1)
        }
    }
}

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

    var previewText: String {
        if mode == .single {
            let sp = singleSpeakerName.isEmpty ? "" : "[\(singleSpeakerName)] "
            return sp + singleText
        }
        return dialogueLines.map { line in
            let sp = line.speakerName.isEmpty ? "話者" : line.speakerName
            return "\(sp): \(line.text)"
        }.joined(separator: "\n")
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
                        FastInlineTextView(
                            text: $draft.singleText,
                            placeholder: "読み上げるテキスト（タグ可）"
                        )
                        .frame(height: 110)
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
                                FastInlineTextView(
                                    text: $line.text,
                                    placeholder: "セリフを入力（演技タグ可）"
                                )
                                .frame(height: 76)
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
            .keyboardDismissToolbar()
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("キャンセル") {
                        KeyboardHelper.dismiss()
                        dismiss()
                    }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("保存") {
                        KeyboardHelper.dismiss()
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
