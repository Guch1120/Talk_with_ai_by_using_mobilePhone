import Darwin
import Foundation
import llama
import os

enum ModelMemoryFit: Sendable, Equatable {
    case comfortable
    case tight
    case tooLarge

    static func estimate(
        sizeBytes: Int64,
        physicalMemory: UInt64 = ProcessInfo.processInfo.physicalMemory
    ) -> ModelMemoryFit {
        let ratio = Double(sizeBytes) / Double(max(physicalMemory, 1))
        if ratio <= 0.45 { return .comfortable }
        if ratio <= 0.62 { return .tight }
        return .tooLarge
    }

    var label: String {
        switch self {
        case .comfortable: return "余裕あり"
        case .tight: return "メモリ注意"
        case .tooLarge: return "容量超過の恐れ"
        }
    }
}

struct InstalledLLM: Identifiable, Sendable, Equatable {
    let url: URL
    let size: Int64
    let addedAt: Date

    init(url: URL, size: Int64, addedAt: Date = .distantPast) {
        self.url = url
        self.size = size
        self.addedAt = addedAt
    }

    var id: String { url.lastPathComponent }
    var name: String { url.deletingPathExtension().lastPathComponent }
    var isProjector: Bool { id.lowercased().contains("mmproj") }
    /// Guesses words for an LLM (`LLMDraftModel`), cannot talk by itself.
    var isDraft: Bool { LLMDraftModel.isDraft(id) }
    /// What an LLM learned for planning (`LLMTaskContext`), not a model of its own.
    var isPlanAdapter: Bool { LLMTaskContext.isAdapter(id) }
    var isQAT: Bool { name.lowercased().contains("qat") }
    var fit: ModelMemoryFit { ModelMemoryFit.estimate(sizeBytes: size) }
    var estimatedParameterBillions: Double? { HubRepository.extractParameterBillions(from: name) }
    var parameterBadge: String? { estimatedParameterBillions.map(HubRepository.formatParameterBadge) }
    var quantTag: String? { HubModelFile.extractQuantTag(from: name) }

    func matchesQuantFilter(_ filter: GGUFQuantFilter) -> Bool {
        filter.matches(filename: name, isQAT: isQAT)
    }
}

struct LLMLoadResult: Sendable {
    let architecture: String?
    let supportsAudio: Bool
    let contextSize: Int
    let requestedContextSize: Int
    let contextDowngraded: Bool
    let projectorSkipped: Bool
    let toolDialect: ToolCallDialect
}

struct ConversationTurn: Identifiable, Sendable, Equatable {
    let id = UUID()
    let user: String
    let assistant: String
}

enum LLMSamplingPreset: String, CaseIterable, Identifiable, Sendable {
    case natural
    case stable
    case creative
    case greedy

    var id: String { rawValue }

    var label: String {
        switch self {
        case .natural: return "自然（推奨）"
        case .stable: return "安定・正確"
        case .creative: return "創造的"
        case .greedy: return "Greedy"
        }
    }

    var summary: String {
        switch self {
        case .natural: return "日本語会話向けの標準バランス（Qwen3/Gemma 4推奨寄り）"
        case .stable: return "低温度で言い回しを安定させ、しりとり等のルール遵守を重視"
        case .creative: return "表現の幅を広げて雑談のバリエーションを増やす"
        case .greedy: return "常に確率最大のトークンを選択（再現テスト用・繰り返し注意）"
        }
    }

    var values: (temperature: Double, topP: Double, topK: Int, minP: Double, repeatPenalty: Double) {
        switch self {
        case .natural: return (0.70, 0.85, 40, 0.05, 1.10)
        case .stable: return (0.35, 0.80, 20, 0.10, 1.08)
        case .creative: return (0.90, 0.95, 64, 0.03, 1.12)
        case .greedy: return (0.00, 1.00, 0, 0.00, 1.00)
        }
    }
}

struct LLMGenerationSettings: Sendable, Equatable {
    static let autoContextSizeKey = "llm.autoContextSize"
    static let contextSizeTokensKey = "llm.contextSizeTokens"
    static let thinkingEnabledKey = "llm.thinkingEnabled"
    static let thinkingBudgetTokensKey = "llm.thinkingBudgetTokens"
    static let maxResponseTokensKey = "llm.maxResponseTokens"
    static let temperatureKey = "llm.temperature"
    static let topPKey = "llm.topP"
    static let topKKey = "llm.topK"
    static let minPKey = "llm.minP"
    static let repeatPenaltyKey = "llm.repeatPenalty"

    static let defaultContextSizeTokens = 2048
    static let contextSizeOptions = [1024, 2048, 4096, 8192]
    static let defaultMaxResponseTokens = 256
    static let defaultThinkingBudgetTokens = 384

    /// Computes a safe, responsive context window based on device RAM and remaining Jetsam headroom.
    static func recommendedContextSize(
        availableBytes: Int64 = Int64(os_proc_available_memory()),
        physicalBytes: UInt64 = ProcessInfo.processInfo.physicalMemory
    ) -> Int {
        let gb: Int64 = 1_073_741_824
        if physicalBytes >= UInt64(8 * gb) && availableBytes >= Int64(2.2 * Double(gb)) {
            return 8192
        }
        if physicalBytes >= UInt64(6 * gb) && availableBytes >= Int64(1.1 * Double(gb)) {
            return 4096
        }
        if availableBytes >= Int64(0.6 * Double(gb)) {
            return 2048
        }
        return 1024
    }

    let autoContextSize: Bool
    let contextSizeTokens: Int
    let thinkingEnabled: Bool
    let thinkingBudgetTokens: Int
    let maxResponseTokens: Int
    let temperature: Double
    let topP: Double
    let topK: Int
    let minP: Double
    let repeatPenalty: Double

    static func load(from defaults: UserDefaults = .standard) -> LLMGenerationSettings {
        let preset = LLMSamplingPreset.natural.values
        let autoCtx = defaults.object(forKey: autoContextSizeKey) as? Bool ?? true
        let rawCtx = defaults.object(forKey: contextSizeTokensKey) as? Int ?? defaultContextSizeTokens
        let manualCtx = contextSizeOptions.contains(rawCtx) ? rawCtx : min(8192, max(1024, rawCtx))
        let ctxSize = autoCtx ? recommendedContextSize() : manualCtx
        let thinking = defaults.object(forKey: thinkingEnabledKey) as? Bool ?? false
        let rawThinkBudget = defaults.object(forKey: thinkingBudgetTokensKey) as? Int ?? defaultThinkingBudgetTokens
        let thinkBudget = min(2048, max(128, rawThinkBudget))
        let rawMax = defaults.object(forKey: maxResponseTokensKey) as? Int ?? defaultMaxResponseTokens
        let maxTokens = min(2048, max(64, rawMax))
        let temp = defaults.object(forKey: temperatureKey) as? Double ?? preset.temperature
        let topP = defaults.object(forKey: topPKey) as? Double ?? preset.topP
        let topK = defaults.object(forKey: topKKey) as? Int ?? preset.topK
        let minP = defaults.object(forKey: minPKey) as? Double ?? preset.minP
        let repeatPenalty = defaults.object(forKey: repeatPenaltyKey) as? Double ?? preset.repeatPenalty
        return LLMGenerationSettings(
            autoContextSize: autoCtx,
            contextSizeTokens: ctxSize,
            thinkingEnabled: thinking,
            thinkingBudgetTokens: thinkBudget,
            maxResponseTokens: maxTokens,
            temperature: min(1.5, max(0.0, temp)),
            topP: min(1.0, max(0.1, topP)),
            topK: min(100, max(0, topK)),
            minP: min(0.5, max(0.0, minP)),
            repeatPenalty: min(1.5, max(1.0, repeatPenalty))
        )
    }

    var effectiveGenerationLimit: Int {
        thinkingEnabled ? maxResponseTokens + thinkingBudgetTokens : maxResponseTokens
    }

    var matchedPreset: LLMSamplingPreset? {
        for preset in LLMSamplingPreset.allCases {
            let v = preset.values
            if abs(temperature - v.temperature) < 0.015,
               abs(topP - v.topP) < 0.015,
               topK == v.topK,
               abs(minP - v.minP) < 0.015,
               abs(repeatPenalty - v.repeatPenalty) < 0.015 {
                return preset
            }
        }
        return nil
    }
}

/// Captures llama.cpp warnings and errors so load failures can explain their root cause on-device.
private enum LlamaLogCapture {
    private static let lock = NSLock()
    private static var lines: [String] = []
    private static var pending = ""
    private static var pendingLevel = GGML_LOG_LEVEL_NONE
    private static let capacity = 8

    static let install: Void = {
        let callback: ggml_log_callback = { level, text, _ in
            guard let text else { return }
            LlamaLogCapture.handle(level: level, text: text)
        }
        llama_log_set(callback, nil)
    }()

    static func reset() {
        lock.lock()
        defer { lock.unlock() }
        lines.removeAll()
        pending = ""
    }

    static func summary() -> String? {
        lock.lock()
        defer { lock.unlock() }
        return lines.isEmpty ? nil : String(lines.suffix(3).joined(separator: " | ").prefix(400))
    }

