import Darwin
import Foundation
import SwiftUI
import os

extension ModelMemoryFit {
    var color: Color {
        switch self {
        case .comfortable: return .green
        case .tight: return .orange
        case .tooLarge: return .red
        }
    }
}

struct DeviceMemorySnapshot: Sendable, Equatable {
    let physicalMemory: Int64
    let appFootprint: Int64
    let availableBudget: Int64

    /// Approximate Jetsam ceiling for this app process (current usage + remaining available headroom).
    var processLimit: Int64 {
        if availableBudget > 0 {
            return max(appFootprint + availableBudget, Int64(Double(physicalMemory) * 0.5))
        }
        return Int64(Double(physicalMemory) * 0.65)
    }

    static func capture() -> DeviceMemorySnapshot {
        let physical = Int64(ProcessInfo.processInfo.physicalMemory)
        let footprint = currentFootprintBytes()
        let available = Int64(os_proc_available_memory())
        return DeviceMemorySnapshot(
            physicalMemory: physical,
            appFootprint: footprint,
            availableBudget: available
        )
    }

    /// Mapped address space and its end, in GB. Loading a model can fail here with gigabytes of memory left.
    static func addressSpaceSummary() -> String {
        guard let info = vmInfo() else { return "" }
        let gigabyte = 1_073_741_824.0
        return String(format: "virtual=%.1fGB limit=%.0fGB", Double(info.virtual_size) / gigabyte, Double(info.max_address) / gigabyte)
    }

    private static func currentFootprintBytes() -> Int64 {
        vmInfo().map { Int64($0.phys_footprint) } ?? 0
    }

    private static func vmInfo() -> task_vm_info_data_t? {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size) / 4
        let result: kern_return_t = withUnsafeMutablePointer(to: &info) { pointer in
            pointer.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { rebound in
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), rebound, &count)
            }
        }
        return result == KERN_SUCCESS ? info : nil
    }
}

enum ModelMemoryEstimator {
    static func kvCacheBytes(
        contextSize: Int = LLMGenerationSettings.load().contextSizeTokens,
        kvQuantized: Bool = UserDefaults.standard.object(forKey: "llm.kvCacheQuantized") as? Bool ?? true
    ) -> Int64 {
        let baseAt2048: Double = kvQuantized ? 140.0 * 1_048_576.0 : 280.0 * 1_048_576.0
        let scale = max(0.5, Double(contextSize) / 2048.0)
        return Int64(baseAt2048 * scale)
    }

    static func llmMemoryBytes(
        fileSize: Int64,
        kvQuantized: Bool,
        contextSize: Int = LLMGenerationSettings.load().contextSizeTokens
    ) -> Int64 {
        guard fileSize > 0 else { return 0 }
        return Int64(Double(fileSize) * 1.15) + kvCacheBytes(contextSize: contextSize, kvQuantized: kvQuantized)
    }

    static func asrMemoryBytes(modelLabel: String?, installedSize: Int64?) -> Int64 {
        guard let label = modelLabel?.lowercased() else {
            return 80 * 1_048_576 // iPhone built-in on-device recognizer
        }
        if let installedSize, installedSize > 0 {
            return max(180 * 1_048_576, Int64(Double(installedSize) * 1.35))
        }
        if label.contains("tiny") { return 260 * 1_048_576 }
        if label.contains("base") { return 380 * 1_048_576 }
        if label.contains("small") { return 720 * 1_048_576 }
        if label.contains("medium") { return 1_500 * 1_048_576 }
        if label.contains("large") || label.contains("distil") { return 1_850 * 1_048_576 }
        return 600 * 1_048_576
    }

    static func ttsMemoryBytes(engine: SynthesisEngine) -> Int64 {
        switch engine {
        case .apple: return 40 * 1_048_576
        case .kokoroJapanese, .kokoroEnglish: return 550 * 1_048_576
        case .pocketClone: return 450 * 1_048_576
        case .irodoriV5:
            if let url = IrodoriSpeechEngine.activeModelURL,
               let size = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize),
               size > 0 {
                return Int64(Double(size) * 1.35)
            }
            return 1_550 * 1_048_576
        case .irodoriCoreML:
            // PDD2 + Fast Decoder (24 kHz ANE) peaks around ~440 MiB; standard 48 kHz peaks around ~760 MiB.
            return IrodoriCoreMLEngine.preferredUseFastDecoder ? 480 * 1_048_576 : 800 * 1_048_576
        }
    }

    static func haruMemoryBytes() -> Int64 {
        6_060 * 1_048_576
    }

    /// Estimates Japanese/English mixed text token count for context budget display.
    static func estimateTokens(for text: String) -> Int {
        guard !text.isEmpty else { return 0 }
        var asciiChars = 0
        var nonAsciiChars = 0
        for scalar in text.unicodeScalars {
            if scalar.isASCII {
                asciiChars += 1
            } else {
                nonAsciiChars += 1
            }
        }
        return max(1, Int(ceil(Double(asciiChars) / 3.8 + Double(nonAsciiChars) * 1.15)))
    }
}

