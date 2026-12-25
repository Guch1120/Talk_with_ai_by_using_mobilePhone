import Foundation

enum WebSearchMode: String, CaseIterable, Identifiable, Sendable {
    case off
    case auto
    case always

    var id: String { rawValue }

    var label: String {
        switch self {
        case .off: return "OFF"
        case .auto: return "自動（モデル判断）"
        case .always: return "常に検索"
        }
    }

    var shortLabel: String {
        switch self {
        case .off: return "OFF"
        case .auto: return "自動"
        case .always: return "常に検索"
        }
    }
}

enum WebSearchJudgeStrategy: String, CaseIterable, Identifiable, Sendable {
    case nativeToolFirst
    case gbnfRouter

    var id: String { rawValue }

    var label: String {
        switch self {
        case .nativeToolFirst: return "ネイティブ Tool Calling 優先（Lazy GBNF）"
        case .gbnfRouter: return "GBNF 事前ルーター固定"
        }
    }

    var shortLabel: String {
        switch self {
        case .nativeToolFirst: return "Tool Calling 優先"
        case .gbnfRouter: return "GBNF ルーター"
        }
    }
}

struct WebSearchSettings: Sendable, Equatable {
    static let modeKey = "webSearch.mode"
    static let strategyKey = "webSearch.strategy"
    static let maxResultsKey = "webSearch.maxResults"

    static let defaultMaxResults = 3

    let mode: WebSearchMode
    let strategy: WebSearchJudgeStrategy
    let maxResults: Int

    static func load(from defaults: UserDefaults = .standard) -> WebSearchSettings {
        let rawMode = defaults.string(forKey: modeKey) ?? WebSearchMode.auto.rawValue
        let mode = WebSearchMode(rawValue: rawMode) ?? .auto
        let rawStrategy = defaults.string(forKey: strategyKey) ?? WebSearchJudgeStrategy.nativeToolFirst.rawValue
        let strategy = WebSearchJudgeStrategy(rawValue: rawStrategy) ?? .nativeToolFirst
        let rawMax = defaults.object(forKey: maxResultsKey) as? Int ?? defaultMaxResults
        let maxResults = min(8, max(2, rawMax))
        return WebSearchSettings(mode: mode, strategy: strategy, maxResults: maxResults)
    }
}

/// Dynamically detected tool-calling syntax from the loaded GGUF's `tokenizer.chat_template`.
enum ToolCallDialect: String, Sendable, Equatable {
    case xmlToolCall      // Qwen3 / Qwen2.5 / Hermes / SmolLM3 (<tool_call>...</tool_call>)
    case gemma4Call       // Gemma 4 (<|call:default:web_search{query:"..."}|>)
    case lfm2ToolCall     // LFM2 / LFM2.5 (<|tool_call_start|>[web_search(query="...")]<|tool_call_end|>)
    case llamaPythonTag   // Llama 3.2 (<|python_tag|>{"name":"web_search","parameters":{"query":"..."}})
    case gbnfRouterOnly   // Fallback for models without native tool-calling tags in chat_template

    static func detect(chatTemplate: String?, architecture: String?) -> ToolCallDialect {
        let template = chatTemplate ?? ""
        if template.contains("<tool_call>") {
            return .xmlToolCall
        }
        if template.contains("<|call:") || (architecture == "gemma4" && template.contains("call:")) {
            return .gemma4Call
        }
        if template.contains("<|tool_call_start|>") {
            return .lfm2ToolCall
        }
        if template.contains("<|python_tag|>") {
            return .llamaPythonTag
        }
        return .gbnfRouterOnly
    }

    var displayName: String {
        switch self {
        case .xmlToolCall: return "ネイティブ (<tool_call>)"
        case .gemma4Call: return "ネイティブ (Gemma 4 <|call:>)"
        case .lfm2ToolCall: return "ネイティブ (LFM2 <|tool_call_start|>)"
        case .llamaPythonTag: return "ネイティブ (Llama <|python_tag|>)"
        case .gbnfRouterOnly: return "GBNF 事前ルーター（タグ未検出）"
        }
    }

    var supportsNativeLazyGrammar: Bool {
        self != .gbnfRouterOnly
    }

    var triggerPattern: String? {
        switch self {
        case .xmlToolCall: return "<tool_call>"
        case .gemma4Call: return "<\\|call:"
        case .lfm2ToolCall: return "<\\|tool_call_start\\|>"
        case .llamaPythonTag: return "<\\|python_tag\\|>"
        case .gbnfRouterOnly: return nil
        }
    }

    var triggerLiteral: String? {
        switch self {
        case .xmlToolCall: return "<tool_call>"
        case .gemma4Call: return "<|call:"
        case .lfm2ToolCall: return "<|tool_call_start|>"
        case .llamaPythonTag: return "<|python_tag|>"
        case .gbnfRouterOnly: return nil
        }
    }