    private static func handle(level: ggml_log_level, text: UnsafePointer<CChar>) {
        lock.lock()
        defer { lock.unlock() }
        if level.rawValue != GGML_LOG_LEVEL_CONT.rawValue { pendingLevel = level }
        guard pendingLevel.rawValue != GGML_LOG_LEVEL_DEBUG.rawValue else { return }
        fputs(text, stderr)
        let keep = pendingLevel.rawValue == GGML_LOG_LEVEL_WARN.rawValue
            || pendingLevel.rawValue == GGML_LOG_LEVEL_ERROR.rawValue
        guard keep else { return }
        pending += String(cString: text)
        while let newline = pending.firstIndex(of: "\n") {
            let line = pending[..<newline].trimmingCharacters(in: .whitespaces)
            pending = String(pending[pending.index(after: newline)...])
            if !line.isEmpty { lines.append(line) }
        }
        if lines.count > capacity { lines.removeFirst(lines.count - capacity) }
    }
}

actor LocalLanguageModel {
    /// Two-way questions to the loaded model, answerable while this actor generates a reply.
    nonisolated let judges = LLMJudgeBox()
    private var session: GGUFSession? {
        didSet { judges.set(session?.judge) }
    }
    private var loadedID: String?

    static let directory = URL.applicationSupportDirectory.appending(path: "Models")
    private static let selectionKey = "models.activeGGUF"
    private static let projectorKey = "models.activeProjector"

    static var modelURL: URL {
        let selection = UserDefaults.standard.string(forKey: selectionKey) ?? "conversation.gguf"
        return directory.appending(path: (selection as NSString).lastPathComponent)
    }

    static var projectorURL: URL? {
        guard let selection = UserDefaults.standard.string(forKey: projectorKey), !selection.isEmpty else {
            return nil
        }
        let url = directory.appending(path: (selection as NSString).lastPathComponent)
        return FileManager.default.fileExists(atPath: url.path) ? url : nil
    }

    static func registeredModels() -> [InstalledLLM] {
        allGGUFFiles().filter { !$0.isProjector && !$0.isDraft && !$0.isPlanAdapter }
    }

    static func registeredProjectors() -> [InstalledLLM] {
        allGGUFFiles().filter { $0.isProjector }
    }

    private static func allGGUFFiles() -> [InstalledLLM] {
        let keys: [URLResourceKey] = [.fileSizeKey, .isRegularFileKey, .creationDateKey, .contentModificationDateKey]
        let files = (try? FileManager.default.contentsOfDirectory(
            at: directory, includingPropertiesForKeys: keys,
            options: [.skipsHiddenFiles]
        )) ?? []
        return files.compactMap { url -> InstalledLLM? in
            guard url.pathExtension.lowercased() == "gguf",
                  let values = try? url.resourceValues(forKeys: Set(keys)),
                  values.isRegularFile == true, let size = values.fileSize else { return nil }
            let addedAt = values.creationDate ?? values.contentModificationDate ?? .distantPast
            return InstalledLLM(url: url, size: Int64(size), addedAt: addedAt)
        }.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    func loadedState() -> (
        modelID: String?,
        architecture: String?,
        supportsAudio: Bool,
        contextSize: Int?,
        toolDialect: ToolCallDialect?
    ) {
        (loadedID, session?.architecture, session?.supportsAudio ?? false, session?.contextSize, session?.toolDialect)
    }

    func install(_ source: URL, name: String? = nil, move: Bool = false) throws -> InstalledLLM {
        let scoped = source.startAccessingSecurityScopedResource()
        defer { if scoped { source.stopAccessingSecurityScopedResource() } }
        let basename = ((name ?? source.lastPathComponent) as NSString).lastPathComponent
        guard (basename as NSString).pathExtension.lowercased() == "gguf", !basename.hasPrefix(".") else {
            throw ConversationError.message("GGUFファイルを選んでください")
        }
        let directory = Self.directory
        var destination = directory.appending(path: basename)
        if FileManager.default.fileExists(atPath: destination.path) {
            let stem = (basename as NSString).deletingPathExtension
            destination = directory.appending(path: stem + "-" + UUID().uuidString.prefix(8) + ".gguf")
        }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let staging = directory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: staging) }
        if move {
            try FileManager.default.moveItem(at: source, to: staging)
        } else {
            try FileManager.default.copyItem(at: source, to: staging)
        }

        let header = try FileHandle(forReadingFrom: staging)
        defer { try? header.close() }
        guard try header.read(upToCount: 4) == Data("GGUF".utf8) else {
            throw ConversationError.message("GGUFファイルを選んでください")
        }
        try FileManager.default.moveItem(at: staging, to: destination)
        let size = (try? destination.resourceValues(forKeys: [.fileSizeKey]).fileSize).map(Int64.init) ?? 0
        return InstalledLLM(url: destination, size: size, addedAt: Date())
    }

    func setProjector(_ projector: InstalledLLM?) {
        if let projector {
            UserDefaults.standard.set(projector.id, forKey: Self.projectorKey)
        } else {
            UserDefaults.standard.removeObject(forKey: Self.projectorKey)
        }
        // Unload current session so the projector change takes effect on next load.
        session = nil
        loadedID = nil
    }

    func select(_ model: InstalledLLM) async throws -> LLMLoadResult {
        let targetURL = model.url
        let projURL = Self.projectorURL
        let desiredContextSize = LLMGenerationSettings.load().contextSizeTokens
        if loadedID == model.id,
           let session,
           session.requestedProjectorPath == projURL?.path,
           session.requestedContextSize == desiredContextSize {
            UserDefaults.standard.set(model.id, forKey: Self.selectionKey)
            return LLMLoadResult(
                architecture: session.architecture,
                supportsAudio: session.supportsAudio,
                contextSize: session.contextSize,
                requestedContextSize: session.requestedContextSize,
                contextDowngraded: session.contextDowngraded,
                projectorSkipped: session.projectorSkipped,
                toolDialect: session.toolDialect
            )
        }
        session = nil
        loadedID = nil
        let loaded = try await Task.detached(priority: .userInitiated) {
            try GGUFSession(url: targetURL, projectorURL: projURL, contextSize: desiredContextSize)
        }.value
        UserDefaults.standard.set(model.id, forKey: Self.selectionKey)
        session = loaded
        loadedID = model.id
        return LLMLoadResult(
            architecture: loaded.architecture,
            supportsAudio: loaded.supportsAudio,
            contextSize: loaded.contextSize,
            requestedContextSize: loaded.requestedContextSize,
            contextDowngraded: loaded.contextDowngraded,
            projectorSkipped: loaded.projectorSkipped,
            toolDialect: loaded.toolDialect
        )
    }

    func unload() {
        session = nil
        loadedID = nil
    }

    func delete(_ model: InstalledLLM) throws {
        if loadedID == model.id || (model.isProjector && session?.projectorPath == model.url.path) {
            session = nil
            loadedID = nil
        }
        if FileManager.default.fileExists(atPath: model.url.path) {
            try FileManager.default.removeItem(at: model.url)
        }
        if UserDefaults.standard.string(forKey: Self.selectionKey) == model.id {
            UserDefaults.standard.removeObject(forKey: Self.selectionKey)
        }
        if UserDefaults.standard.string(forKey: Self.projectorKey) == model.id {
            UserDefaults.standard.removeObject(forKey: Self.projectorKey)
        }
    }

    /// Pre-evaluates the stable system prompt (+ tool instruction if active) and conversation history
    /// into the KV cache while the user is speaking so post-ASR prefill latency approaches 0 ms.
    func warmUpPrefix(system: String, history: [ConversationTurn]) {
        guard let session else { return }
        let searchSettings = WebSearchSettings.load()
        let effectiveSystem: String
        if searchSettings.mode == .auto,
           searchSettings.strategy == .nativeToolFirst,
           session.toolDialect.supportsNativeLazyGrammar {
            effectiveSystem = "\(system)\n\n\(session.toolDialect.toolSystemInstruction())"
        } else {
            effectiveSystem = system
        }
        session.warmUpPrefix(system: effectiveSystem, history: history)
    }

    func isSessionLoaded() -> Bool {
        session != nil
    }

    /// For work next to the conversation. Hold it only while working: it keeps the model in memory.
    func taskContext() throws -> LLMTaskContext {
        guard let session else { throw ConversationError.message("LLMモデルが未ロードです") }
        return session.tasks
    }

    /// For looking at pictures. Hold it only while working, as above.
    func eyes() throws -> LLMEyes {
        guard let session else { throw ConversationError.message("LLMモデルが未ロードです") }
        return session.eyes
    }

    /// Runs a lightweight auxiliary JSON/summarization task (e.g. Local Dreaming) without
    /// web search, thinking mode, or disturbing the main conversation KV cache.
    func generateAuxiliaryText(prompt: String, system: String, maxTokens: Int = 768) throws -> String {
        guard let session else {
            throw ConversationError.message("LLMモデルが未ロードです")
        }
        return try session.generate(
            system: system,
            user: prompt,
            history: [],
            maxTokensOverride: maxTokens,
            temperatureOverride: 0.2,
            forceDisableThinking: true,
            cacheResult: false,
            onPhrase: nil
        )
    }

    func reply(to text: String, system: String, history: [ConversationTurn],
               onPhrase: (@Sendable (String) -> Void)? = nil) async throws -> String {
        let result = try await replyWithWebSearch(
            to: text,
            system: system,
            history: history,
            onPhrase: onPhrase
        )
        return result.reply
    }

    func replyWithWebSearch(
        to text: String,
        system: String,
        history: [ConversationTurn],
        forceSearch: Bool = false,
        allowSearch: Bool = true,
        overrideQuery: String? = nil,
        robot: RobotCompanion? = nil,
        onStatus: (@Sendable (String) -> Void)? = nil,
        onPartialText: (@Sendable (String) -> Void)? = nil,
        onPhrase: (@Sendable (String) -> Void)? = nil
    ) async throws -> (reply: String, outcome: WebSearchOutcome?) {
        let runtime = try await ensureSession()
        let searchSettings = WebSearchSettings.load()
        let effectiveMode: WebSearchMode = forceSearch ? .always : searchSettings.mode

        if !allowSearch {
            // The app wrote this prompt, not the user, so it must not trigger a search. The system prompt still
            // has to equal the one `warmUpPrefix` caches.
            let dialect = runtime.toolDialect
            let hasTools = searchSettings.mode == .auto
                && searchSettings.strategy == .nativeToolFirst
                && dialect.supportsNativeLazyGrammar
            let reply = try runtime.generate(
                system: hasTools ? "\(system)\n\n\(dialect.toolSystemInstruction())" : system,
                user: Self.dated(text, ToolCallDialect.formattedCurrentDate()),
                history: history,
                includeSpecialTokens: hasTools,
                toolTriggerLiteral: hasTools ? dialect.triggerLiteral : nil,
                onPartialText: onPartialText,
                onPhrase: onPhrase
            )
            if hasTools, dialect.extractQuery(from: reply) != nil { return ("[SILENT]", nil) }
            return (Self.stripControlTokens(reply), nil)
        }

        if let robot, !forceSearch, let reply = try await act(
            on: text, with: robot, runtime: runtime, system: system, history: history,
            onStatus: onStatus, onPartialText: onPartialText, onPhrase: onPhrase
        ) {
            return (reply, nil)
        }

        if effectiveMode == .off {
            let reply = try runtime.generate(
                system: system,
                user: text,
                history: history,
                onPartialText: onPartialText,
                onPhrase: onPhrase
            )
            return (reply, nil)
        }

        let currentDateText = ToolCallDialect.formattedCurrentDate()
        // Keep system prompt 100% static for maximum KV prefix cache hit rate;
        // attach current date/time right before the latest user utterance.
        let datedUserText = Self.dated(text, currentDateText)

        // 1. Always-search or explicit retry path
        if effectiveMode == .always {
            let query: String
            if let overrideQuery, !overrideQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                query = overrideQuery.trimmingCharacters(in: .whitespacesAndNewlines)
            } else {
                onStatus?("検索クエリを作成中...")
                let decision = try? runtime.decideSearchWithRouter(
                    user: text,
                    history: history,
                    currentDate: currentDateText,
                    forceQuery: true
                )
                query = decision?.query ?? text.trimmingCharacters(in: .whitespacesAndNewlines)
            }
            return try await executeSearchAndAnswer(
                runtime: runtime,
                text: datedUserText,
                baseSystem: system,
                history: history,
                query: query,
                mode: effectiveMode,
                strategyLabel: forceSearch ? "手動再検索 (DuckDuckGo)" : "常に検索 (DuckDuckGo)",
                maxResults: searchSettings.maxResults,
                onStatus: onStatus,
                onPartialText: onPartialText,
                onPhrase: onPhrase
            )
        }

        // 1.5. Auto mode: small models seldom emit a tool call while they answer, but judge correctly when asked only
        // whether a search is needed. The keyword list is the fallback when the judge gives no answer.
        let judged = await judges.score(
            .search,
            prompt: LLMJudge.searchPrompt(
                text: text,
                history: history.suffix(2).map { (user: $0.user, assistant: $0.assistant) }
            ),
            label: text,
            timeoutMs: 1200
        )
        try Task.checkCancellation()
        let wasOffered = history.last.map { ToolCallDialect.offersSearch($0.assistant) } ?? false
        let minScore = wasOffered ? LLMJudge.acceptedOfferMinScore : LLMJudge.searchMinScore
        let needsSearch = ToolCallDialect.explicitlyRequestsSearch(text)
            || (judged.map { $0 >= minScore } ?? ToolCallDialect.requiresFreshWebSearch(for: text))
        if needsSearch {
            onStatus?("検索クエリを作成中...")
            let decision = try? runtime.decideSearchWithRouter(
                user: text,
                history: history,
                currentDate: currentDateText,
                forceQuery: true
            )
            let query = decision?.query ?? text.trimmingCharacters(in: .whitespacesAndNewlines)
            return try await executeSearchAndAnswer(
                runtime: runtime,
                text: datedUserText,
                baseSystem: system,
                history: history,
                query: query,
                mode: .auto,
                strategyLabel: judged == nil ? "自動（最新情報検出）" : "自動（モデルの判断）",
                maxResults: searchSettings.maxResults,
                onStatus: onStatus,
                onPartialText: onPartialText,
                onPhrase: onPhrase
            )
        }

        // 2. Auto mode: Native Tool Calling with Lazy GBNF when supported and preferred
        if searchSettings.strategy == .nativeToolFirst,
           runtime.toolDialect.supportsNativeLazyGrammar,
           let lazyGrammar = runtime.toolDialect.lazyGrammar,
           let triggerPattern = runtime.toolDialect.triggerPattern {
            let toolSystem = "\(system)\n\n\(runtime.toolDialect.toolSystemInstruction())"
            let firstOutput = try runtime.generate(
                system: toolSystem,
                user: datedUserText,
                history: history,
                grammar: .lazy(
                    grammar: lazyGrammar,
                    triggerPattern: triggerPattern,
                    triggerLiteral: runtime.toolDialect.triggerLiteral
                ),
                includeSpecialTokens: true,
                toolTriggerLiteral: runtime.toolDialect.triggerLiteral,
                onPartialText: onPartialText,
                onPhrase: onPhrase
            )
            if let query = runtime.toolDialect.extractQuery(from: firstOutput) {
                return try await executeSearchAndAnswer(
                    runtime: runtime,
                    text: datedUserText,
                    baseSystem: system,
                    history: history,
                    query: query,
                    mode: .auto,
                    strategyLabel: runtime.toolDialect.displayName,
                    maxResults: searchSettings.maxResults,
                    onStatus: onStatus,
                    onPartialText: onPartialText,
                    onPhrase: onPhrase
                )
            }
            // No tool call emitted — phrases were already streamed live via onPhrase.
            let cleaned = Self.stripControlTokens(firstOutput)
            if ToolCallDialect.promisesSearch(cleaned) {
                // Keep the promise now; the answer follows the words already being spoken.
                try Task.checkCancellation()
                let turn = ConversationTurn(user: text, assistant: cleaned)
                let decision = try? runtime.decideSearchWithRouter(
                    user: "お願い、調べて。", history: history + [turn], currentDate: currentDateText, forceQuery: true
                )
                let query = decision?.query ?? text.trimmingCharacters(in: .whitespacesAndNewlines)
                let answer = try await executeSearchAndAnswer(
                    runtime: runtime,
                    text: "\(datedUserText)\n（あなたは今「\(cleaned.suffix(60))」と言って調べ終えたところです。前置きや同じ言葉を繰り返さず、分かったことから話してください。）",
                    baseSystem: system,
                    history: history,
                    query: query,
                    mode: .auto,
                    strategyLabel: "自動（調べると言った続き）",
                    maxResults: searchSettings.maxResults,
                    onStatus: onStatus,
                    onPartialText: { onPartialText?(cleaned + " " + $0) },
                    onPhrase: onPhrase
                )
                return (cleaned + " " + answer.reply, answer.outcome)
            }
            let outcome = WebSearchOutcome(
                mode: .auto,
                strategyLabel: runtime.toolDialect.displayName,
                didSearch: false,
                query: nil,
                hits: [],
                cooldownRemainingSeconds: nil,
                fallbackNotice: nil
            )
            return (cleaned, outcome)
        }

        // 3. Auto mode fallback or explicit GBNF Router strategy
        onStatus?("検索の必要性を判定中...")
        let decision = try runtime.decideSearchWithRouter(
            user: text,
            history: history,
            currentDate: currentDateText,
            forceQuery: false
        )
        let routerLabel = runtime.toolDialect == .gbnfRouterOnly
            ? "GBNF 事前ルーター（自動フォールバック）"
            : "GBNF 事前ルーター"
        if decision.shouldSearch, let query = decision.query {
            return try await executeSearchAndAnswer(
                runtime: runtime,
                text: datedUserText,
                baseSystem: system,
                history: history,
                query: query,
                mode: .auto,
                strategyLabel: routerLabel,
                maxResults: searchSettings.maxResults,
                onStatus: onStatus,
                onPartialText: onPartialText,
                onPhrase: onPhrase
            )
        }

        onStatus?("応答を生成中")
        let reply = try runtime.generate(
            system: system,
            user: datedUserText,
            history: history,
            onPartialText: onPartialText,
            onPhrase: onPhrase
        )
        let outcome = WebSearchOutcome(
            mode: .auto,
            strategyLabel: routerLabel,
            didSearch: false,
            query: nil,
            hits: [],
            cooldownRemainingSeconds: nil,
            fallbackNotice: nil
        )
        return (reply, outcome)
    }

    /// The date goes after the words: in front of them, the model commented on the time without being asked
    /// in 4 of 30 replies, and in none this way.
    /// Carries out a request with the robot and talks about it. Returns nil when the user only wants to talk.
    /// The words about to be spoken are written while the first plan is made, so they are ready when it is.
    private func act(
        on text: String, with robot: RobotCompanion, runtime: GGUFSession, system: String, history: [ConversationTurn],
        onStatus: (@Sendable (String) -> Void)?, onPartialText: (@Sendable (String) -> Void)?, onPhrase: (@Sendable (String) -> Void)?
    ) async throws -> String? {
        let judged = await judges.score(
            .action,
            prompt: LLMJudge.searchPrompt(text: text, history: history.suffix(2).map { (user: $0.user, assistant: $0.assistant) }),
            label: text, timeoutMs: 1200
        )
        try Task.checkCancellation()
        // A few words after the robot has moved may correct it. When that is not clear, it asks instead of guessing.
        var correction: Float = -.infinity, last: (request: String, did: String)?
        if let recent = await robot.lastAction() {
            last = recent
            correction = await judges.score(
                .correction, prompt: LLMJudge.correctionPrompt(text: text, request: recent.request, did: recent.did), label: text, timeoutMs: 1200
            ) ?? -.infinity
            try Task.checkCancellation()
        }
        let isRequest = correction >= LLMJudge.correctionMinScore || (judged ?? -.infinity) >= LLMJudge.actionMinScore
        let isUnclear = !isRequest && abs(correction) < LLMJudge.correctionMinScore
        guard isRequest || isUnclear else { return nil }
        onStatus?("行動を考えています")

        // The same beginning as every other reply, so that its cache stays useful.
        let dialect = runtime.toolDialect
        let settings = WebSearchSettings.load()
        let hasTools = settings.mode == .auto && settings.strategy == .nativeToolFirst && dialect.supportsNativeLazyGrammar
        let instructions = hasTools ? "\(system)\n\n\(dialect.toolSystemInstruction())" : system
        let line: @Sendable (String) async throws -> String = { note in
            try await self.robotLine(runtime, instructions, history, "\(Self.dated(text, ToolCallDialect.formattedCurrentDate()))\n（\(note)）")
        }
        let speech = RobotSpeech(onPartialText: onPartialText, onPhrase: onPhrase)
        if isUnclear, let last {
            // Asked to write the question freely, it swapped the two people. The corrected request in one line comes out right.
            let corrected = try await (runtime.tasks.reader ?? runtime.tasks).generate(
                system: Self.correctionInstructions, user: "元の頼み「\(last.request)」言い直し「\(text)」→",
                grammar: "root ::= [^\\n]{2,40}", maxTokens: 40, temperature: 0, adapted: false
            ).text.trimmingCharacters(in: .whitespacesAndNewlines)
            speech.say(corrected.isEmpty || corrected == last.request ? "さっきの頼みを、やり直しましょうか？" : "「\(corrected)」ということですか？")
            await robot.hasAskedBack()
            return speech.text
        }
        let turns = history.suffix(3).map { (user: String($0.user.prefix(200)), assistant: String($0.assistant.suffix(200))) }
        let result = try await robot.run(text, turns, runtime.tasks.brain(judges: judges), { event in
            switch event {
            case .willAct(let understood):
                onStatus?("ロボットが動いています")
                // Said before it moves, so that the user can stop it if it has misunderstood.
                if let words = try? await line("あなたはこの頼みを、ロボットの体で今から始めます。理解したこと: \(understood)。何をどうするつもりかを、物と相手の名前を入れて、短い一言で言ってください。まだしていないことを、したようには言わないでください。") { speech.say(words) }
            case .says(let words): speech.say(words)
            }
        })
        try Task.checkCancellation()
        if !result.hasReported {
            speech.say(try await line("あなたはこの頼みのために、ロボットの体で次のことをしました。\n\(result.summary)\n終わったことを、短い一言で伝えてください。ここに無いことは言わないでください。"))
        }
        return speech.text
    }

    private static let correctionInstructions = """
    相手は、ロボットに頼んだことを言い直しました。言い直した言葉のとおりに、元の頼みを書き直します。
    言い直しに出てきた人、物、場所が正しいほうです。元の頼みの同じ役割の言葉（人なら人、物なら物、場所なら場所）と入れ替え、ほかは変えません。書き直した頼みだけを1行で書きます。
    例: 元の頼み「傘を妹に貸して」言い直し「あ、弟やった」→ 傘を弟に貸して
    例: 元の頼み「皿を棚に戻して」言い直し「鍋の間違い」→ 鍋を棚に戻して
    """

    private func robotLine(_ runtime: GGUFSession, _ system: String, _ history: [ConversationTurn], _ user: String) throws -> String {
        try Task.checkCancellation()
        return Self.stripControlTokens(try runtime.generate(
            system: system, user: user, history: history, maxTokensOverride: 60, forceDisableThinking: true, onPhrase: nil
        ))
    }

    private static func dated(_ text: String, _ date: String) -> String {
        "\(text)\n\n（参考: 現在日時は\(date)。聞かれたときや必要なときだけ使い、自分からは触れない）"
    }

    private func executeSearchAndAnswer(
        runtime: GGUFSession,
        text: String,
        baseSystem: String,
        history: [ConversationTurn],
        query: String,
        mode: WebSearchMode,
        strategyLabel: String,
        maxResults: Int,
        onStatus: (@Sendable (String) -> Void)?,
        onPartialText: (@Sendable (String) -> Void)?,
        onPhrase: (@Sendable (String) -> Void)?
    ) async throws -> (reply: String, outcome: WebSearchOutcome) {
        onStatus?("DuckDuckGo で検索中: \(query)")
        let searchResult = await DuckDuckGoSearchClient.shared.search(query: query, maxResults: maxResults)
        try Task.checkCancellation()

        switch searchResult {
        case .success(let hits) where !hits.isEmpty:
            onStatus?("検索結果をもとに応答を生成中...")
            let contextBlock = DuckDuckGoSearchClient.formatContextBlock(query: query, hits: hits)
            // Keep baseSystem static so KV cache prefix stays warm.
            // Place the user's question FIRST so auto-trimming never cuts the user's utterance,
            // and instruct the model to ground its answer concretely in the search snippets.
            let enrichedUser = """
            ユーザーの発言:
            \(text)

            以下のWeb検索結果を最優先の根拠として、具体的な事実・日付・数値・名称を使って分かりやすく回答してください。検索結果に書かれている内容については「分かりません」「確認できません」とぼかさず答えてください。

            \(contextBlock)
            """
            let reply = try runtime.generate(
                system: baseSystem,
                user: enrichedUser,
                history: history,
                onPartialText: onPartialText,
                onPhrase: onPhrase
            )
            let outcome = WebSearchOutcome(
                mode: mode,
                strategyLabel: strategyLabel,
                didSearch: true,
                query: query,
                hits: hits,
                cooldownRemainingSeconds: nil,
                fallbackNotice: nil
            )
            return (reply, outcome)

        case .success:
            onStatus?("検索結果なし・モデルの知識で応答中...")
            let reply = try runtime.generate(
                system: baseSystem,
                user: text,
                history: history,
                onPartialText: onPartialText,
                onPhrase: onPhrase
            )
            let outcome = WebSearchOutcome(
                mode: mode,
                strategyLabel: strategyLabel,
                didSearch: true,
                query: query,
                hits: [],
                cooldownRemainingSeconds: nil,
                fallbackNotice: "「\(query)」の検索結果が見つからなかったため、モデルの知識のみで回答しました。"
            )
            return (reply, outcome)

        case .cooldown(let remainingSeconds, let reason):
            onStatus?("クールダウン中（あと\(remainingSeconds)秒）・モデルの知識で応答中...")
            let reply = try runtime.generate(
                system: baseSystem,
                user: text,
                history: history,
                onPartialText: onPartialText,
                onPhrase: onPhrase
            )
            let outcome = WebSearchOutcome(
                mode: mode,
                strategyLabel: strategyLabel,
                didSearch: false,
                query: query,
                hits: [],
                cooldownRemainingSeconds: remainingSeconds,
                fallbackNotice: "\(reason) 今回はモデルの知識のみで回答しました。クールダウン後に再検索できます。"
            )
            return (reply, outcome)

        case .failed(let reason):
            onStatus?("検索失敗・モデルの知識で応答中...")
            let reply = try runtime.generate(
                system: baseSystem,
                user: text,
                history: history,
                onPartialText: onPartialText,
                onPhrase: onPhrase
            )
            let outcome = WebSearchOutcome(
                mode: mode,
                strategyLabel: strategyLabel,
                didSearch: false,
                query: query,
                hits: [],
                cooldownRemainingSeconds: nil,
                fallbackNotice: "\(reason) 今回はモデルの知識のみで回答しました。"
            )
            return (reply, outcome)
        }
    }

    private static func stripControlTokens(_ text: String) -> String {
        var cleaned = text
        let tokens = [
            "<|im_end|>", "<|eot_id|>", "<end_of_turn>", "<turn|>",
            "<|endoftext|>", "</s>", "<tool_call>", "</tool_call>"
        ]
        for token in tokens {
            cleaned = cleaned.replacingOccurrences(of: token, with: "")
        }
        return cleaned.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    func replyToAudio(_ pcm16k: Data, system: String, history: [ConversationTurn],
                      onPhrase: (@Sendable (String) -> Void)? = nil) async throws -> String {
        let runtime = try await ensureSession()
        return try runtime.generateFromAudio(pcm16k: pcm16k, system: system, history: history, onPhrase: onPhrase)
    }

    private func ensureSession() async throws -> GGUFSession {
        let desiredContextSize = LLMGenerationSettings.load().contextSizeTokens
        if let session, session.requestedContextSize == desiredContextSize { return session }
        session = nil
        loadedID = nil
        let targetURL = Self.modelURL
        guard FileManager.default.fileExists(atPath: targetURL.path) else {
            throw ConversationError.message("「モデル」タブからGGUFモデルをロードしてください")
        }
        let projURL = Self.projectorURL
        let loaded = try await Task.detached(priority: .userInitiated) {
            try GGUFSession(url: targetURL, projectorURL: projURL, contextSize: desiredContextSize)
        }.value
        session = loaded
        loadedID = targetURL.lastPathComponent
        return loaded
    }
}