struct ConversationBudgetEstimate: Sendable, Equatable {
    let contextTotalTokens: Int
    let usedTokens: Int
    let thinkingTokens: Int
    let responseTokens: Int
    let inputLimitTokens: Int
    let estimatedRemainingTurns: Int
    let currentHistoryTurns: Int
    let maxHistoryTurns: Int

    var allocatedTotalTokens: Int {
        usedTokens + thinkingTokens + responseTokens
    }

    var freeTokens: Int {
        max(0, contextTotalTokens - allocatedTotalTokens)
    }

    var isOverBudget: Bool {
        allocatedTotalTokens > contextTotalTokens
    }

    var usageFraction: Double {
        guard contextTotalTokens > 0 else { return 0 }
        return min(1, max(0, Double(allocatedTotalTokens) / Double(contextTotalTokens)))
    }

    static func estimate(
        systemPrompt: String,
        history: [ConversationTurn],
        settings: LLMGenerationSettings = LLMGenerationSettings.load(),
        maxHistoryTurns: Int = 8
    ) -> ConversationBudgetEstimate {
        let total = max(1024, settings.contextSizeTokens)
        let think = settings.thinkingEnabled ? settings.thinkingBudgetTokens : 0
        let reply = settings.maxResponseTokens
        let generationLimit = min(total - 256, think + reply)
        let inputLimit = max(256, total - generationLimit)
        let baseOverhead = 48
        let systemTokens = ModelMemoryEstimator.estimateTokens(for: systemPrompt)
        let historyTokens = history.reduce(0) { sum, turn in
            sum + ModelMemoryEstimator.estimateTokens(for: turn.user)
                + ModelMemoryEstimator.estimateTokens(for: turn.assistant)
                + 16
        }
        let used = baseOverhead + systemTokens + historyTokens
        let remainingTokens = max(0, total - used - think - reply)
        let averageTurnTokens = 140
        let remainingTurns = remainingTokens / averageTurnTokens
        return ConversationBudgetEstimate(
            contextTotalTokens: total,
            usedTokens: used,
            thinkingTokens: think,
            responseTokens: reply,
            inputLimitTokens: inputLimit,
            estimatedRemainingTurns: remainingTurns,
            currentHistoryTurns: history.count,
            maxHistoryTurns: maxHistoryTurns
        )
    }
}

/// Stacked bar showing how the LLM context window is partitioned across input (system+history),
/// thinking budget, response budget, and remaining headroom.
struct ContextAllocationBarView: View {
    let budget: ConversationBudgetEstimate
    var kvQuantized: Bool = UserDefaults.standard.object(forKey: "llm.kvCacheQuantized") as? Bool ?? true
    var compact: Bool = false

    private var total: Double {
        Double(max(1, budget.contextTotalTokens))
    }

    private func percent(_ value: Int) -> Int {
        Int(round(Double(value) / total * 100.0))
    }

    private var statusColor: Color {
        if budget.isOverBudget { return .red }
        if budget.usageFraction >= 0.85 { return .orange }
        return .accentColor
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Label("コンテキスト内訳（総量 \(budget.contextTotalTokens)）", systemImage: "chart.bar.xaxis")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                Spacer()
                Text(budget.isOverBudget ? "枠超過！" : "あと約 \(budget.estimatedRemainingTurns) ターン")
                    .font(.caption.weight(.semibold))
                    .monospacedDigit()
                    .foregroundStyle(statusColor)
            }

            GeometryReader { geo in
                let width = geo.size.width
                let inputW = width * min(1, Double(budget.usedTokens) / total)
                let thinkW = width * min(1, Double(budget.thinkingTokens) / total)
                let replyW = width * min(1, Double(budget.responseTokens) / total)
                ZStack(alignment: .leading) {
                    Capsule()
                        .fill(Color(.tertiarySystemFill))
                    HStack(spacing: 1) {
                        if budget.usedTokens > 0 {
                            Rectangle()
                                .fill(Color.cyan)
                                .frame(width: max(2, inputW))
                        }
                        if budget.thinkingTokens > 0 {
                            Rectangle()
                                .fill(Color.purple)
                                .frame(width: max(2, thinkW))
                        }
                        if budget.responseTokens > 0 {
                            Rectangle()
                                .fill(Color.orange)
                                .frame(width: max(2, replyW))
                        }
                    }
                    .frame(maxWidth: width, alignment: .leading)
                    .clipShape(Capsule())
                }
            }
            .frame(height: 9)

