import Combine
import Foundation
import HaruKit

struct RecommendedPreset: Identifiable, Codable, Equatable, Sendable {
    struct PipelineSpec: Codable, Equatable, Sendable {
        var llmRepository: String
        var llmPreferredQuant: String
        var whisperRepository: String?
        var whisperFolder: String?
        var ttsEngine: SynthesisEngine
        var irodoriRepository: String?
        var irodoriPreferredQuant: String?
        var recommendedMode: MemoryManagementMode

        var whisperVariant: WhisperVariant? {
            guard let repo = whisperRepository?.trimmingCharacters(in: .whitespacesAndNewlines),
                  let folder = whisperFolder?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !repo.isEmpty, !folder.isEmpty else { return nil }
            return WhisperVariant(repository: repo, folder: folder)
        }
    }

    enum Kind: Codable, Equatable, Sendable {
        case pipeline(PipelineSpec)
        case fullDuplex(engineRawValue: String)

        var haruEngine: HaruEngine? {
            guard case let .fullDuplex(raw) = self else { return nil }
            switch raw.lowercased() {
            case "speechcpp", "gguf": return .speechCpp
            default: return .mlx
            }
        }
    }

    var id: String
    var title: String
    var badge: String
    var subtitle: String
    var estimatedMemoryBytes: Int64
    var kind: Kind

    var summaryLine: String {
        switch kind {
        case let .fullDuplex(engineRaw):
            return "Haru-4B (\(engineRaw.uppercased())) ・ 約 5.5 GB"
        case let .pipeline(spec):
            let asrLabel = spec.whisperFolder ?? "iPhone標準"
            let llmShort = spec.llmRepository.split(separator: "/").last.map(String.init) ?? spec.llmRepository
            let ttsLabel: String
            if spec.ttsEngine == .irodoriV5 {
                let q = (spec.irodoriPreferredQuant ?? "Q4_K").uppercased()
                ttsLabel = "Irodori-TTS v5 (\(q))"
            } else {
                ttsLabel = spec.ttsEngine.rawValue
            }
            return "ASR: \(asrLabel) ・ LLM: \(llmShort) (\(spec.llmPreferredQuant.uppercased())) ・ TTS: \(ttsLabel)"
        }
    }