private final class GGUFSession: @unchecked Sendable {
    private static let backend: Void = {
        _ = LlamaLogCapture.install
        llama_backend_init()
    }()

    private let handle: LlamaModelHandle
    let judge: LLMJudge
    let tasks: LLMTaskContext
    let eyes: LLMEyes
    let draftName: String?
    private var drafter: LLMDrafter?
    private var model: OpaquePointer { handle.model }
    private let context: OpaquePointer
    private let vocabulary: OpaquePointer
    private let multimodal: OpaquePointer?
    private let chatTemplate: String?
    private let usesGemma4Template: Bool
    private var cachedTokens: [llama_token] = []
    let architecture: String?
    let toolDialect: ToolCallDialect
    let projectorPath: String?
    let requestedProjectorPath: String?
    let projectorSkipped: Bool
    let requestedContextSize: Int
    let contextSize: Int
    var contextDowngraded: Bool { contextSize < requestedContextSize }
    var supportsAudio: Bool { multimodal.map { mtmd_support_audio($0) } ?? false }

    enum GrammarConstraint {
        case strict(grammar: String)
        case lazy(grammar: String, triggerPattern: String, triggerLiteral: String?)
    }

    private let batchSize: Int32 = 512

    private static func performanceCoreCount() -> Int {
        var count: Int32 = 0
        var size = MemoryLayout<Int32>.size
        if sysctlbyname("hw.perflevel0.physicalcpu", &count, &size, nil, 0) == 0, count > 0 {
            return Int(count)
        }
        return max(2, ProcessInfo.processInfo.activeProcessorCount / 2)
    }

