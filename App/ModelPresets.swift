import Foundation
import HaruKit

struct RecommendedPreset: Identifiable, Sendable {
    enum Kind: Sendable {
        case pipeline(
            llmRepository: String,
            llmPreferredQuant: String,
            whisperVariant: WhisperVariant?,
            ttsEngine: SynthesisEngine
        )
        case fullDuplex(engine: HaruEngine)
    }

    let id: String
    let title: String
    let badge: String
    let subtitle: String
    let estimatedMemoryBytes: Int64
    let summaryLine: String
    let kind: Kind

    static let all: [RecommendedPreset] = [
        RecommendedPreset(
            id: "fast-qwen3-0.6b",
            title: "軽量・爆速",
            badge: "iPhone 11 / 省メモリ",
            subtitle: "全モデル常駐で最速応答。まず試すのに最適です。",
            estimatedMemoryBytes: 750 * 1_048_576,
            summaryLine: "ASR: iPhone標準 ・ LLM: Qwen3-0.6B ・ TTS: iPhone標準",
            kind: .pipeline(
                llmRepository: "unsloth/Qwen3-0.6B-GGUF",
                llmPreferredQuant: "q4_k_m",
                whisperVariant: nil,
                ttsEngine: .apple
            )
        ),
        RecommendedPreset(
            id: "balanced-qwen3-1.7b",
            title: "バランス日本語",
            badge: "iPhone 16 おすすめ",
            subtitle: "自然な日本語音声と高精度な認識・応答を両立します。",
            estimatedMemoryBytes: 2_700 * 1_048_576,
            summaryLine: "ASR: whisper-small (多言語) ・ LLM: Qwen3-1.7B ・ TTS: Kokoro 日本語",
            kind: .pipeline(
                llmRepository: "unsloth/Qwen3-1.7B-GGUF",
                llmPreferredQuant: "q4_k_m",
                whisperVariant: WhisperVariant(
                    repository: "argmaxinc/whisperkit-coreml",
                    folder: "openai_whisper-small"
                ),
                ttsEngine: .kokoroJapanese
            )
        ),
        RecommendedPreset(
            id: "quality-gemma4-e2b",
            title: "高品質日本語（大型LLM）",
            badge: "省メモリ自動推奨",
            subtitle: "表現力の高い Gemma 4 E2B と高精度 Whisper の構成です。",
            estimatedMemoryBytes: 4_800 * 1_048_576,
            summaryLine: "ASR: whisper-large-v3_turbo ・ LLM: Gemma 4 E2B ・ TTS: Kokoro 日本語",
            kind: .pipeline(
                llmRepository: "ggml-org/gemma-4-E2B-it-GGUF",
                llmPreferredQuant: "q4_k_m",
                whisperVariant: WhisperVariant(
                    repository: "argmaxinc/whisperkit-coreml",
                    folder: "openai_whisper-large-v3_turbo"
                ),
                ttsEngine: .kokoroJapanese
            )
        ),
        RecommendedPreset(
            id: "fullduplex-haru4b",
            title: "Full-Duplex リアルタイム",
            badge: "割り込み会話対応",
            subtitle: "音声対音声の Haru-4B（MLX）で自然な掛け合いを試せます。",
            estimatedMemoryBytes: ModelMemoryEstimator.haruMemoryBytes(),
            summaryLine: "Haru-4B (MLX) ・ 約 5.5 GB",
            kind: .fullDuplex(engine: .mlx)
        )
    ]
}