    /// GBNF grammar applied lazily once the model emits its native tool-call trigger.
    /// Tool name and JSON/call key structure are strictly fixed; `query` remains free-form string.
    var lazyGrammar: String? {
        let stringRule = #"""
        string ::= "\"" char+ "\""
        char ::= [^"\\\n\r\t] | "\\" ["\\/bfnrt]
        ws ::= [ \t\n]*
        """#
        switch self {
        case .xmlToolCall:
            return #"""
            root ::= "<tool_call>" ws "{\"name\":" ws "\"web_search\"," ws "\"arguments\":" ws "{\"query\":" ws string ws "}}" ws "</tool_call>"
            """# + "\n" + stringRule
        case .gemma4Call:
            return #"""
            root ::= "<|call:default:web_search{query:" string "}|>"
            """# + "\n" + stringRule
        case .lfm2ToolCall:
            return #"""
            root ::= "<|tool_call_start|>" ws "[web_search(query=" string ")]" ws "<|tool_call_end|>"
            """# + "\n" + stringRule
        case .llamaPythonTag:
            return #"""
            root ::= "<|python_tag|>" ws "{\"name\":" ws "\"web_search\"," ws "\"parameters\":" ws "{\"query\":" ws string ws "}}"
            """# + "\n" + stringRule
        case .gbnfRouterOnly:
            return nil
        }
    }

    /// Strict GBNF grammar for the pre-response router fallback.
    static let routerGrammar: String = #"""
    root ::= "{" ws "\"search\":" ws ("false" | "true," ws "\"query\":" ws string) ws "}"
    string ::= "\"" char+ "\""
    char ::= [^"\\\n\r\t] | "\\" ["\\/bfnrt]
    ws ::= [ \t]*
    """#

    /// Fixed (cache-friendly) tool instruction appended to the system prompt.
    /// Current date/time is injected at the end of the prompt (user turn) so the system prompt KV cache stays 100% warm.
    func toolSystemInstruction() -> String {
        let example: String
        switch self {
        case .xmlToolCall:
            example = #"<tool_call>{"name":"web_search","arguments":{"query":"検索キーワード"}}</tool_call>"#
        case .gemma4Call:
            example = #"<|call:default:web_search{query:"検索キーワード"}|>"#
        case .lfm2ToolCall:
            example = #"<|tool_call_start|>[web_search(query="検索キーワード")]<|tool_call_end|>"#
        case .llamaPythonTag:
            example = #"<|python_tag|>{"name":"web_search","parameters":{"query":"検索キーワード"}}"#
        case .gbnfRouterOnly:
            example = #"{"search":true,"query":"検索キーワード"}"#
        }
        return """
        利用可能なツール: web_search(query: string) — DuckDuckGo で最新情報・天気・ニュース・固有名詞などを検索します。
        ルール:
        - 最新の事実、天気、ニュース、知らない出来事・価格・発売日などインターネット検索が必要な場合のみ、回答本文を書かずに次の形式で web_search を呼び出してください:
          \(example)
        - 雑談、挨拶、しりとり、一般的な知識、計算など検索が不要な場合はツールを呼ばず、そのまま自然に回答してください。
        """
    }

    /// Extracts the `query` string if the model output contains a native tool call.
    func extractQuery(from output: String) -> String? {
        // 1. Try dialect-specific JSON or call extraction
        switch self {
        case .xmlToolCall:
            if let range = output.range(of: "<tool_call>([\\s\\S]*?)(?:</tool_call>|$)", options: .regularExpression) {
                let slice = String(output[range])
                if let query = Self.extractJSONQuery(from: slice) { return query }
            }
        case .gemma4Call:
            if let query = Self.extractPatternQuery(from: output, pattern: #"<\|call:[^}]*query\s*:\s*"((?:[^"\\]|\\.)+)""#) {
                return query
            }
        case .lfm2ToolCall:
            if let query = Self.extractPatternQuery(from: output, pattern: #"web_search\s*\(\s*query\s*=\s*"((?:[^"\\]|\\.)+)""#) {
                return query
            }
        case .llamaPythonTag:
            if let range = output.range(of: "<\\|python_tag\\|>([\\s\\S]*)$", options: .regularExpression) {
                let slice = String(output[range])
                if let query = Self.extractJSONQuery(from: slice) { return query }
            }
        case .gbnfRouterOnly:
            break
        }
        // 2. Generic fallback if model emitted JSON tool call anyway
        if output.contains("web_search"), let query = Self.extractJSONQuery(from: output) {
            return query
        }
        return nil
    }

    private static func extractJSONQuery(from text: String) -> String? {
        guard let start = text.firstIndex(of: "{"),
              let end = text.lastIndex(of: "}"),
              start < end else { return nil }
        let jsonString = String(text[start...end])
        if let data = jsonString.data(using: .utf8),
           let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            if let args = obj["arguments"] as? [String: Any], let q = args["query"] as? String {
                let trimmed = q.trimmingCharacters(in: .whitespacesAndNewlines)
                return trimmed.isEmpty ? nil : trimmed
            }
            if let params = obj["parameters"] as? [String: Any], let q = params["query"] as? String {
                let trimmed = q.trimmingCharacters(in: .whitespacesAndNewlines)
                return trimmed.isEmpty ? nil : trimmed
            }
            if let q = obj["query"] as? String {
                let trimmed = q.trimmingCharacters(in: .whitespacesAndNewlines)
                return trimmed.isEmpty ? nil : trimmed
            }
        }
        return extractPatternQuery(from: jsonString, pattern: #""query"\s*:\s*"((?:[^"\\]|\\.)+)""#)
    }

    private static func extractPatternQuery(from text: String, pattern: String) -> String? {
        guard let regex = try? NSRegularExpression(pattern: pattern),
              let match = regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
              let range = Range(match.range(at: 1), in: text) else { return nil }
        let raw = String(text[range])
        let unescaped = raw
            .replacingOccurrences(of: "\\\"", with: "\"")
            .replacingOccurrences(of: "\\\\", with: "\\")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return unescaped.isEmpty ? nil : unescaped
    }

    static func parseRouterDecision(from text: String) -> (shouldSearch: Bool, query: String?) {
        guard let start = text.firstIndex(of: "{"),
              let end = text.lastIndex(of: "}"),
              start < end,
              let data = String(text[start...end]).data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return (false, nil)
        }
        let search = obj["search"] as? Bool ?? false
        let query = (obj["query"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        if search, let query, !query.isEmpty {
            return (true, query)
        }
        return (false, nil)
    }

    static func formattedCurrentDate() -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "ja_JP")
        formatter.dateFormat = "yyyy年M月d日(E) HH:mm"
        return formatter.string(from: Date())
    }

    /// Lightweight heuristic for queries that unmistakably require live/real-time web facts,
    /// helping small 1B-3B models avoid skipping web search in `.auto` mode without hijacking
    /// general knowledge or casual conversation.
    /// The reply ends with the promise to look something up ("調べてみますね"), which small models give instead of a
    /// tool call. A question ("調べてみましょうか？") leaves the decision to the user.
    static func promisesSearch(_ reply: String) -> Bool {
        let tail = String(reply.suffix(90))
        let promise = "(調べ|検索し|探し|確認し|チェックし)て(み|き)(ます|るね|るわ|るよ|る。|る！)(?!か)|(調べ|検索し)ます(ね|。|！)"
        guard tail.range(of: promise, options: .regularExpression) == nil else { return true }
        return tail.range(of: "検索|調べ", options: .regularExpression) != nil
            && tail.range(of: "(ちょっと|少し|少々)(だけ)?(待って|お待ち)", options: .regularExpression) != nil
    }

    /// The last reply talked about looking something up, so a short "はい" may accept that.
    static func offersSearch(_ reply: String) -> Bool {
        reply.suffix(120).range(of: "検索|調べ", options: .regularExpression) != nil
    }

    /// The user names the search itself, so there is nothing to judge.
    static func explicitlyRequestsSearch(_ text: String) -> Bool {
        ["検索して", "調べて", "ググって"].contains { text.contains($0) }
    }

    static func requiresFreshWebSearch(for text: String) -> Bool {
        let normalized = text.lowercased()
        let liveTriggers = [
            "天気", "気温", "降水確率", "天気予報", "台風", "雨降", "雪降", "weather", "forecast",
            "最新ニュース", "今日のニュース", "速報", "試合結果", "今日の試合",
            "株価", "為替", "ドル円", "ビットコイン", "仮想通貨", "発売日", "今いくら", "現在の価格",
            "検索して", "調べて", "ググって", "最新情報"
        ]
        return liveTriggers.contains { normalized.contains($0) }
    }
}

struct WebSearchHit: Identifiable, Sendable, Equatable {
    let id = UUID()
    let title: String
    let url: String
    let snippet: String
    var pageExcerpt: String? = nil

    var resolvedURL: URL? {
        let trimmed = url.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let normalized = trimmed.hasPrefix("//") ? "https:\(trimmed)" : trimmed
        guard let parsed = URL(string: normalized),
              let scheme = parsed.scheme?.lowercased(),
              scheme == "http" || scheme == "https" else {
            return nil
        }
        return parsed
    }

    var displayHost: String? {
        resolvedURL?.host?.replacingOccurrences(of: "^www\\.", with: "", options: .regularExpression)
    }
}

struct WebSearchOutcome: Sendable, Equatable {
    let mode: WebSearchMode
    let strategyLabel: String
    let didSearch: Bool
    let query: String?
    let hits: [WebSearchHit]
    let cooldownRemainingSeconds: Int?
    let fallbackNotice: String?

    var canRetrySearch: Bool {
        cooldownRemainingSeconds != nil || (fallbackNotice != nil && hits.isEmpty)
    }
}

enum DuckDuckGoSearchResult: Sendable {
    case success([WebSearchHit])
    case cooldown(remainingSeconds: Int, reason: String)
    case failed(String)
}

/// On-device DuckDuckGo HTML search client (zero API keys) with rate-limit cooldown tracking.
actor DuckDuckGoSearchClient {
    static let shared = DuckDuckGoSearchClient()

    private let minIntervalSeconds: TimeInterval = 3.0
    private let rateLimitCooldownSeconds: TimeInterval = 20.0
    private var lastRequestAt: Date?
    private var blockedUntil: Date?

    func remainingCooldownSeconds(now: Date = Date()) -> Int {
        var remaining: TimeInterval = 0
        if let blockedUntil, blockedUntil > now {
            remaining = max(remaining, blockedUntil.timeIntervalSince(now))
        }
        if let lastRequestAt {
            let nextAllowed = lastRequestAt.addingTimeInterval(minIntervalSeconds)
            if nextAllowed > now {
                remaining = max(remaining, nextAllowed.timeIntervalSince(now))
            }
        }
        return Int(ceil(remaining))
    }

    func search(query: String, maxResults: Int) async -> DuckDuckGoSearchResult {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return .failed("検索クエリが空です") }

        // Direct live weather lookup via Open-Meteo (zero API keys, JMA-backed structured numbers)
        // because Japanese weather portals return generic meta descriptions in HTML snippets.
        if let weatherHit = await OpenMeteoWeatherHelper.fetchWeatherHitIfApplicable(for: trimmed) {
            return .success([weatherHit])
        }

        // Direct free Japanese news lookup via Google News RSS (zero API keys, real headlines & timestamps).
        if let newsHits = await FreeHybridSearchHelper.fetchGoogleNewsIfApplicable(for: trimmed, maxResults: maxResults),
           !newsHits.isEmpty {
            return .success(newsHits)
        }

        // Direct free Japanese Wikipedia lookup for encyclopedic / "とは" / person / work queries.
        if let wikiHits = await FreeHybridSearchHelper.fetchWikipediaIfApplicable(for: trimmed, maxResults: min(3, maxResults)),
           !wikiHits.isEmpty {
            return .success(wikiHits)
        }

        let now = Date()
        if let blockedUntil, blockedUntil > now {
            let sec = max(1, Int(ceil(blockedUntil.timeIntervalSince(now))))
            return .cooldown(
                remainingSeconds: sec,
                reason: "DuckDuckGo のアクセス制限に伴うクールダウン中です（あと約 \(sec) 秒）。"
            )
        }
        if let lastRequestAt {
            let nextAllowed = lastRequestAt.addingTimeInterval(minIntervalSeconds)
            if nextAllowed > now {
                let sec = max(1, Int(ceil(nextAllowed.timeIntervalSince(now))))
                return .cooldown(
                    remainingSeconds: sec,
                    reason: "連続検索を避けるため最小リクエスト間隔のクールダウン中です（あと約 \(sec) 秒）。"
                )
            }
        }

        lastRequestAt = now
        guard let url = URL(string: "https://html.duckduckgo.com/html/") else {
            return .failed("検索URLの生成に失敗しました")
        }

        var request = URLRequest(url: url, timeoutInterval: 10)
        request.httpMethod = "POST"
        request.setValue("application/x-www-form-urlencoded; charset=utf-8", forHTTPHeaderField: "Content-Type")
        request.setValue(
            "Mozilla/5.0 (iPhone; CPU iPhone OS 18_0 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.0 Mobile/15E148 Safari/604.1",
            forHTTPHeaderField: "User-Agent"
        )
        request.setValue("ja-JP,ja;q=0.9,en;q=0.8", forHTTPHeaderField: "Accept-Language")

        var bodyComponents = URLComponents()
        bodyComponents.queryItems = [
            URLQueryItem(name: "q", value: trimmed),
            URLQueryItem(name: "kl", value: "jp-jp")
        ]
        request.httpBody = bodyComponents.percentEncodedQuery?.data(using: .utf8)

        do {
            let (data, response) = try await URLSession.shared.data(for: request)
            guard let http = response as? HTTPURLResponse else {
                return .failed("DuckDuckGo からの応答が不正でした")
            }
            let html = String(decoding: data, as: UTF8.self)
            let lower = html.lowercased()
            if http.statusCode == 202 || http.statusCode == 429 || http.statusCode == 403
                || lower.contains("anomaly-modal") || lower.contains("bots use duckduckgo") {
                blockedUntil = Date().addingTimeInterval(rateLimitCooldownSeconds)
                let sec = Int(rateLimitCooldownSeconds)
                return .cooldown(
                    remainingSeconds: sec,
                    reason: "DuckDuckGo 側で一時的なアクセス制限（レート制限）が検出されました。約 \(sec) 秒ほど待ってから再検索してください。"
                )
            }
            guard http.statusCode == 200 else {
                return .failed("DuckDuckGo 検索エラー (HTTP \(http.statusCode))")
            }

            var hits = Self.parseHTML(html, maxResults: maxResults)
            // Enrich top hit with a short on-device page excerpt (2.5s timeout, <= 450 chars)
            // so weather/news sites whose search snippet is only a generic meta description
            // still provide actual live numbers and facts without bloating the prompt.
            // The first pages together: "best shops" articles name the shops in their headings, long after the intro.
            let pages = hits.prefix(3).enumerated().compactMap { index, hit in hit.resolvedURL.map { (index, $0) } }
            await withTaskGroup(of: (Int, String?).self) { group in
                for (index, url) in pages {
                    group.addTask { (index, await Self.fetchPageExcerpt(from: url, textLimit: index == 0 ? 450 : 160)) }
                }
                for await (index, excerpt) in group { hits[index].pageExcerpt = excerpt }
            }
            return .success(hits)
        } catch {
            return .failed("インターネット検索に接続できませんでした: \(error.localizedDescription)")
        }
    }

    private static func fetchPageExcerpt(from url: URL, textLimit: Int) async -> String? {
        var request = URLRequest(url: url, timeoutInterval: 2.5)
        request.setValue(
            "Mozilla/5.0 (iPhone; CPU iPhone OS 18_0 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.0 Mobile/15E148 Safari/604.1",
            forHTTPHeaderField: "User-Agent"
        )
        request.setValue("ja-JP,ja;q=0.9,en;q=0.8", forHTTPHeaderField: "Accept-Language")
        do {
            let (data, response) = try await URLSession.shared.data(for: request)
            guard let http = response as? HTTPURLResponse,
                  (200..<300).contains(http.statusCode),
                  data.count <= 1_500_000 else {
                return nil
            }
            let contentType = (http.value(forHTTPHeaderField: "Content-Type") ?? "").lowercased()
            if !contentType.isEmpty && !contentType.contains("text/") && !contentType.contains("html") {
                return nil
            }
            let rawHTML = String(data: data, encoding: .utf8)
                ?? String(data: data, encoding: .shiftJIS)
                ?? String(decoding: data, as: UTF8.self)
            var cleaned = rawHTML
            for tag in ["script", "style", "noscript", "svg", "nav", "header", "footer", "aside"] {
                cleaned = cleaned.replacingOccurrences(
                    of: "<\(tag)\\b[^>]*>[\\s\\S]*?</\(tag)>",
                    with: " ",
                    options: [.regularExpression, .caseInsensitive]
                )
            }
            // Prefer <main> or <article> when available to avoid boilerplate menus.
            if let mainRange = cleaned.range(of: "<(?:main|article)\\b[^>]*>([\\s\\S]*?)</(?:main|article)>", options: [.regularExpression, .caseInsensitive]) {
                cleaned = String(cleaned[mainRange])
            }
            return excerpt(fromArticle: cleaned, textLimit: textLimit)
        } catch {
            return nil
        }
    }

    static func excerpt(fromArticle html: String, textLimit: Int) -> String? {
        let text = cleanHTML(html)
        guard text.count >= 20 else { return nil }
        let headings = headings(in: html)
        let intro = String(text.prefix(textLimit))
        return headings.count >= 2 ? "見出し: \(headings.joined(separator: " / "))\n    \(intro)" : intro
    }

    /// Distinct h2-h4 headings, at most 12 and 360 characters.
    private static func headings(in html: String) -> [String] {
        guard let regex = try? NSRegularExpression(
            pattern: #"<h([2-4])\b[^>]*>([\s\S]*?)</h\1>"#, options: [.caseInsensitive]
        ) else { return [] }
        var found: [String] = []
        var length = 0
        for match in regex.matches(in: html, range: NSRange(html.startIndex..., in: html)) {
            guard let range = Range(match.range(at: 2), in: html) else { continue }
            let heading = String(cleanHTML(String(html[range])).prefix(50))
            guard heading.count >= 2, !found.contains(heading) else { continue }
            length += heading.count
            guard found.count < 12, length <= 360 else { break }
            found.append(heading)
        }
        return found
    }

    static func formatContextBlock(query: String, hits: [WebSearchHit]) -> String {
        guard !hits.isEmpty else { return "" }
        let lines = hits.enumerated().map { index, hit in
            let compactSnippet = String(hit.snippet.prefix(200))
            var block = "[\(index + 1)] \(hit.title): \(compactSnippet)"
            if let excerpt = hit.pageExcerpt, !excerpt.isEmpty {
                block += "\n    本文抜粋: \(excerpt)"
            }
            return block
        }.joined(separator: "\n")
        return """
        以下は「\(query)」の最新インターネット検索結果（DuckDuckGo）です。
        - 天気・気温・ニュース・価格・結果などの最新事実は、必ずこの検索結果の記載を優先してください。
        - 検索結果に書かれていない具体的な数値や最新事実は推測・創作せず、「検索結果からは確認できませんでした」と正直に伝えてください。
        - 一般的な補足説明はあなたの知識を使って自然に話してかまいません。
        \(lines)
        """
    }

    private static func parseHTML(_ html: String, maxResults: Int) -> [WebSearchHit] {
        // Extract each result block or pair of result__a and result__snippet
        let titlePattern = #"<a[^>]*class="[^"]*result__a[^"]*"[^>]*href="([^"]*)"[^>]*>([\s\S]*?)</a>"#
        let snippetPattern = #"<(?:a|div|span)[^>]*class="[^"]*result__snippet[^"]*"[^>]*>([\s\S]*?)</(?:a|div|span)>"#

        guard let titleRegex = try? NSRegularExpression(pattern: titlePattern, options: [.caseInsensitive]),
              let snippetRegex = try? NSRegularExpression(pattern: snippetPattern, options: [.caseInsensitive]) else {
            return []
        }

        let fullRange = NSRange(html.startIndex..., in: html)
        let titleMatches = titleRegex.matches(in: html, range: fullRange)
        let snippetMatches = snippetRegex.matches(in: html, range: fullRange)

        var hits: [WebSearchHit] = []
        for (index, match) in titleMatches.enumerated() {
            if hits.count >= maxResults { break }
            guard let urlRange = Range(match.range(at: 1), in: html),
                  let titleRange = Range(match.range(at: 2), in: html) else { continue }
            let rawURL = decodeEntities(String(html[urlRange]))
            let cleanedURL = resolveDuckDuckGoRedirect(rawURL)
            let title = cleanHTML(String(html[titleRange]))
            guard !title.isEmpty else { continue }

            var snippet = ""
            if index < snippetMatches.count,
               let sRange = Range(snippetMatches[index].range(at: 1), in: html) {
                snippet = cleanHTML(String(html[sRange]))
            }
            hits.append(WebSearchHit(title: title, url: cleanedURL, snippet: snippet))
        }
        return hits
    }

    private static func resolveDuckDuckGoRedirect(_ urlString: String) -> String {
        guard let components = URLComponents(string: urlString),
              let uddg = components.queryItems?.first(where: { $0.name == "uddg" })?.value,
              !uddg.isEmpty else {
            return urlString
        }
        return uddg
    }

    private static func cleanHTML(_ raw: String) -> String {
        let stripped = raw.replacingOccurrences(of: "<[^>]+>", with: " ", options: .regularExpression)
        let decoded = decodeEntities(stripped)
        return decoded
            .replacingOccurrences(of: "\\s+", with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func decodeEntities(_ text: String) -> String {
        var result = text
            .replacingOccurrences(of: "&amp;", with: "&")
            .replacingOccurrences(of: "&lt;", with: "<")
            .replacingOccurrences(of: "&gt;", with: ">")
            .replacingOccurrences(of: "&quot;", with: "\"")
            .replacingOccurrences(of: "&#39;", with: "'")
            .replacingOccurrences(of: "&apos;", with: "'")
            .replacingOccurrences(of: "&nbsp;", with: " ")

        // Numeric entities like &#x3042; or &#12354;
        if let regex = try? NSRegularExpression(pattern: "&#(x?[0-9A-Fa-f]+);") {
            let matches = regex.matches(in: result, range: NSRange(result.startIndex..., in: result)).reversed()
            for match in matches {
                guard let fullRange = Range(match.range(at: 0), in: result),
                      let codeRange = Range(match.range(at: 1), in: result) else { continue }
                let token = String(result[codeRange])
                let scalarValue: UInt32?
                if token.lowercased().hasPrefix("x") {
                    scalarValue = UInt32(token.dropFirst(), radix: 16)
                } else {
                    scalarValue = UInt32(token, radix: 10)
                }
                if let scalarValue, let scalar = UnicodeScalar(scalarValue) {
                    result.replaceSubrange(fullRange, with: String(scalar))
                }
            }
        }
        return result
    }
}

/// Zero-API-key live weather lookup via Open-Meteo (JMA-backed forecast for Japan)
/// so weather questions always receive concrete temperatures, conditions, and precipitation probabilities.
enum OpenMeteoWeatherHelper {
    private static let weatherKeywords = [
        "天気", "気温", "降水", "雨", "晴れ", "曇り", "雪", "台風", "予報",
        "weather", "forecast", "temperature"
    ]

    private static let japanCities: [(keywords: [String], name: String, lat: Double, lon: Double)] = [
        (["札幌", "北海道", "sapporo"], "札幌", 43.0618, 141.3545),
        (["青森"], "青森", 40.8244, 140.7400),
        (["盛岡", "岩手"], "盛岡", 39.7036, 141.1527),
        (["仙台", "宮城", "sendai"], "仙台", 38.2682, 140.8694),
        (["秋田"], "秋田", 39.7186, 140.1024),
        (["山形"], "山形", 38.2404, 140.3633),
        (["福島"], "福島", 37.7503, 140.4676),
        (["水戸", "茨城", "つくば"], "水戸", 36.3418, 140.4468),
        (["宇都宮", "栃木"], "宇都宮", 36.5658, 139.8836),
        (["前橋", "群馬", "高崎"], "前橋", 36.3911, 139.0608),
        (["さいたま", "埼玉", "大宮"], "さいたま", 35.8617, 139.6455),
        (["千葉", "船橋", "柏"], "千葉", 35.6074, 140.1065),
        (["東京", "新宿", "渋谷", "品川", "池袋", "八王子", "tokyo"], "東京", 35.6762, 139.6503),
        (["横浜", "神奈川", "川崎", "相模原", "yokohama"], "横浜", 35.4437, 139.6380),
        (["新潟"], "新潟", 37.9026, 139.0236),
        (["富山"], "富山", 36.6953, 137.2113),
        (["金沢", "石川"], "金沢", 36.5944, 136.6256),
        (["福井"], "福井", 36.0652, 136.2216),
        (["甲府", "山梨"], "甲府", 35.6642, 138.5684),
        (["長野", "松本"], "長野", 36.6513, 138.1810),
        (["岐阜"], "岐阜", 35.3912, 136.7223),
        (["静岡", "浜松"], "静岡", 34.9769, 138.3831),
        (["名古屋", "愛知", "豊田", "nagoya"], "名古屋", 35.1815, 136.9066),
        (["津", "三重", "四日市"], "津", 34.7303, 136.5086),
        (["大津", "滋賀"], "大津", 35.0045, 135.8686),
        (["京都", "kyoto"], "京都", 35.0116, 135.7681),
        (["大阪", "梅田", "難波", "堺", "osaka"], "大阪", 34.6937, 135.5023),
        (["神戸", "兵庫", "姫路", "kobe"], "神戸", 34.6901, 135.1955),
        (["奈良"], "奈良", 34.6851, 135.8048),
        (["和歌山"], "和歌山", 34.2260, 135.1675),
        (["鳥取"], "鳥取", 35.5036, 134.2383),
        (["松江", "島根"], "松江", 35.4723, 133.0505),
        (["岡山", "倉敷"], "岡山", 34.6618, 133.9344),
        (["広島", "福山", "hiroshima"], "広島", 34.3853, 132.4553),
        (["山口", "下関", "宇部"], "山口", 34.1861, 131.4705),
        (["徳島"], "徳島", 34.0658, 134.5593),
        (["高松", "香川"], "高松", 34.3401, 134.0434),
        (["松山", "愛媛"], "松山", 33.8416, 132.7657),
        (["高知"], "高知", 33.5597, 133.5311),
        (["福岡", "博多", "北九州", "fukuoka"], "福岡", 33.5902, 130.4017),
        (["佐賀"], "佐賀", 33.2494, 130.2988),
        (["長崎"], "長崎", 32.7503, 129.8777),
        (["熊本"], "熊本", 32.7898, 130.7417),
        (["大分"], "大分", 33.2382, 131.6126),
        (["宮崎"], "宮崎", 31.9111, 131.4239),
        (["鹿児島"], "鹿児島", 31.5966, 130.5571),
        (["那覇", "沖縄", "okinawa", "naha"], "那覇", 26.2124, 127.6809)
    ]

    static func fetchWeatherHitIfApplicable(for query: String) async -> WebSearchHit? {
        let lower = query.lowercased()
        guard weatherKeywords.contains(where: { lower.contains($0) }) else {
            return nil
        }

        let matched = japanCities.first { entry in
            entry.keywords.contains(where: { lower.contains($0) })
        }
        let cityName = matched?.name ?? "東京（地名未指定のため基準地点）"
        let lat = matched?.lat ?? 35.6762
        let lon = matched?.lon ?? 139.6503

        var components = URLComponents(string: "https://api.open-meteo.com/v1/forecast")
        components?.queryItems = [
            URLQueryItem(name: "latitude", value: String(format: "%.4f", lat)),
            URLQueryItem(name: "longitude", value: String(format: "%.4f", lon)),
            URLQueryItem(name: "current", value: "temperature_2m,weather_code"),
            URLQueryItem(name: "daily", value: "weather_code,temperature_2m_max,temperature_2m_min,precipitation_probability_max"),
            URLQueryItem(name: "timezone", value: "Asia/Tokyo"),
            URLQueryItem(name: "forecast_days", value: "2")
        ]
        guard let url = components?.url else { return nil }

        var request = URLRequest(url: url, timeoutInterval: 6)
        request.setValue("application/json", forHTTPHeaderField: "Accept")

        do {
            let (data, response) = try await URLSession.shared.data(for: request)
            guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode),
                  let json = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                return nil
            }

            var lines: [String] = []
            if let current = json["current"] as? [String: Any] {
                let temp = (current["temperature_2m"] as? NSNumber)?.doubleValue
                let code = (current["weather_code"] as? NSNumber)?.intValue ?? -1
                let time = (current["time"] as? String) ?? ""
                let tempText = temp.map { String(format: "%.1f℃", $0) } ?? "不明"
                lines.append("現在（\(time)）: \(describeWMO(code))、気温 \(tempText)")
            }
            if let daily = json["daily"] as? [String: Any],
               let dates = daily["time"] as? [String],
               let codes = daily["weather_code"] as? [NSNumber],
               let maxTemps = daily["temperature_2m_max"] as? [NSNumber],
               let minTemps = daily["temperature_2m_min"] as? [NSNumber],
               let precip = daily["precipitation_probability_max"] as? [NSNumber] {
                let labels = ["今日", "明日"]
                for i in 0..<min(2, dates.count, codes.count, maxTemps.count, minTemps.count, precip.count) {
                    let dayLabel = labels[i]
                    let desc = describeWMO(codes[i].intValue)
                    let line = String(
                        format: "%@（%@）: %@、最高 %.1f℃ / 最低 %.1f℃、最大降水確率 %d%%",
                        dayLabel, dates[i], desc,
                        maxTemps[i].doubleValue, minTemps[i].doubleValue, precip[i].intValue
                    )
                    lines.append(line)
                }
            }
            guard !lines.isEmpty else { return nil }
            let summary = lines.joined(separator: " / ")
            return WebSearchHit(
                title: "\(cityName)の最新天気予報（Open-Meteo）",
                url: "https://open-meteo.com/",
                snippet: summary,
                pageExcerpt: nil
            )
        } catch {
            return nil
        }
    }

    private static func describeWMO(_ code: Int) -> String {
        switch code {
        case 0: return "快晴"
        case 1: return "晴れ"
        case 2: return "一部曇り"
        case 3: return "曇り"
        case 45, 48: return "霧"
        case 51, 53, 55: return "霧雨"
        case 56, 57: return "着氷性の霧雨"
        case 61: return "小雨"
        case 63: return "雨"
        case 65: return "強い雨"
        case 66, 67: return "凍雨"
        case 71: return "小雪"
        case 73: return "雪"
        case 75: return "大雪"
        case 77: return "あられ"
        case 80, 81, 82: return "にわか雨"
        case 85, 86: return "にわか雪"
        case 95: return "雷雨"
        case 96, 99: return "ひょうを伴う雷雨"
        default: return "天候コード\(code)"
        }
    }
}

/// Zero-API-key, completely free purpose-built search sources (Google News RSS + Japanese Wikipedia)
/// that deliver structured, up-to-date facts without rate-limit API keys.
enum FreeHybridSearchHelper {
    private static let newsKeywords = [
        "ニュース", "速報", "最新", "話題", "時事", "発表", "発売", "事件", "事故",
        "選挙", "試合", "結果", "ランキング", "トレンド", "今日", "昨日", "今週", "news", "latest"
    ]

    private static let wikiKeywords = [
        "とは", "って何", "ってなに", "意味", "誰", "だれ", "人物", "歴史",
        "あらすじ", "由来", "特徴", "出身", "仕組み", "wiki"
    ]

    static func fetchGoogleNewsIfApplicable(for query: String, maxResults: Int) async -> [WebSearchHit]? {
        let lower = query.lowercased()
        guard newsKeywords.contains(where: { lower.contains($0) }) else { return nil }

        var components = URLComponents(string: "https://news.google.com/rss/search")
        components?.queryItems = [
            URLQueryItem(name: "q", value: query),
            URLQueryItem(name: "hl", value: "ja"),
            URLQueryItem(name: "gl", value: "JP"),
            URLQueryItem(name: "ceid", value: "JP:ja")
        ]
        guard let url = components?.url else { return nil }

        var req = URLRequest(url: url, timeoutInterval: 6)
        req.setValue("TalkWithAI/1.0", forHTTPHeaderField: "User-Agent")
        do {
            let (data, response) = try await URLSession.shared.data(for: req)
            guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else { return nil }
            let xml = String(decoding: data, as: UTF8.self)
            let items = parseRSSItems(xml: xml, maxResults: maxResults)
            return items.isEmpty ? nil : items
        } catch {
            return nil
        }
    }

    static func fetchWikipediaIfApplicable(for query: String, maxResults: Int) async -> [WebSearchHit]? {
        let lower = query.lowercased()
        guard wikiKeywords.contains(where: { lower.contains($0) }) else { return nil }

        // Strip trailing question words so Wikipedia search hits the exact article title.
        var cleanQuery = query
        for suffix in ["とは何ですか", "とはなんですか", "とは？", "とは?", "とは", "って何", "ってなに", "の意味", "について教えて", "教えて"] {
            cleanQuery = cleanQuery.replacingOccurrences(of: suffix, with: "")
        }
        cleanQuery = cleanQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanQuery.isEmpty else { return nil }

        var searchComp = URLComponents(string: "https://ja.wikipedia.org/w/api.php")
        searchComp?.queryItems = [
            URLQueryItem(name: "action", value: "query"),
            URLQueryItem(name: "generator", value: "search"),
            URLQueryItem(name: "gsrsearch", value: cleanQuery),
            URLQueryItem(name: "gsrlimit", value: String(max(1, min(3, maxResults)))),
            URLQueryItem(name: "prop", value: "extracts|info"),
            URLQueryItem(name: "exintro", value: "1"),
            URLQueryItem(name: "explaintext", value: "1"),
            URLQueryItem(name: "exchars", value: "360"),
            URLQueryItem(name: "inprop", value: "url"),
            URLQueryItem(name: "format", value: "json")
        ]
        guard let url = searchComp?.url else { return nil }

        var req = URLRequest(url: url, timeoutInterval: 6)
        req.setValue("TalkWithAI/1.0 (iOS on-device voice assistant)", forHTTPHeaderField: "User-Agent")
        do {
            let (data, response) = try await URLSession.shared.data(for: req)
            guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode),
                  let json = try JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let queryObj = json["query"] as? [String: Any],
                  let pages = queryObj["pages"] as? [String: [String: Any]] else {
                return nil
            }
            let sorted = pages.values.sorted {
                (($0["index"] as? Int) ?? 99) < (($1["index"] as? Int) ?? 99)
            }
            var hits: [WebSearchHit] = []
            for page in sorted.prefix(maxResults) {
                let title = (page["title"] as? String) ?? ""
                let extract = ((page["extract"] as? String) ?? "")
                    .replacingOccurrences(of: "\\s+", with: " ", options: .regularExpression)
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                let fullurl = (page["fullurl"] as? String) ?? "https://ja.wikipedia.org/"
                guard !title.isEmpty, !extract.isEmpty else { continue }
                hits.append(WebSearchHit(
                    title: "\(title)（Wikipedia）",
                    url: fullurl,
                    snippet: extract,
                    pageExcerpt: nil
                ))
            }
            return hits.isEmpty ? nil : hits
        } catch {
            return nil
        }
    }

    private static func parseRSSItems(xml: String, maxResults: Int) -> [WebSearchHit] {
        guard let itemRegex = try? NSRegularExpression(pattern: "<item>([\\s\\S]*?)</item>", options: []) else {
            return []
        }
        let nsXML = xml as NSString
        let matches = itemRegex.matches(in: xml, range: NSRange(location: 0, length: nsXML.length))
        var hits: [WebSearchHit] = []

        func extractTag(_ tag: String, from block: String) -> String {
            guard let regex = try? NSRegularExpression(pattern: "<\(tag)[^>]*>([\\s\\S]*?)</\(tag)>", options: []),
                  let m = regex.firstMatch(in: block, range: NSRange(location: 0, length: (block as NSString).length)),
                  let r = Range(m.range(at: 1), in: block) else {
                return ""
            }
            return String(block[r])
                .replacingOccurrences(of: "<![CDATA[", with: "")
                .replacingOccurrences(of: "]]>", with: "")
                .replacingOccurrences(of: "<[^>]+>", with: "", options: .regularExpression)
                .trimmingCharacters(in: .whitespacesAndNewlines)
        }

        for m in matches.prefix(maxResults) {
            guard let range = Range(m.range(at: 1), in: xml) else { continue }
            let block = String(xml[range])
            let title = extractTag("title", from: block)
            let link = extractTag("link", from: block)
            let pubDate = extractTag("pubDate", from: block)
            let source = extractTag("source", from: block)
            guard !title.isEmpty else { continue }
            let meta = [source, pubDate].filter { !$0.isEmpty }.joined(separator: " / ")
            hits.append(WebSearchHit(
                title: title,
                url: link.isEmpty ? "https://news.google.com/" : link,
                snippet: meta.isEmpty ? title : "\(title)（\(meta)）",
                pageExcerpt: nil
            ))
        }
        return hits
    }
}