    init(url: URL, projectorURL: URL? = nil, contextSize: Int = LLMGenerationSettings.defaultContextSizeTokens) throws {
        _ = Self.backend
        LlamaLogCapture.reset()
        var parameters = llama_model_default_params()
        #if targetEnvironment(simulator)
        parameters.n_gpu_layers = 0
        #else
        parameters.n_gpu_layers = 999
        #endif
        guard let model = llama_model_load_from_file(url.path, parameters) else {
            let detail = LlamaLogCapture.summary()
            throw ConversationError.message(
                detail.map { "GGUFモデルをロードできません: \($0)" } ?? "GGUFモデルをロードできません"
            )
        }
        // Query actual Apple Silicon P-core count (2 on iPhone A13-A18, 4 on iPad M-series)
        // so token decode stays on P-cores without E-core Metal sync stalls.
        let pCoreCount = Self.performanceCoreCount()
        let decodeThreads = Int32(max(2, min(4, pCoreCount)))
        let batchThreads = Int32(max(Int(decodeThreads), min(4, ProcessInfo.processInfo.activeProcessorCount / 2)))
        let preferQ8KV = UserDefaults.standard.object(forKey: "llm.kvCacheQuantized") as? Bool ?? true
        let clampedRequested = min(8192, max(1024, contextSize))
        let bSize = UInt32(512)
        let ubSize = UInt32(256)

        // Memory safety guard: verify remaining Jetsam headroom before allocating a large KV cache.
        let availableBytes = Int64(os_proc_available_memory())
        let safetyMarginBytes: Int64 = 320 * 1_048_576
        var candidateSizes = [8192, 4096, 2048, 1024].filter { $0 <= clampedRequested }
        if !candidateSizes.contains(clampedRequested) {
            candidateSizes.insert(clampedRequested, at: 0)
        }
        if availableBytes > 0 {
            let safeCandidates = candidateSizes.filter { size in
                let kvBytes = ModelMemoryEstimator.kvCacheBytes(contextSize: size, kvQuantized: preferQ8KV)
                return kvBytes + safetyMarginBytes <= availableBytes
            }
            if !safeCandidates.isEmpty {
                candidateSizes = safeCandidates
            } else {
                // Even if headroom is tight, always try the minimum 1024 context before giving up.
                candidateSizes = [1024]
            }
        }

        func makeContext(ctx: Int, quantizedKV: Bool) -> OpaquePointer? {
            var options = llama_context_default_params()
            options.n_ctx = UInt32(ctx)
            options.n_batch = bSize
            options.n_ubatch = ubSize
            options.n_threads = decodeThreads
            options.n_threads_batch = batchThreads
            options.flash_attn_type = LLAMA_FLASH_ATTN_TYPE_ENABLED
            options.no_perf = true
            #if !targetEnvironment(simulator)
            options.offload_kqv = true
            options.op_offload = true
            #endif
            if quantizedKV {
                options.type_k = GGML_TYPE_Q8_0
                options.type_v = GGML_TYPE_Q8_0
            }
            return llama_init_from_model(model, options)
        }

        var createdContext: OpaquePointer?
        var resolvedContextSize = candidateSizes.last ?? 1024
        for size in candidateSizes {
            if preferQ8KV {
                if let quantized = makeContext(ctx: size, quantizedKV: true) {
                    createdContext = quantized
                    resolvedContextSize = size
                    break
                }
                LlamaLogCapture.reset()
                if let fallback = makeContext(ctx: size, quantizedKV: false) {
                    createdContext = fallback
                    resolvedContextSize = size
                    break
                }
            } else if let ctx = makeContext(ctx: size, quantizedKV: false) {
                createdContext = ctx
                resolvedContextSize = size
                break
            }
            LlamaLogCapture.reset()
        }

        guard let context = createdContext else {
            let detail = LlamaLogCapture.summary()
            llama_model_free(model)
            throw ConversationError.message(
                detail.map { "LLMのコンテキストを初期化できません: \($0)" } ?? "LLMのコンテキストを初期化できません"
            )
        }

        // Auto-skip incompatible mmproj instead of aborting the LLM load (e.g. Gemma 4 mmproj + LFM/Qwen).
        var createdMultimodal: OpaquePointer?
        var skippedProjector = false
        if let projectorURL {
            var mtmdParams = mtmd_context_params_default()
            #if targetEnvironment(simulator)
            mtmdParams.use_gpu = false
            #else
            mtmdParams.use_gpu = true
            #endif
            mtmdParams.n_threads = batchThreads
            mtmdParams.print_timings = false
            LlamaLogCapture.reset()
            if let mtmd = mtmd_init_from_file(projectorURL.path, model, mtmdParams) {
                createdMultimodal = mtmd
            } else {
                skippedProjector = true
            }
        }

        let handle = LlamaModelHandle(model)
        self.handle = handle
        self.context = context
        self.vocabulary = llama_model_get_vocab(model)
        self.multimodal = createdMultimodal
        self.projectorPath = createdMultimodal != nil ? projectorURL?.path : nil
        self.requestedProjectorPath = projectorURL?.path
        self.projectorSkipped = skippedProjector
        self.requestedContextSize = clampedRequested
        self.contextSize = resolvedContextSize
        let detectedTemplate = llama_model_chat_template(model, nil).map { String(cString: $0) }
        let detectedArchitecture = Self.metadata(model, "general.architecture")
        self.chatTemplate = detectedTemplate
        self.architecture = detectedArchitecture
        self.toolDialect = ToolCallDialect.detect(chatTemplate: detectedTemplate, architecture: detectedArchitecture)
        let isGemma4 = detectedArchitecture == "gemma4"
        self.usesGemma4Template = isGemma4
        let format: @Sendable (String, String) -> String = { system, user in
            Self.formatPrompt(
                system: system, user: user, history: [], thinkingEnabled: false,
                chatTemplate: detectedTemplate, usesGemma4Template: isGemma4
            )
        }
        self.judge = LLMJudge(handle: handle, format: format)
        let usesDraft = UserDefaults.standard.object(forKey: "llm.draftEnabled") as? Bool ?? true
        let draft = usesDraft ? LLMDraftModel.file(for: url).flatMap { LLMDraftModel(file: $0, target: model) } : nil
        let usesAdapter = UserDefaults.standard.object(forKey: "llm.planAdapterEnabled") as? Bool ?? true
        self.tasks = LLMTaskContext(
            handle: handle, draft: draft, adapter: usesAdapter ? LLMCompanionFile.find("plan-", for: url) : nil, hasReader: true, format: format
        )
        self.eyes = LLMEyes(handle: handle, projector: LLMCompanionFile.find("mmproj-", for: url), format: format)
        self.draftName = draft?.name
        self.drafter = draft.flatMap { LLMDrafter($0, target: context) }
    }

