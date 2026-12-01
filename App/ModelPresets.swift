import Foundation
import HaruKit

struct RecommendedPreset: Identifiable, Sendable {
    enum Kind: Sendable {
        case pipeline(
            llmRepository: String,
            llmPreferredQuant: String,
            whisperVariant: WhisperVariant?,
            ttsEngine: SynthesisEngine,
            recommendedMode: MemoryManagementMode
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
            title: "軽量・爆速（高速応答モード）",
            badge: "iPhone 11 / 最速",
            subtitle: "全モデル常駐で最速応答。まず試すのに最適です。",
            estimatedMemoryBytes: 750 * 1_048_576,
            summaryLine: "ASR: iPhone標準 ・ LLM: Qwen3-0.6B ・ TTS: iPhone標準",
            kind: .pipeline(
                llmRepository: "unsloth/Qwen3-0.6B-GGUF",
                llmPreferredQuant: "q4_k_m",
                whisperVariant: nil,
                ttsEngine: .apple,
                recommendedMode: .fastResponse
            )
        ),
        RecommendedPreset(
            id: "fast-lfm2-1.2b",
            title: "超高速ハイブリッド（LFM2）",
            badge: "高速応答・軽量",
            subtitle: "LiquidAI の LFM2-1.2B。生成が非常に速く音声会話と好相性です。",
            estimatedMemoryBytes: 1_250 * 1_048_576,
            summaryLine: "ASR: iPhone標準 ・ LLM: LFM2-1.2B ・ TTS: Kokoro 日本語",
            kind: .pipeline(
                llmRepository: "LiquidAI/LFM2-1.2B-GGUF",
                llmPreferredQuant: "q4_k_m",
                whisperVariant: nil,
                ttsEngine: .kokoroJapanese,
                recommendedMode: .fastResponse
            )
        ),
        RecommendedPreset(
            id: "balanced-qwen3-1.7b",
            title: "バランス日本語（高速応答モード）",
            badge: "軽量・日本語",
            subtitle: "全常駐のまま自然な日本語音声と高精度な認識・応答を両立します。",
            estimatedMemoryBytes: 2_700 * 1_048_576,
            summaryLine: "ASR: whisper-small (多言語) ・ LLM: Qwen3-1.7B ・ TTS: Kokoro 日本語",
            kind: .pipeline(
                llmRepository: "unsloth/Qwen3-1.7B-GGUF",
                llmPreferredQuant: "q4_k_m",
                whisperVariant: WhisperVariant(
                    repository: "argmaxinc/whisperkit-coreml",
                    folder: "openai_whisper-small"
                ),
                ttsEngine: .kokoroJapanese,
                recommendedMode: .fastResponse
            )
        ),
        RecommendedPreset(
            id: "smart-qwen3-4b",
            title: "賢い日本語（Qwen3-4B・高速応答）",
            badge: "iPhone 16 おすすめ",
            subtitle: "iPhone標準ASRでメモリを節約し、4Bクラスの高い日本語力と応答速度を両立します。",
            estimatedMemoryBytes: 3_300 * 1_048_576,
            summaryLine: "ASR: iPhone標準 ・ LLM: Qwen3-4B ・ TTS: Kokoro 日本語",
            kind: .pipeline(
                llmRepository: "unsloth/Qwen3-4B-GGUF",
                llmPreferredQuant: "q4_k_m",
                whisperVariant: nil,
                ttsEngine: .kokoroJapanese,
                recommendedMode: .fastResponse
            )
        ),
        RecommendedPreset(
            id: "quality-gemma4-e2b",
            title: "高品質日本語（高知能モード）",
            badge: "順次ロード・高精度",
            subtitle: "Gemma 4 E2B + 大型 Whisper + Kokoro。高知能モードで安定動作します。",
            estimatedMemoryBytes: 4_800 * 1_048_576,
            summaryLine: "ASR: whisper-large-v3_turbo ・ LLM: Gemma 4 E2B ・ TTS: Kokoro 日本語",
            kind: .pipeline(
                llmRepository: "ggml-org/gemma-4-E2B-it-GGUF",
                llmPreferredQuant: "q4_k_m",
                whisperVariant: WhisperVariant(
                    repository: "argmaxinc/whisperkit-coreml",
                    folder: "openai_whisper-large-v3_turbo"
                ),
                ttsEngine: .kokoroJapanese,
                recommendedMode: .highIntelligence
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