    static let defaults: [RecommendedPreset] = [
        RecommendedPreset(
            id: "fast-qwen3-1.7b-apple",
            title: "省メモリ日本語（iPhone 11 / 高速応答）",
            badge: "4GB端末向け",
            subtitle: "iPhone標準ASR/TTSでメモリを抑え、1.7Bクラスで自然な日本語会話を目指します。",
            estimatedMemoryBytes: 1_550 * 1_048_576,
            kind: .pipeline(PipelineSpec(
                llmRepository: "unsloth/Qwen3-1.7B-GGUF",
                llmPreferredQuant: "q4_k_m",
                whisperRepository: nil,
                whisperFolder: nil,
                ttsEngine: .apple,
                irodoriRepository: nil,
                irodoriPreferredQuant: nil,
                recommendedMode: .fastResponse
            ))
        ),
        RecommendedPreset(
            id: "fast-lfm2-1.2b",
            title: "超高速会話（LFM2-1.2B + Kokoro）",
            badge: "最速レスポンス",
            subtitle: "LiquidAI の高速ハイブリッドモデルと Kokoro 日本語音声でテンポよく会話できます。",
            estimatedMemoryBytes: 1_450 * 1_048_576,
            kind: .pipeline(PipelineSpec(
                llmRepository: "LiquidAI/LFM2-1.2B-GGUF",
                llmPreferredQuant: "q4_k_m",
                whisperRepository: nil,
                whisperFolder: nil,
                ttsEngine: .kokoroJapanese,
                irodoriRepository: nil,
                irodoriPreferredQuant: nil,
                recommendedMode: .fastResponse
            ))
        ),
        RecommendedPreset(
            id: "irodori-v5-qwen3-4b",
            title: "日本語高品質・声質自由（Qwen3-4B + Irodori v5）",
            badge: "iPhone 16 おすすめ",
            subtitle: "Qwen3-4B と最新 Irodori-TTS v5 (GGUF) の組み合わせ。テキスト声質指定や感情演技に対応します。",
            estimatedMemoryBytes: 4_350 * 1_048_576,
            kind: .pipeline(PipelineSpec(
                llmRepository: "unsloth/Qwen3-4B-GGUF",
                llmPreferredQuant: "q4_k_m",
                whisperRepository: nil,
                whisperFolder: nil,
                ttsEngine: .irodoriV5,
                irodoriRepository: "sakasegawa/Irodori-TTS-v5-Small-GGUF",
                irodoriPreferredQuant: "q4_k",
                recommendedMode: .fastResponse
            ))
        ),
        RecommendedPreset(
            id: "multimodal-gemma4-e2b",
            title: "バランス高性能（Gemma 4 E2B + Kokoro）",
            badge: "ツール・視覚対応",
            subtitle: "Gemma 4 E2B と Kokoro 日本語を全常駐。Web検索やマルチモーダル拡張とも好相性です。",
            estimatedMemoryBytes: 3_650 * 1_048_576,
            kind: .pipeline(PipelineSpec(
                llmRepository: "ggml-org/gemma-4-E2B-it-GGUF",
                llmPreferredQuant: "q4_k_m",
                whisperRepository: nil,
                whisperFolder: nil,
                ttsEngine: .kokoroJapanese,
                irodoriRepository: nil,
                irodoriPreferredQuant: nil,
                recommendedMode: .fastResponse
            ))
        ),
        RecommendedPreset(
            id: "quality-gemma4-irodori",
            title: "最高品質（Gemma 4 E2B + Large Whisper + Irodori v5）",
            badge: "高知能モード",
            subtitle: "大型モデル同士を順次ロードで安全に動作。精度と声質を最優先する構成です。",
            estimatedMemoryBytes: 5_400 * 1_048_576,
            kind: .pipeline(PipelineSpec(
                llmRepository: "ggml-org/gemma-4-E2B-it-GGUF",
                llmPreferredQuant: "q4_k_m",
                whisperRepository: "argmaxinc/whisperkit-coreml",
                whisperFolder: "openai_whisper-large-v3_turbo",
                ttsEngine: .irodoriV5,
                irodoriRepository: "sakasegawa/Irodori-TTS-v5-Small-GGUF",
                irodoriPreferredQuant: "q4_k",
                recommendedMode: .highIntelligence
            ))
        ),
        RecommendedPreset(
            id: "fullduplex-haru4b",
            title: "Full-Duplex リアルタイム（Haru-4B）",
            badge: "割り込み会話対応",
            subtitle: "音声対音声の Haru-4B（MLX）で自然な掛け合いを試せます。",
            estimatedMemoryBytes: ModelMemoryEstimator.haruMemoryBytes(),
            kind: .fullDuplex(engineRawValue: "mlx")
        )
    ]

    static var all: [RecommendedPreset] { defaults }
}

@MainActor
final class PresetStore: ObservableObject {
    private static let storageKey = "presets.customList.v2"

    @Published private(set) var presets: [RecommendedPreset]

    init() {
        if let data = UserDefaults.standard.data(forKey: Self.storageKey),
           let decoded = try? JSONDecoder().decode([RecommendedPreset].self, from: data),
           !decoded.isEmpty {
            self.presets = decoded
        } else {
            self.presets = RecommendedPreset.defaults
        }
    }

    func save(_ preset: RecommendedPreset) {
        if let index = presets.firstIndex(where: { $0.id == preset.id }) {
            presets[index] = preset
        } else {
            presets.insert(preset, at: 0)
        }
        persist()
    }

    func delete(id: String) {
        presets.removeAll { $0.id == id }
        persist()
    }

    func resetToDefaults() {
        presets = RecommendedPreset.defaults
        UserDefaults.standard.removeObject(forKey: Self.storageKey)
    }

    private func persist() {
        if let data = try? JSONEncoder().encode(presets) {
            UserDefaults.standard.set(data, forKey: Self.storageKey)
        }
    }
}