    deinit {
        drafter = nil
        if let multimodal { mtmd_free(multimodal) }
        llama_free(context)
        // `handle` frees the model once the judge is done with it too.
    }

    private static func metadata(_ model: OpaquePointer, _ key: String) -> String? {
        var buffer = [CChar](repeating: 0, count: 256)
        guard llama_model_meta_val_str(model, key, &buffer, buffer.count) >= 0 else { return nil }
        return String(cString: buffer)
    }

    private func formatPrompt(
        system: String,
        user: String,
        history: ArraySlice<ConversationTurn>,
        thinkingEnabled: Bool
    ) -> String {
        Self.formatPrompt(
            system: system, user: user, history: history, thinkingEnabled: thinkingEnabled,
            chatTemplate: chatTemplate, usesGemma4Template: usesGemma4Template
        )
    }

    private static func formatPrompt(
        system: String,
        user: String,
        history: ArraySlice<ConversationTurn>,
        thinkingEnabled: Bool,
        chatTemplate: String?,
        usesGemma4Template: Bool
    ) -> String {
        let rows: [(role: String, content: String)] = [("system", system)]
            + history.flatMap { [("user", $0.user), ("assistant", $0.assistant)] }
            + [("user", user)]

        if usesGemma4Template {
            var result = ""
            for (role, content) in rows {
                let mappedRole = role == "assistant" ? "model" : role
                result += "<|turn>\(mappedRole)\n\(content.trimmingCharacters(in: .whitespacesAndNewlines))<turn|>\n"
            }
            result += "<|turn>model\n"
            if !thinkingEnabled, chatTemplate?.contains("<|thought>") == true {
                result += "<|thought>\n<thought|>\n"
            }
            return result
        }

        var formatted = chatTemplate.flatMap { Self.applyTemplate($0, to: rows) }
            ?? Self.applyTemplate("chatml", to: rows)
            ?? rows.map { "\($0.role): \($0.content)" }.joined(separator: "\n") + "\nassistant: "

        // Suppress verbose reasoning blocks for spoken replies unless thinking mode is enabled.
        if !thinkingEnabled, chatTemplate?.contains("</think>") == true {
            formatted += "<think>\n\n</think>\n\n"
        }
        return formatted
    }

