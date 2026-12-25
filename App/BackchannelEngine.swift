import Foundation

/// Categories of short conversational backchannels selected from live transcript cues.
enum BackchannelCategory: String, CaseIterable, Sendable {
    case listening  // General attentive acknowledgement during ongoing speech
    case agreement  // Reasoning / explanation ("〜だから", "〜なんだ", "〜して")
    case surprise   // Exclamation / unexpected story ("すごい", "びっくり", "実は", "まさか")
}

struct BackchannelClip: Sendable {
    let text: String
    let category: BackchannelCategory
    let wavData: Data
}

/// Pre-synthesizes and caches short Japanese/English backchannel WAV clips in the currently
/// active speaker's voice (via Irodori Core ML ~30-60ms per clip) so backchannels play with
/// ~0ms latency during mid-sentence pauses detected by Smart Turn v3.2.
@MainActor
final class BackchannelEngine {
    static let enabledKey = "fullDuplex.backchannelEnabled"

    private static let jaDefinitions: [(text: String, category: BackchannelCategory)] = [
        ("うんうん。", .listening),
        ("うん。", .listening),
        ("はい。", .listening),
        ("なるほど。", .agreement),
        ("たしかに。", .agreement),
        ("そうなんだ。", .agreement),
        ("へえー。", .surprise),
        ("えっ、そうなの？", .surprise)
    ]

    private static let enDefinitions: [(text: String, category: BackchannelCategory)] = [
        ("Uh-huh.", .listening),
        ("Mm-hmm.", .listening),
        ("I see.", .agreement),
        ("Right.", .agreement),
        ("Oh, really?", .surprise)
    ]

    private var cachedSignature: String?
    private var clipsByCategory: [BackchannelCategory: [BackchannelClip]] = [:]
    private var lastPlayedText: String?
    private var lastPlayedAt: TimeInterval = 0
    private var prewarmTask: Task<Void, Never>?
    private let minCooldownSeconds: TimeInterval = 4.5

    var isReady: Bool {
        !clipsByCategory.isEmpty
    }

    var cachedClipCount: Int {
        clipsByCategory.values.reduce(0) { $0 + $1.count }
    }

    func invalidate() {
        prewarmTask?.cancel()
        prewarmTask = nil
        cachedSignature = nil
        clipsByCategory.removeAll()
    }

    /// Pre-synthesizes backchannel clips in the background for the current voice signature.
    func prewarmIfNeeded(
        voiceSignature: String,
        language: String,
        synthesize: @escaping @MainActor (String) async throws -> Data
    ) {
        let sig = "\(language)|\(voiceSignature)"
        if cachedSignature == sig && !clipsByCategory.isEmpty {
            return
        }
        prewarmTask?.cancel()
        cachedSignature = sig
        clipsByCategory.removeAll()

        let defs = (language == "en") ? Self.enDefinitions : Self.jaDefinitions
        prewarmTask = Task { @MainActor [weak self] in
            for def in defs {
                // `synthesize` returns empty data while a turn needs the TTS engine; wait for a quiet moment.
                var wav = Data()
                while wav.isEmpty {
                    guard !Task.isCancelled else { return }
                    guard let result = try? await synthesize(def.text) else { break }
                    wav = result
                    if wav.isEmpty { try? await Task.sleep(for: .seconds(1)) }
                }
                guard !Task.isCancelled, let self, self.cachedSignature == sig else { return }
                guard !wav.isEmpty else {
                    // Conversation stopped or synthesis failed: start over next time instead of keeping a partial set.
                    self.cachedSignature = nil
                    return
                }
                self.clipsByCategory[def.category, default: []]
                    .append(BackchannelClip(text: def.text, category: def.category, wavData: wav))
            }
        }
    }

    /// Selects a contextually appropriate cached backchannel clip if cooldown allows.
    func selectClip(for partialTranscript: String) -> BackchannelClip? {
        let now = ProcessInfo.processInfo.systemUptime
        guard now - lastPlayedAt >= minCooldownSeconds else { return nil }

        let category = classifyCategory(partialTranscript)
        let pool = clipsByCategory[category]
            ?? clipsByCategory[.listening]
            ?? clipsByCategory.values.first
        guard let pool, !pool.isEmpty else { return nil }

        // Avoid repeating the exact same backchannel twice in a row.
        let nonRepeating = pool.filter { $0.text != lastPlayedText }
        let chosen = (nonRepeating.isEmpty ? pool : nonRepeating).randomElement()
        if let chosen {
            lastPlayedText = chosen.text
            lastPlayedAt = now
        }
        return chosen
    }

    private func classifyCategory(_ text: String) -> BackchannelCategory {
        let lower = text.lowercased()
        let surpriseCues = ["すごい", "やばい", "びっくり", "驚", "実は", "まさか", "なんと", "大変", "amazing", "crazy", "actually"]
        if surpriseCues.contains(where: { lower.contains($0) }) {
            return .surprise
        }
        let agreementCues = ["だから", "なので", "から", "けど", "けれど", "なんだ", "わけ", "つまり", "思って", "because", "so ", "think"]
        if agreementCues.contains(where: { lower.contains($0) }) {
            return .agreement
        }
        return .listening
    }
}