            // Breakdown legend with token count and percentage
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 10) {
                    dot(.cyan, "入力 \(budget.usedTokens) (\(percent(budget.usedTokens))%)")
                    if budget.thinkingTokens > 0 {
                        dot(.purple, "思考 \(budget.thinkingTokens) (\(percent(budget.thinkingTokens))%)")
                    }
                    dot(.orange, "応答 \(budget.responseTokens) (\(percent(budget.responseTokens))%)")
                }
                HStack(spacing: 10) {
                    dot(Color(.tertiaryLabel), "空き \(budget.freeTokens) (\(percent(budget.freeTokens))%)")
                    Spacer()
                    let kvBytes = ModelMemoryEstimator.kvCacheBytes(
                        contextSize: budget.contextTotalTokens,
                        kvQuantized: kvQuantized
                    )
                    Text("KV目安 \(modelBytes(kvBytes))")
                }
            }
            .font(.caption2)
            .foregroundStyle(.secondary)

            if !compact {
                HStack {
                    Text("使用合計: \(budget.allocatedTotalTokens) / \(budget.contextTotalTokens) トークン (\(percent(budget.allocatedTotalTokens))%)")
                    Spacer()
                    Text("履歴 \(budget.currentHistoryTurns)/\(budget.maxHistoryTurns)")
                }
                .font(.caption2)
                .foregroundStyle(.secondary)
            }

            if budget.isOverBudget {
                Label(
                    "入力＋思考＋応答がコンテキスト総量を超えています。コンテキストサイズを増やすか上限を下げてください。",
                    systemImage: "exclamationmark.triangle.fill"
                )
                .font(.caption2)
                .foregroundStyle(.red)
            }
        }
        .padding(.vertical, 2)
    }

    private func dot(_ color: Color, _ label: String) -> some View {
        HStack(spacing: 4) {
            Circle()
                .fill(color)
                .frame(width: 7, height: 7)
            Text(label)
                .lineLimit(1)
        }
    }
}

/// Visual bar showing estimated memory usage for a single model against the device's app memory ceiling.
struct ModelMemoryBar: View {
    let estimatedBytes: Int64
    let limitBytes: Int64
    var label: String = "推定メモリ"

    private var ratio: Double {
        guard limitBytes > 0 else { return 0 }
        return Double(estimatedBytes) / Double(limitBytes)
    }

    private var barColor: Color {
        if ratio >= 0.90 { return .red }
        if ratio >= 0.65 { return .orange }
        return .green
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text("\(label): 約 \(modelBytes(estimatedBytes))")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                Spacer()
                Text("\(Int(min(999, round(ratio * 100))))%")
                    .font(.caption2.weight(.semibold))
                    .monospacedDigit()
                    .foregroundStyle(barColor)
            }
            GeometryReader { geo in
                ZStack(alignment: .leading) {
                    Capsule()
                        .fill(Color(.tertiarySystemFill))
                    Capsule()
                        .fill(barColor)
                        .frame(width: max(4, geo.size.width * min(1, ratio)))
                }
            }
            .frame(height: 6)
        }
    }
}

/// Stacked bar showing combined ASR + LLM + TTS estimated memory vs app memory limit.
struct CombinedMemoryBarView: View {
    let asrBytes: Int64
    let llmBytes: Int64
    let ttsBytes: Int64
    let snapshot: DeviceMemorySnapshot
    let isSequentialOffload: Bool

    private var peakBytes: Int64 {
        if isSequentialOffload {
            return max(asrBytes, max(llmBytes, ttsBytes))
        }
        return asrBytes + llmBytes + ttsBytes
    }

    private var totalCombinedBytes: Int64 {
        asrBytes + llmBytes + ttsBytes
    }

    private var limit: Int64 {
        max(1, snapshot.processLimit)
    }

    private var peakRatio: Double {
        Double(peakBytes) / Double(limit)
    }

    private var statusColor: Color {
        if peakRatio >= 0.92 { return .red }
        if peakRatio >= 0.72 { return .orange }
        return .green
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Label("合計推定メモリ", systemImage: "memorychip")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                Spacer()
                Text("\(modelBytes(totalCombinedBytes)) / 上限目安 \(modelBytes(limit))")
                    .font(.caption.weight(.semibold))
                    .monospacedDigit()
                    .foregroundStyle(statusColor)
            }