    private static func applyTemplate(
        _ template: String,
        to rows: [(role: String, content: String)],
        addGenerationPrompt: Bool = true
    ) -> String? {
        var pointers: [UnsafeMutablePointer<CChar>] = []
        defer { pointers.forEach { free($0) } }
        var messages: [llama_chat_message] = []
        for (role, content) in rows {
            guard let rolePointer = strdup(role), let contentPointer = strdup(content) else { return nil }
            pointers.append(rolePointer)
            pointers.append(contentPointer)
            messages.append(llama_chat_message(role: rolePointer, content: contentPointer))
        }
        var buffer = [CChar](repeating: 0, count: rows.reduce(2048) { $0 + $1.content.utf8.count * 2 + 64 })
        var length = llama_chat_apply_template(template, messages, messages.count, addGenerationPrompt, &buffer, Int32(buffer.count))
        if length > Int32(buffer.count) {
            buffer = [CChar](repeating: 0, count: Int(length) + 1)
            length = llama_chat_apply_template(template, messages, messages.count, addGenerationPrompt, &buffer, Int32(buffer.count))
        }
        guard length > 0, Int(length) <= buffer.count else { return nil }
        return String(bytes: buffer.prefix(Int(length)).map { UInt8(bitPattern: $0) }, encoding: .utf8)
    }

    /// Pre-decodes the fixed system prompt + history prefix into the KV cache so the next user turn
    /// can reuse 100% of the prefix without re-evaluating it.
    func warmUpPrefix(system: String, history: [ConversationTurn]) {
        let rows: [(role: String, content: String)] = [("system", system)]
            + history.flatMap { [("user", $0.user), ("assistant", $0.assistant)] }
        let prefixPrompt: String
        if usesGemma4Template {
            prefixPrompt = rows.map { role, content in
                let mappedRole = role == "assistant" ? "model" : role
                return "<|turn>\(mappedRole)\n\(content.trimmingCharacters(in: .whitespacesAndNewlines))<turn|>\n"
            }.joined()
        } else {
            prefixPrompt = chatTemplate.flatMap { Self.applyTemplate($0, to: rows, addGenerationPrompt: false) }
                ?? Self.applyTemplate("chatml", to: rows, addGenerationPrompt: false)
                ?? rows.map { "\($0.role): \($0.content)" }.joined(separator: "\n") + "\n"
        }
        let budget = max(128, contextSize - 384)
        var tokens = [llama_token](repeating: 0, count: budget)
        let count = llama_tokenize(vocabulary, prefixPrompt, Int32(prefixPrompt.utf8.count), &tokens, Int32(budget), true, true)
        guard count > 0 else { return }
        let prefixTokens = Array(tokens.prefix(Int(count)))

        var reused = 0
        while reused < prefixTokens.count, reused < cachedTokens.count, cachedTokens[reused] == prefixTokens[reused] {
            reused += 1
        }
        if reused == prefixTokens.count {
            // Already 100% warm in KV cache.
            return
        }
        let memory = llama_get_memory(context)
        do {
            if reused > 0, llama_memory_seq_rm(memory, 0, llama_pos(reused), -1) {
                _ = try decodeTokens(Array(prefixTokens[reused...]), from: llama_pos(reused))
            } else {
                llama_memory_clear(memory, true)
                cachedTokens.removeAll()
                _ = try decodeTokens(prefixTokens, from: 0)
            }
            cachedTokens = prefixTokens
        } catch {
            cachedTokens.removeAll()
        }
    }

    func decideSearchWithRouter(
        user: String,
        history: [ConversationTurn],
        currentDate: String,
        forceQuery: Bool
    ) throws -> (shouldSearch: Bool, query: String?) {
        let routerSystem: String
        if forceQuery {
            routerSystem = """
            現在日時: \(currentDate)
            ユーザーの発言をDuckDuckGoで調べるための最適な日本語検索クエリを1つだけ作ってください。
            短い返事のときは、直前の会話で調べると言った内容にしてください。
            「来月」「昨日」などは現在日時から具体的な年月日に直してください。音声認識の誤字は直してください。
            必ずJSONのみで {"search":true,"query":"検索キーワード"} の形式で出力してください。
            """
        } else {
            routerSystem = """
            現在日時: \(currentDate)
            ユーザーの発言に答えるために最新のインターネット検索（天気・ニュース・最新情報・知らない固有名詞など）が必要か判定してください。
            雑談・挨拶・しりとり・一般常識・計算は検索不要です。
            不要なら {"search":false}、必要なら {"search":true,"query":"簡潔な検索語"} のJSONのみを出力してください。
            """
        }
        let recentHistory = Array(history.suffix(3))
        let raw = try generate(
            system: routerSystem,
            user: user,
            history: recentHistory,
            grammar: .strict(grammar: ToolCallDialect.routerGrammar),
            maxTokensOverride: 48,
            temperatureOverride: 0.0,
            forceDisableThinking: true,
            cacheResult: false,
            onPhrase: nil
        )
        return ToolCallDialect.parseRouterDecision(from: raw)
    }

    func generate(
        system: String,
        user: String,
        history: [ConversationTurn],
        grammar: GrammarConstraint? = nil,
        maxTokensOverride: Int? = nil,
        temperatureOverride: Double? = nil,
        forceDisableThinking: Bool = false,
        includeSpecialTokens: Bool = false,
        toolTriggerLiteral: String? = nil,
        cacheResult: Bool = true,
        onPartialText: (@Sendable (String) -> Void)? = nil,
        onPhrase: (@Sendable (String) -> Void)?
    ) throws -> String {
        let settings = LLMGenerationSettings.load()
        let effectiveThinking = forceDisableThinking ? false : settings.thinkingEnabled
        let rawLimit = maxTokensOverride ?? settings.effectiveGenerationLimit
        // Dynamic budget: always reserve at least a minimum reply window, allow prompt (including
        // web search snippets) to use remaining context, and give all leftover context to generation.
        let minOutputReserve = min(max(64, rawLimit), max(96, min(384, contextSize / 4)))
        let maxInputBudget = max(256, contextSize - minOutputReserve)
        var tokens = [llama_token](repeating: 0, count: maxInputBudget)
        var promptCount: Int32 = 0
        for dropped in 0...history.count {
            let prompt = formatPrompt(
                system: system,
                user: user,
                history: history.dropFirst(dropped),
                thinkingEnabled: effectiveThinking
            )
            promptCount = llama_tokenize(vocabulary, prompt, Int32(prompt.utf8.count), &tokens, Int32(maxInputBudget), true, true)
            if promptCount > 0 { break }
        }
        // If still over budget (e.g. long web search snippets), progressively trim user payload so it never fails silently.
        if promptCount <= 0 && user.count > 160 {
            for ratio in [0.75, 0.55, 0.35, 0.2] {
                let keepLen = max(120, Int(Double(user.count) * ratio))
                let trimmedUser = String(user.prefix(keepLen)) + "\n…（コンテキスト長に合わせて検索・入力の一部を自動省略しました）"
                let prompt = formatPrompt(
                    system: system,
                    user: trimmedUser,
                    history: ArraySlice<ConversationTurn>(),
                    thinkingEnabled: effectiveThinking
                )
                promptCount = llama_tokenize(vocabulary, prompt, Int32(prompt.utf8.count), &tokens, Int32(maxInputBudget), true, true)
                if promptCount > 0 { break }
            }
        }
        guard promptCount > 0 else {
            throw ConversationError.message("入力が長すぎます。システムプロンプトやメモリを短くしてください")
        }
        let promptTokens = Array(tokens.prefix(Int(promptCount)))
        let remainingContext = max(32, contextSize - promptTokens.count)
        let generationLimit = min(remainingContext, max(16, rawLimit))
        let memory = llama_get_memory(context)
        var reused = 0
        let maxReusable = max(0, promptTokens.count - 1)
        while reused < maxReusable, reused < cachedTokens.count, cachedTokens[reused] == promptTokens[reused] {
            reused += 1
        }

        var nextPosition: llama_pos = 0
        if reused > 0, llama_memory_seq_rm(memory, 0, llama_pos(reused), -1) {
            nextPosition = try decodeTokens(Array(promptTokens[reused...]), from: llama_pos(reused))
        } else {
            llama_memory_clear(memory, true)
            cachedTokens.removeAll()
            nextPosition = try decodeTokens(promptTokens, from: 0)
        }

        return try sampleResponse(
            from: nextPosition,
            promptTokens: promptTokens,
            cacheResult: cacheResult,
            settings: settings,
            generationLimit: generationLimit,
            grammar: grammar,
            temperatureOverride: temperatureOverride,
            includeSpecialTokens: includeSpecialTokens,
            toolTriggerLiteral: toolTriggerLiteral,
            onPartialText: onPartialText,
            onPhrase: onPhrase
        )
    }

