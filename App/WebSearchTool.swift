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
            if let first = hits.first, let pageURL = first.resolvedURL {
                if let excerpt = await Self.fetchPageExcerpt(from: pageURL) {
                    hits[0].pageExcerpt = excerpt
                }
            }
            return .success(hits)
        } catch {
            return .failed("インターネット検索に接続できませんでした: \(error.localizedDescription)")
        }
    }

    private static func fetchPageExcerpt(from url: URL) async -> String? {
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
            let text = cleanHTML(cleaned)
            guard text.count >= 20 else { return nil }
            return String(text.prefix(450))
        } catch {
            return nil
        }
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