            GeometryReader { geo in
                let width = geo.size.width
                let asrW = width * min(1, Double(asrBytes) / Double(limit))
                let llmW = width * min(1, Double(llmBytes) / Double(limit))
                let ttsW = width * min(1, Double(ttsBytes) / Double(limit))
                ZStack(alignment: .leading) {
                    Capsule()
                        .fill(Color(.tertiarySystemFill))
                    HStack(spacing: 1) {
                        if asrBytes > 0 {
                            Rectangle()
                                .fill(Color.cyan)
                                .frame(width: max(2, asrW))
                        }
                        if llmBytes > 0 {
                            Rectangle()
                                .fill(Color.purple)
                                .frame(width: max(2, llmW))
                        }
                        if ttsBytes > 0 {
                            Rectangle()
                                .fill(Color.orange)
                                .frame(width: max(2, ttsW))
                        }
                    }
                    .frame(maxWidth: width, alignment: .leading)
                    .clipShape(Capsule())
                }
            }
            .frame(height: 9)

            HStack(spacing: 10) {
                legendDot(color: .cyan, label: "ASR \(modelBytes(asrBytes))")
                legendDot(color: .purple, label: "LLM \(modelBytes(llmBytes))")
                legendDot(color: .orange, label: "TTS \(modelBytes(ttsBytes))")
            }
            .font(.caption2)
            .foregroundStyle(.secondary)

            HStack {
                Text("実使用: \(modelBytes(snapshot.appFootprint))")
                if snapshot.availableBudget > 0 {
                    Text("・残り利用可能: \(modelBytes(snapshot.availableBudget))")
                }
                Spacer()
                if isSequentialOffload {
                    Text("順次解放ピーク: \(modelBytes(peakBytes))")
                        .foregroundStyle(.blue)
                }
            }
            .font(.caption2)
            .foregroundStyle(.secondary)

            if peakRatio >= 0.92 {
                Label("メモリ上限に近いため、軽量モデルへの変更や省メモリモードを推奨します。", systemImage: "exclamationmark.triangle.fill")
                    .font(.caption2)
                    .foregroundStyle(.red)
            }
        }
        .padding(.vertical, 2)
    }

    private func legendDot(color: Color, label: String) -> some View {
        HStack(spacing: 4) {
            Circle()
                .fill(color)
                .frame(width: 7, height: 7)
            Text(label)
                .lineLimit(1)
        }
    }
}

/// Evaluates whether selecting a candidate model will fit in RAM together with the other two active models
/// under Fast Response (all-resident) mode.
struct FastResponseFitView: View {
    let candidateBytes: Int64
    let otherModelsBytes: Int64
    let limitBytes: Int64

    private var totalBytes: Int64 {
        candidateBytes + otherModelsBytes
    }

    private var ratio: Double {
        guard limitBytes > 0 else { return 0 }
        return Double(totalBytes) / Double(limitBytes)
    }

    private var badge: (text: String, icon: String, color: Color) {
        if ratio <= 0.82 {
            return ("高速応答OK（合計約 \(modelBytes(totalBytes))）", "bolt.fill", .green)
        }
        if ratio <= 0.95 {
            return ("高速応答ギリギリ（合計約 \(modelBytes(totalBytes))）", "exclamationmark.triangle.fill", .orange)
        }
        return ("高速応答は超過 → 高知能モード推奨（合計約 \(modelBytes(totalBytes))）", "brain.head.profile", .red)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 4) {
                Image(systemName: badge.icon)
                    .font(.caption2)
                Text(badge.text)
                    .font(.caption2.weight(.semibold))
                    .lineLimit(2)
                Spacer(minLength: 4)
                Text("\(Int(min(999, round(ratio * 100))))%")
                    .font(.caption2.weight(.bold))
                    .monospacedDigit()
            }
            .foregroundStyle(badge.color)

            GeometryReader { geo in
                let width = geo.size.width
                let otherW = width * min(1, Double(otherModelsBytes) / Double(max(1, limitBytes)))
                let candW = width * min(1, Double(candidateBytes) / Double(max(1, limitBytes)))
                ZStack(alignment: .leading) {
                    Capsule()
                        .fill(Color(.tertiarySystemFill))
                    HStack(spacing: 1) {
                        if otherModelsBytes > 0 {
                            Rectangle()
                                .fill(Color.secondary.opacity(0.45))
                                .frame(width: max(2, otherW))
                        }
                        if candidateBytes > 0 {
                            Rectangle()
                                .fill(badge.color)
                                .frame(width: max(3, candW))
                        }
                    }
                    .frame(maxWidth: width, alignment: .leading)
                    .clipShape(Capsule())
                }
            }
            .frame(height: 6)
        }
    }
}