    func generateFromAudio(pcm16k: Data, system: String, history: [ConversationTurn],
                           onPhrase: (@Sendable (String) -> Void)?) throws -> String {
        guard let multimodal, mtmd_support_audio(multimodal) else {
            throw ConversationError.message("現在のLLMまたはmmprojは直接音声入力に対応していません")
        }
        // Convert 16kHz 16-bit PCM into float samples (clamped to 30 seconds max for Gemma 4 audio encoder).
        let maxSamples = 16_000 * 30
        let totalSamples = pcm16k.count / 2
        let startSample = max(0, totalSamples - maxSamples)
        let sampleCount = totalSamples - startSample
        guard sampleCount > 0 else {
            throw ConversationError.message("音声データが空です")
        }
        let samples: [Float] = pcm16k.withUnsafeBytes { bytes in
            (startSample..<totalSamples).map { index in
                let bits = bytes.loadUnaligned(fromByteOffset: index * 2, as: Int16.self)
                return Float(Int16(littleEndian: bits)) / 32768.0
            }
        }
        guard let bitmap = samples.withUnsafeBufferPointer({ buffer in
            mtmd_bitmap_init_from_audio(buffer.count, buffer.baseAddress)
        }) else {
            throw ConversationError.message("音声データをマルチモーダル入力に変換できませんでした")
        }
        defer { mtmd_bitmap_free(bitmap) }

        let settings = LLMGenerationSettings.load()
        let generationLimit = min(contextSize - 256, settings.effectiveGenerationLimit)
        let marker = String(cString: mtmd_default_marker())
        let prompt = formatPrompt(
            system: system,
            user: "\n\(marker)\n",
            history: history[...],
            thinkingEnabled: settings.thinkingEnabled
        )

        guard let chunks = mtmd_input_chunks_init() else {
            throw ConversationError.message("マルチモーダルチャンクを初期化できません")
        }
        defer { mtmd_input_chunks_free(chunks) }

        var bitmaps: [OpaquePointer?] = [bitmap]
        let tokenizeStatus: Int32 = prompt.withCString { cString in
            var inputText = mtmd_input_text(
                text: cString,
                text_len: strlen(cString),
                add_special: true,
                parse_special: true
            )
            return bitmaps.withUnsafeMutableBufferPointer { buffer in
                mtmd_tokenize(multimodal, chunks, &inputText, buffer.baseAddress, buffer.count)
            }
        }
        guard tokenizeStatus == 0 else {
            throw ConversationError.message("音声プロンプトのトークン化に失敗しました（code: \(tokenizeStatus)）")
        }

        llama_memory_clear(llama_get_memory(context), true)
        cachedTokens.removeAll()

        var position: llama_pos = 0
        let chunkCount = mtmd_input_chunks_size(chunks)
        for index in 0..<chunkCount {
            guard let chunk = mtmd_input_chunks_get(chunks, index) else { continue }
            let isLast = index == chunkCount - 1
            if mtmd_input_chunk_get_type(chunk) == MTMD_INPUT_CHUNK_TYPE_TEXT {
                var count = 0
                if let ptr = mtmd_input_chunk_get_tokens_text(chunk, &count), count > 0 {
                    let tokens = Array(UnsafeBufferPointer(start: ptr, count: count))
                    position = try decodeTokens(tokens, from: position)
                }
            } else {
                var newPosition: llama_pos = position
                let status = mtmd_helper_eval_chunk_single(
                    multimodal, context, chunk, position, 0, batchSize, isLast, &newPosition
                )
                guard status == 0 else {
                    let detail = LlamaLogCapture.summary()
                    throw ConversationError.message(
                        detail.map { "音声エンコード処理に失敗しました: \($0)" } ?? "音声エンコード処理に失敗しました"
                    )
                }
                position = newPosition
            }
        }
        return try sampleResponse(
            from: position,
            promptTokens: [],
            cacheResult: false,
            settings: settings,
            generationLimit: generationLimit,
            onPhrase: onPhrase
        )
    }

    private func makeGrammarSampler(_ constraint: GrammarConstraint) -> UnsafeMutablePointer<llama_sampler>? {
        switch constraint {
        case .strict(let grammar):
            return grammar.withCString { gPtr in
                "root".withCString { rPtr in
                    llama_sampler_init_grammar(vocabulary, gPtr, rPtr)
                }
            }
        case .lazy(let grammar, let triggerPattern, let triggerLiteral):
            var triggerTokens: [llama_token] = []
            if let literal = triggerLiteral, !literal.isEmpty {
                var tokBuf = [llama_token](repeating: 0, count: 4)
                let count = llama_tokenize(vocabulary, literal, Int32(literal.utf8.count), &tokBuf, 4, false, true)
                if count == 1 {
                    triggerTokens.append(tokBuf[0])
                }
            }
            let patternCStr = strdup(triggerPattern)
            defer { if let patternCStr { free(patternCStr) } }
            var patterns: [UnsafePointer<CChar>?] = [patternCStr.map { UnsafePointer($0) }]
            return grammar.withCString { gPtr in
                "root".withCString { rPtr in
                    patterns.withUnsafeMutableBufferPointer { patternBuf in
                        if triggerTokens.isEmpty {
                            return llama_sampler_init_grammar_lazy_patterns(
                                vocabulary,
                                gPtr,
                                rPtr,
                                patternBuf.baseAddress,
                                patternBuf.count,
                                nil,
                                0
                            )
                        }
                        return triggerTokens.withUnsafeBufferPointer { tokBuf in
                            llama_sampler_init_grammar_lazy_patterns(
                                vocabulary,
                                gPtr,
                                rPtr,
                                patternBuf.baseAddress,
                                patternBuf.count,
                                tokBuf.baseAddress,
                                tokBuf.count
                            )
                        }
                    }
                }
            }
        }
    }

    private func makeSampler(
        settings: LLMGenerationSettings,
        grammar: GrammarConstraint? = nil,
        temperatureOverride: Double? = nil
    ) -> UnsafeMutablePointer<llama_sampler>? {
        let chainParams = llama_sampler_chain_default_params()
        guard let chain = llama_sampler_chain_init(chainParams) else { return nil }
        let effectiveTemp = temperatureOverride ?? settings.temperature

        if settings.repeatPenalty > 1.001 && temperatureOverride == nil {
            let vocabSize = llama_vocab_n_tokens(vocabulary)
            if let penalty = llama_sampler_init_penalties(vocabSize, 64, Float(settings.repeatPenalty), 0.0, 0.0) {
                llama_sampler_chain_add(chain, penalty)
            }
        }

        if effectiveTemp <= 0.001 {
            if let grammar, let grammarSampler = makeGrammarSampler(grammar) {
                llama_sampler_chain_add(chain, grammarSampler)
            }
            if let greedy = llama_sampler_init_greedy() {
                llama_sampler_chain_add(chain, greedy)
            }
            return chain
        }

        if settings.topK > 0, let topK = llama_sampler_init_top_k(Int32(settings.topK)) {
            llama_sampler_chain_add(chain, topK)
        }
        if settings.topP < 0.999, let topP = llama_sampler_init_top_p(Float(settings.topP), 1) {
            llama_sampler_chain_add(chain, topP)
        }
        if settings.minP > 0.001, let minP = llama_sampler_init_min_p(Float(settings.minP), 1) {
            llama_sampler_chain_add(chain, minP)
        }
        if let temp = llama_sampler_init_temp(Float(effectiveTemp)) {
            llama_sampler_chain_add(chain, temp)
        }
        if let grammar, let grammarSampler = makeGrammarSampler(grammar) {
            llama_sampler_chain_add(chain, grammarSampler)
        }
        if let dist = llama_sampler_init_dist(UInt32.random(in: 0..<UInt32.max)) {
            llama_sampler_chain_add(chain, dist)
        }
        return chain
    }

    private func sampleResponse(
        from startPosition: llama_pos,
        promptTokens: [llama_token],
        cacheResult: Bool,
        settings: LLMGenerationSettings,
        generationLimit: Int,
        grammar: GrammarConstraint? = nil,
        temperatureOverride: Double? = nil,
        includeSpecialTokens: Bool = false,
        toolTriggerLiteral: String? = nil,
        onPartialText: (@Sendable (String) -> Void)? = nil,
        onPhrase: (@Sendable (String) -> Void)?
    ) throws -> String {
        guard let sampler = makeSampler(
            settings: settings,
            grammar: grammar,
            temperatureOverride: temperatureOverride
        ) else {
            cachedTokens.removeAll()
            throw ConversationError.message("LLMのサンプラーを初期化できません")
        }
        defer { llama_sampler_free(sampler) }

        var nextPosition = startPosition
        var bytes = [UInt8]()
        var generatedTokens: [llama_token] = []
        var emittedAnswerLength = 0
        var lastPartialLength = 0
        var lastPartialTime: TimeInterval = 0
        var detectedToolCall = false
        var hitEOG = false
        // Guessed tokens the model has read but not confirmed, and the place in the last batch to sample from.
        var guesses: [llama_token] = [], row: Int32 = -1
        drafter?.reset()
        drafter?.keepState(at: -1)
        func feed(_ token: llama_token) throws {
            if let guess = guesses.first, guess == token {
                guesses.removeFirst()
                row += 1
                nextPosition += 1
                return
            }
            guard let drafter else {
                nextPosition = try decodeTokens([token], from: nextPosition)
                return
            }
            if !guesses.isEmpty { llama_memory_seq_rm(llama_get_memory(context), 0, nextPosition, -1) }
            if row >= 0 { drafter.keepState(at: row) }
            let room = min(generationLimit - generatedTokens.count, contextSize - Int(nextPosition) - 2)
            guesses = drafter.guess(after: token, at: Int(nextPosition), limit: room)
            try decodeGuessed([token] + guesses, from: nextPosition)
            nextPosition += 1
            row = 0
        }
        for _ in 0..<generationLimit {
            if Task.isCancelled {
                cachedTokens.removeAll()
                throw CancellationError()
            }
            let token = llama_sampler_sample(sampler, context, row)
            if llama_vocab_is_eog(vocabulary, token) {
                hitEOG = true
                break
            }
            generatedTokens.append(token)
            var piece = [CChar](repeating: 0, count: 256)
            let count = llama_token_to_piece(vocabulary, token, &piece, 256, 0, includeSpecialTokens)
            guard count >= 0 else {
                cachedTokens.removeAll()
                throw ConversationError.message("LLMの出力を変換できません")
            }
            bytes.append(contentsOf: piece.prefix(Int(count)).map { UInt8(bitPattern: $0) })
            if (onPhrase != nil || onPartialText != nil),
               !detectedToolCall,
               let fullText = String(bytes: bytes, encoding: .utf8),
               !Self.hasOpenThinkingBlock(fullText) {
                let visible = Self.stripThinking(fullText)
                if let trigger = toolTriggerLiteral, !visible.isEmpty {
                    if visible.contains(trigger) {
                        detectedToolCall = true
                    } else if trigger.hasPrefix(visible) {
                        // Still ambiguous prefix of tool trigger; wait for next token before streaming.
                        try feed(token)
                        continue
                    }
                }
                if !detectedToolCall {
                    if let onPartialText, visible.count > lastPartialLength {
                        let now = ProcessInfo.processInfo.systemUptime
                        if now - lastPartialTime >= 0.045 || visible.count - lastPartialLength >= 4 {
                            onPartialText(visible)
                            lastPartialLength = visible.count
                            lastPartialTime = now
                        }
                    }
                    if let onPhrase, visible.count > emittedAnswerLength {
                        let startIdx = visible.index(visible.startIndex, offsetBy: emittedAnswerLength)
                        let pending = String(visible[startIdx...])
                        let lastChar = pending.last
                        let isHardPunct = lastChar.map({ "。！？.!?\n".contains($0) }) == true
                        let isSoftPunct = lastChar.map({ "、,".contains($0) }) == true
                        let isClauseBoundary = lastChar.map({ "はがをにでとのもへやねよかて ".contains($0) }) == true
                        let shouldEmit: Bool
                        if emittedAnswerLength == 0 {
                            // First phrase: fast flush at natural punctuation, or snap to a clause particle boundary
                            // instead of cutting mid-word at a fixed character count.
                            shouldEmit = (pending.count >= 4 && (isHardPunct || isSoftPunct))
                                || (pending.count >= 12 && isClauseBoundary)
                                || pending.count >= 22
                        } else {
                            shouldEmit = (pending.count >= 6 && isHardPunct)
                                || (pending.count >= 14 && isSoftPunct)
                                || (pending.count >= 28 && isClauseBoundary)
                                || pending.count >= 46
                        }
                        if shouldEmit {
                            let trimmedPending = pending.trimmingCharacters(in: .whitespacesAndNewlines)
                            if !trimmedPending.isEmpty {
                                onPhrase(trimmedPending)
                            }
                            emittedAnswerLength = visible.count
                        }
                    }
                }
            }
            try feed(token)
        }

        if cacheResult {
            cachedTokens = promptTokens + generatedTokens
        } else {
            cachedTokens.removeAll()
        }

        let raw = String(decoding: bytes, as: UTF8.self)
        let hitTokenLimit = !hitEOG && generatedTokens.count >= generationLimit
        var response = Self.stripThinking(raw).trimmingCharacters(in: .whitespacesAndNewlines)
        let isToolOutput = detectedToolCall || (toolTriggerLiteral.map { response.contains($0) } ?? false)
        if !isToolOutput {
            if let onPartialText, !response.isEmpty {
                onPartialText(response)
            }
            if let onPhrase, response.count > emittedAnswerLength {
                let startIdx = response.index(response.startIndex, offsetBy: emittedAnswerLength)
                let tail = String(response[startIdx...]).trimmingCharacters(in: .whitespacesAndNewlines)
                if !tail.isEmpty { onPhrase(tail) }
            }
            if hitTokenLimit, !response.isEmpty, toolTriggerLiteral == nil, grammar == nil {
                let spokenNotice = "出力トークンの上限に達したため、ここで区切りました。"
                onPhrase?(spokenNotice)
                response += "\n（出力トークン上限 \(generationLimit) に達したため途中で終了しました）"
                onPartialText?(response)
            }
        }
        if response.isEmpty {
            if Self.hasOpenThinkingBlock(raw) || hitTokenLimit {
                throw ConversationError.message("出力トークン数の上限（\(generationLimit)）に達したため、応答を完了できませんでした。応答上限トークンを増やすか思考モードをオフにしてください")
            }
            throw ConversationError.message("LLMの応答が空です")
        }
        return response
    }

    private static func hasOpenThinkingBlock(_ text: String) -> Bool {
        if let open = text.range(of: "<think>", options: .backwards) {
            if let close = text.range(of: "</think>", options: .backwards) {
                if open.lowerBound > close.lowerBound { return true }
            } else {
                return true
            }
        }
        if let open = text.range(of: "<|thought>", options: .backwards) {
            if let close = text.range(of: "<thought|>", options: .backwards) {
                if open.lowerBound > close.lowerBound { return true }
            } else {
                return true
            }
        }
        return false
    }

    private static func stripThinking(_ text: String) -> String {
        var cleaned = text.replacingOccurrences(
            of: "<think>[\\s\\S]*?</think>",
            with: "",
            options: .regularExpression
        )
        cleaned = cleaned.replacingOccurrences(
            of: "<\\|thought>[\\s\\S]*?<thought\\|>",
            with: "",
            options: .regularExpression
        )
        if let open = cleaned.range(of: "<think>") {
            cleaned = String(cleaned[..<open.lowerBound])
        }
        if let open = cleaned.range(of: "<|thought>") {
            cleaned = String(cleaned[..<open.lowerBound])
        }
        return cleaned.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Evaluates a few tokens and keeps the logits of each.
    private func decodeGuessed(_ tokens: [llama_token], from start: llama_pos) throws {
        var batch = llama_batch_init(Int32(tokens.count), 0, 1)
        defer { llama_batch_free(batch) }
        for (i, token) in tokens.enumerated() {
            batch.token[i] = token
            batch.pos[i] = start + llama_pos(i)
            batch.n_seq_id[i] = 1
            batch.seq_id[i]?[0] = 0
            batch.logits[i] = 1
        }
        batch.n_tokens = Int32(tokens.count)
        guard llama_decode(context, batch) == 0 else {
            cachedTokens.removeAll()
            throw ConversationError.message("LLMのトークン処理に失敗しました")
        }
    }

    private func decodeTokens(_ tokens: [llama_token], from start: llama_pos) throws -> llama_pos {
        var position = start
        var offset = 0
        var mutableTokens = tokens
        while offset < mutableTokens.count {
            if Task.isCancelled {
                cachedTokens.removeAll()
                throw CancellationError()
            }
            let length = min(Int(batchSize), mutableTokens.count - offset)
            var batch = mutableTokens.withUnsafeMutableBufferPointer { buffer in
                llama_batch_get_one(buffer.baseAddress! + offset, Int32(length))
            }
            var positions = (0..<length).map { position + llama_pos($0) }
            let status: Int32 = positions.withUnsafeMutableBufferPointer { positionBuffer in
                batch.pos = positionBuffer.baseAddress
                return mutableTokens.withUnsafeMutableBufferPointer { tokenBuffer in
                    batch.token = tokenBuffer.baseAddress! + offset
                    return llama_decode(context, batch)
                }
            }
            guard status == 0 else {
                cachedTokens.removeAll()
                let detail = LlamaLogCapture.summary()
                throw ConversationError.message(
                    detail.map { "LLMのトークン処理に失敗しました: \($0)" } ?? "LLMのトークン処理に失敗しました"
                )
            }
            position += llama_pos(length)
            offset += length
        }
        return position
    }
}

enum ConversationError: LocalizedError {
    case message(String)

    var errorDescription: String? {
        switch self {
        case let .message(message): return message
        }
    }
}
