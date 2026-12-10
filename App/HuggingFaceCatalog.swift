import Foundation

enum HubSortOrder: String, CaseIterable, Identifiable, Sendable {
    case downloads
    case likes
    case trending
    case lastModified

    var id: String { rawValue }

    var label: String {
        switch self {
        case .downloads: return "ダウンロード順"
        case .likes: return "いいね順"
        case .trending: return "トレンド順"
        case .lastModified: return "更新日順"
        }
    }

    var apiValue: String {
        switch self {
        case .downloads: return "downloads"
        case .likes: return "likes"
        case .trending: return "trendingScore"
        case .lastModified: return "lastModified"
        }
    }
}

enum LLMTaskFilter: String, CaseIterable, Identifiable, Sendable {
    case all
    case textGeneration
    case multimodal

    var id: String { rawValue }

    var label: String {
        switch self {
        case .all: return "すべて"
        case .textGeneration: return "テキスト"
        case .multimodal: return "マルチモーダル"
        }
    }

    var pipelineTag: String? {
        switch self {
        case .all: return nil
        case .textGeneration: return "text-generation"
        case .multimodal: return "image-text-to-text"
        }
    }
}

enum LLMStyleFilter: String, CaseIterable, Identifiable, Sendable {
    case all
    case qat
    case uncensored
    case japanese

    var id: String { rawValue }

    var label: String {
        switch self {
        case .all: return "すべて"
        case .qat: return "QAT"
        case .uncensored: return "無検閲"
        case .japanese: return "日本語"
        }
    }

    var searchKeyword: String? {
        switch self {
        case .all: return nil
        case .qat: return "qat"
        case .uncensored: return "abliterated"
        case .japanese: return nil
        }
    }

    var filterTag: String? {
        switch self {
        case .japanese: return "ja"
        default: return nil
        }
    }
}

enum LLMParameterFilter: String, CaseIterable, Identifiable, Sendable {
    case all
    case upTo1B
    case from1To2B
    case from2To4B
    case from4To8B
    case over8B

    var id: String { rawValue }

    var label: String {
        switch self {
        case .all: return "すべて"
        case .upTo1B: return "〜1B"
        case .from1To2B: return "1B〜2B"
        case .from2To4B: return "2B〜4B"
        case .from4To8B: return "4B〜8B"
        case .over8B: return "8B+"
        }
    }

    var searchKeywords: [String] {
        switch self {
        case .all: return []
        case .upTo1B: return ["0.5B", "0.6B", "1B", "500M"]
        case .from1To2B: return ["1.5B", "1.7B", "2B", "1.2B"]
        case .from2To4B: return ["3B", "4B", "E2B", "3.8B"]
        case .from4To8B: return ["7B", "8B", "E4B", "6B"]
        case .over8B: return ["12B", "14B", "24B", "32B"]
        }
    }

    func matches(_ repository: HubRepository) -> Bool {
        guard self != .all else { return true }
        guard let params = repository.estimatedParameterBillions else { return false }
        return matches(billions: params)
    }

    func matches(billions params: Double) -> Bool {
        switch self {
        case .all: return true
        case .upTo1B: return params <= 1.05
        case .from1To2B: return params > 1.0 && params <= 2.2
        case .from2To4B: return params > 2.0 && params <= 4.5
        case .from4To8B: return params > 4.0 && params <= 8.5
        case .over8B: return params > 8.5
        }
    }
}

enum GGUFQuantFilter: String, CaseIterable, Identifiable, Sendable {
    case all
    case q4
    case q5q6
    case q8
    case iq
    case qat

    var id: String { rawValue }

    var label: String {
        switch self {
        case .all: return "すべて"
        case .q4: return "Q4（おすすめ）"
        case .q5q6: return "Q5/Q6（高品質）"
        case .q8: return "Q8（高精細）"
        case .iq: return "IQ（4GB端末向け）"
        case .qat: return "QAT（劣化抑制）"
        }
    }

    var shortLabel: String {
        switch self {
        case .all: return "すべて"
        case .q4: return "Q4"
        case .q5q6: return "Q5/Q6"
        case .q8: return "Q8"
        case .iq: return "IQ"
        case .qat: return "QAT"
        }
    }

    var repositorySearchKeyword: String? {
        switch self {
        case .qat: return "qat"
        case .iq: return "imatrix"
        default: return nil
        }
    }

    func matches(filename: String, isQAT: Bool = false) -> Bool {
        let lower = filename.lowercased()
        switch self {
        case .all: return true
        case .q4: return lower.contains("q4_") || lower.contains("q4-") || lower.contains("q4.")
        case .q5q6: return lower.contains("q5_") || lower.contains("q6_") || lower.contains("q5-") || lower.contains("q6-")
        case .q8: return lower.contains("q8_") || lower.contains("q8-")
        case .iq: return lower.contains("iq")
        case .qat: return isQAT || lower.contains("qat")
        }
    }

    func matches(_ file: HubModelFile) -> Bool {
        matches(filename: file.name, isQAT: file.isQAT)
    }

    /// Repository-level filter used on the search list.
    /// Multi-quant GGUF repositories (without a specific quant tag in the repo name) are kept
    /// except for QAT, while single-quant repos that explicitly contradict the selected filter are excluded.
    func matchesRepository(_ repository: HubRepository) -> Bool {
        guard self != .all else { return true }
        let lower = repository.id.lowercased()
        if self == .qat {
            return lower.contains("qat")
        }
        if let repoQuant = HubModelFile.extractQuantTag(from: repository.id) {
            return matches(filename: repoQuant, isQAT: lower.contains("qat"))
        }
        return true
    }
}

enum GGUFFileSort: String, CaseIterable, Identifiable, Sendable {
    case sizeAsc
    case sizeDesc
    case nameAsc

    var id: String { rawValue }

    var label: String {
        switch self {
        case .sizeAsc: return "容量が小さい順"
        case .sizeDesc: return "容量が大きい順"
        case .nameAsc: return "ファイル名順"
        }
    }
}

enum ASRLanguageFilter: String, CaseIterable, Identifiable, Sendable {
    case all
    case japanese
    case english

    var id: String { rawValue }

    var label: String {
        switch self {
        case .all: return "すべて"
        case .japanese: return "日本語対応"
        case .english: return "英語"
        }
    }

    var filterTag: String? {
        switch self {
        case .all: return nil
        case .japanese: return "ja"
        case .english: return "en"
        }
    }
}

struct HubRepository: Decodable, Identifiable, Sendable, Equatable {
    let id: String
    let downloads: Int
    let likes: Int
    let lastModified: String?
    let pipelineTag: String?
    let gated: Gate?

    enum Gate: Decodable, Equatable, Sendable {
        case open, restricted

        init(from decoder: Decoder) throws {
            let value = try decoder.singleValueContainer()
            self = (try? value.decode(Bool.self)) == false ? .open : .restricted
        }
    }

    private enum CodingKeys: String, CodingKey {
        case id, downloads, likes, lastModified, gated
        case pipelineTag = "pipeline_tag"
    }

    init(
        id: String,
        downloads: Int = 0,
        likes: Int = 0,
        lastModified: String? = nil,
        pipelineTag: String? = nil,
        gated: Gate? = .open
    ) {
        self.id = id
        self.downloads = downloads
        self.likes = likes
        self.lastModified = lastModified
        self.pipelineTag = pipelineTag
        self.gated = gated
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(String.self, forKey: .id)
        downloads = (try? container.decode(Int.self, forKey: .downloads)) ?? 0
        likes = (try? container.decode(Int.self, forKey: .likes)) ?? 0
        lastModified = try? container.decode(String.self, forKey: .lastModified)
        pipelineTag = try? container.decode(String.self, forKey: .pipelineTag)
        gated = try? container.decode(Gate.self, forKey: .gated)
    }

    var shortModifiedDate: String? {
        guard let lastModified, lastModified.count >= 10 else { return nil }
        return String(lastModified.prefix(10))
    }

    /// Extracts an approximate parameter count in billions from a repository or filename (e.g. `1.7B`, `E2B`, `500M`).
    static func extractParameterBillions(from text: String) -> Double? {
        let modelName = text.split(separator: "/").last.map(String.init) ?? text
        let upper = modelName.uppercased()

        // Match patterns like "1.7B", "4B", "E2B", "E4B", "0.6B" delimited by non-alphanumeric boundaries.
        let billionPattern = "(?:^|[^A-Z0-9])E?([0-9]+(?:\\.[0-9]+)?)B(?:[^A-Z0-9]|$)"
        if let regex = try? NSRegularExpression(pattern: billionPattern),
           let match = regex.firstMatch(in: upper, range: NSRange(upper.startIndex..., in: upper)),
           let range = Range(match.range(at: 1), in: upper),
           let value = Double(upper[range]),
           value > 0, value <= 1000 {
            return value
        }

        // Match million-scale models like "500M", "360M", "270M".
        let millionPattern = "(?:^|[^A-Z0-9])([0-9]{2,4})M(?:[^A-Z0-9]|$)"
        if let regex = try? NSRegularExpression(pattern: millionPattern),
           let match = regex.firstMatch(in: upper, range: NSRange(upper.startIndex..., in: upper)),
           let range = Range(match.range(at: 1), in: upper),
           let value = Double(upper[range]),
           value >= 50, value < 1000 {
            return value / 1000.0
        }

        return nil
    }

    static func formatParameterBadge(_ value: Double) -> String {
        if value < 1.0 {
            return String(format: "%.1fB", value)
        }
        if abs(value.rounded() - value) < 0.05 {
            return "\(Int(value.rounded()))B"
        }
        return String(format: "%.1fB", value)
    }

    var estimatedParameterBillions: Double? {
        Self.extractParameterBillions(from: id)
    }

    var parameterBadge: String? {
        estimatedParameterBillions.map(Self.formatParameterBadge)
    }
}

struct HubModelFile: Identifiable, Sendable, Equatable {
    let repository: String
    let revision: String
    let path: String
    let size: Int64

    var id: String { "\(repository)@\(revision):\(path)" }
    var name: String { (path as NSString).lastPathComponent }
    var fit: ModelMemoryFit { ModelMemoryFit.estimate(sizeBytes: size) }

    var isQAT: Bool {
        name.lowercased().contains("qat") || repository.lowercased().contains("qat")
    }

    var isProjector: Bool {
        name.lowercased().contains("mmproj")
    }

    static func extractQuantTag(from text: String) -> String? {
        let upper = text.uppercased()
        let pattern = "(IQ[1-4]_[A-Z0-9_]+|Q[2-8]_[A-Z0-9_]+|BF16|F16|F32)"
        if let range = upper.range(of: pattern, options: .regularExpression) {
            return String(upper[range])
        }
        return nil
    }

    var quantTag: String? {
        Self.extractQuantTag(from: name)
    }

    /// Plain-Japanese guidance for users unfamiliar with quantization jargon (IQ2, Q4_K_M, F16, BF16, etc.).
    var friendlyQuantSummary: (badge: String, description: String, isRecommended: Bool) {
        let upper = name.uppercased()
        if isProjector {
            if upper.contains("F32") {
                return ("高精度・大容量（非推奨）", "32bit版。容量が2倍になる割に音質差は少ないため、通常は F16 か BF16 を選んでください。", false)
            }
            if upper.contains("BF16") || upper.contains("F16") {
                return ("★ プロジェクタ標準（おすすめ）", "音声・画像入力用の標準精度です。迷ったらこれを選んでください。", true)
            }
            if upper.contains("Q8") {
                return ("★ 省メモリ・おすすめ", "プロジェクタを8bit圧縮した版。精度をほぼ保ちつつメモリを節約できます。", true)
            }
            return ("軽量プロジェクタ", "プロジェクタ自体を圧縮した軽量版です。空きメモリが少ない端末向けです。", false)
        }

        let qatNote = isQAT ? "（QAT: 圧縮劣化を抑えた学習済み版）" : ""
        if upper.contains("Q4_K_M") {
            return ("★ 一番おすすめ（8GB端末標準）", "軽さと賢さのバランスが最も良い定番の4bit版。迷ったらこれを選んでください。\(qatNote)", true)
        }
        if upper.contains("Q4_K_S") || upper.contains("Q4_0") || upper.contains("Q4_1") {
            return ("★ おすすめ・軽め4bit", "定番の4bit軽量版。メモリを抑えつつ実用的な日本語品質を保ちます。\(qatNote)", true)
        }
        if upper.contains("IQ4") {
            return ("★ おすすめ（省メモリ4bit）", "特殊な4bit圧縮で容量をさらに抑えた高効率版。4GB/8GB端末どちらにも優秀です。\(qatNote)", true)
        }
        if upper.contains("IQ3_M") || upper.contains("IQ3_S") || upper.contains("IQ3_XS") {
            return ("★ 4GB端末おすすめ（高効率3bit）", "3B〜4Bクラスを4GB端末（iPhone 11等）へ載せたいときの有力候補です。\(qatNote)", true)
        }
        if upper.contains("Q5_") || upper.contains("Q6_") {
            return ("高品質・やや重め（5〜6bit）", "4bitより自然で正確な応答になりやすいですが、メモリと容量を少し多く使います。\(qatNote)", false)
        }
        if upper.contains("Q8_0") {
            return ("ほぼ無劣化・大容量（8bit）", "元のモデルに近い最高品質ですが、メモリ消費が大きいため高性能端末向けです。\(qatNote)", false)
        }
        if upper.contains("Q3_") || upper.contains("IQ3") {
            return ("超軽量・精度やや低下（3bit）", "かなり軽くなりますが、複雑な質問や日本語の自然さが少し落ちる場合があります。\(qatNote)", false)
        }
        if upper.contains("IQ1") || upper.contains("IQ2") || upper.contains("Q2_") {
            return ("極小・精度低下注意（1〜2bit）", "最小容量ですが、日本語が崩れたり同じ言葉を繰り返しやすくなります。\(qatNote)", false)
        }
        if upper.contains("BF16") || upper.contains("F16") || upper.contains("F32") {
            return ("未圧縮・iPhone非推奨", "PCや研究向けの巨大な未圧縮版です。iPhoneではメモリ不足になりやすいため Q4 版をおすすめします。", false)
        }
        return ("GGUFモデル", "標準のGGUFファイルです。\(qatNote)", false)
    }

    var url: URL? {
        var components = URLComponents(string: "https://huggingface.co")
        components?.path = "/\(repository)/resolve/\(revision)/\(path)"
        return components?.url
    }

    static let starter = HubModelFile(
        repository: "Qwen/Qwen2.5-0.5B-Instruct-GGUF",
        revision: "9217f5db79a29953eb74d5343926648285ec7e67",
        path: "qwen2.5-0.5b-instruct-q4_k_m.gguf",
        size: 491_400_032
    )
}

enum HuggingFaceCatalog {
    static func search(
        _ query: String,
        sort: HubSortOrder = .downloads,
        taskFilter: LLMTaskFilter = .all,
        styleFilter: LLMStyleFilter = .all,
        parameterFilter: LLMParameterFilter = .all,
        quantFilter: GGUFQuantFilter = .all
    ) async throws -> [HubRepository] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        var baseQuery = trimmed
        if let keyword = styleFilter.searchKeyword, !baseQuery.localizedCaseInsensitiveContains(keyword) {
            baseQuery = baseQuery.isEmpty ? keyword : "\(baseQuery) \(keyword)"
        }
        if let quantKeyword = quantFilter.repositorySearchKeyword, !baseQuery.localizedCaseInsensitiveContains(quantKeyword) {
            baseQuery = baseQuery.isEmpty ? quantKeyword : "\(baseQuery) \(quantKeyword)"
        }

        // When filtering by a parameter size band, a single top-N download query is dominated by 7B/8B/70B repos.
        // Run parallel targeted queries with representative size tokens (e.g. 1.5B, 1.7B, 2B) and merge/deduplicate.
        if parameterFilter != .all {
            let keywords = parameterFilter.searchKeywords
            let subQueries = [baseQuery] + keywords.map { kw in
                baseQuery.isEmpty ? kw : "\(baseQuery) \(kw)"
            }
            var seen: [String: HubRepository] = [:]
            var firstError: Error?
            await withTaskGroup(of: Result<[HubRepository], Error>.self) { group in
                for q in subQueries {
                    group.addTask {
                        do {
                            let batch = try await fetchGGUFPage(
                                query: q,
                                sort: sort,
                                taskFilter: taskFilter,
                                styleFilter: styleFilter,
                                limit: 100
                            )
                            return .success(batch)
                        } catch {
                            return .failure(error)
                        }
                    }
                }
                for await result in group {
                    switch result {
                    case .success(let batch):
                        for repo in batch where seen[repo.id] == nil {
                            seen[repo.id] = repo
                        }
                    case .failure(let error):
                        if firstError == nil { firstError = error }
                    }
                }
            }
            if seen.isEmpty, let firstError {
                throw firstError
            }
            let merged = Array(seen.values)
                .filter { parameterFilter.matches($0) && quantFilter.matchesRepository($0) }
            return sortRepositories(merged, by: sort)
        }

        let results = try await fetchGGUFPage(
            query: baseQuery,
            sort: sort,
            taskFilter: taskFilter,
            styleFilter: styleFilter,
            limit: 250
        )
        return results.filter { quantFilter.matchesRepository($0) }
    }

    private static func fetchGGUFPage(
        query: String,
        sort: HubSortOrder,
        taskFilter: LLMTaskFilter,
        styleFilter: LLMStyleFilter,
        limit: Int
    ) async throws -> [HubRepository] {
        var items = [
            URLQueryItem(name: "filter", value: "gguf"),
            URLQueryItem(name: "sort", value: sort.apiValue),
            URLQueryItem(name: "direction", value: "-1"),
            URLQueryItem(name: "limit", value: String(limit))
        ]
        if let tag = styleFilter.filterTag {
            items.append(URLQueryItem(name: "filter", value: tag))
        }
        if let pipelineTag = taskFilter.pipelineTag {
            items.append(URLQueryItem(name: "pipeline_tag", value: pipelineTag))
        }
        if !query.isEmpty {
            items.append(URLQueryItem(name: "search", value: query))
        }
        let models: [HubRepository] = try await read("/api/models", items: items)
        return models.filter { $0.gated != .restricted && validRepository($0.id) }
    }

    private static func sortRepositories(_ repos: [HubRepository], by sort: HubSortOrder) -> [HubRepository] {
        switch sort {
        case .downloads:
            return repos.sorted { $0.downloads > $1.downloads }
        case .likes:
            return repos.sorted { $0.likes > $1.likes }
        case .trending:
            return repos.sorted { ($0.likes, $0.downloads) > ($1.likes, $1.downloads) }
        case .lastModified:
            return repos.sorted { ($0.lastModified ?? "") > ($1.lastModified ?? "") }
        }
    }

    static func files(in repository: String) async throws -> [HubModelFile] {
        struct Revision: Decodable { let sha: String }
        struct Entry: Decodable {
            struct LFS: Decodable { let size: Int64 }
            let type: String
            let path: String
            let size: Int64
            let lfs: LFS?
        }

        guard validRepository(repository) else { throw URLError(.badURL) }
        let revision: Revision = try await read("/api/models/\(repository)", items: [.init(name: "expand", value: "sha")])
        guard revision.sha.range(of: "^[0-9a-f]{40}$", options: .regularExpression) != nil else {
            throw URLError(.cannotParseResponse)
        }
        let entries: [Entry] = try await read("/api/models/\(repository)/tree/\(revision.sha)",
                                             items: [.init(name: "recursive", value: "true")])
        return entries.compactMap { entry in
            let filename = (entry.path as NSString).lastPathComponent.lowercased()
            let size = entry.lfs?.size ?? entry.size
            let components = entry.path.split(separator: "/", omittingEmptySubsequences: false)
            guard entry.type == "file", filename.hasSuffix(".gguf"), size > 0,
                  !filename.hasPrefix("mtp-"),
                  filename.range(of: "-[0-9]{5}-of-[0-9]{5}\\.gguf$", options: .regularExpression) == nil,
                  !components.contains(where: { $0.isEmpty || $0 == "." || $0 == ".." }) else { return nil }
            return HubModelFile(repository: repository, revision: revision.sha, path: entry.path, size: size)
        }
        .sorted { $0.size < $1.size }
    }

    static func whisperRepositories(
        _ query: String,
        sort: HubSortOrder = .downloads,
        languageFilter: ASRLanguageFilter = .all
    ) async throws -> [HubRepository] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        var items: [URLQueryItem] = [
            .init(name: "search", value: trimmed.isEmpty ? "whisperkit" : trimmed),
            .init(name: "pipeline_tag", value: "automatic-speech-recognition"),
            .init(name: "sort", value: sort.apiValue),
            .init(name: "direction", value: "-1"),
            .init(name: "limit", value: "80")
        ]
        if let tag = languageFilter.filterTag {
            items.append(.init(name: "filter", value: tag))
        }
        let models: [HubRepository] = try await read("/api/models", items: items)
        return models.filter { $0.gated != .restricted && validRepository($0.id) }
    }

    static func irodoriRepositories(
        _ query: String,
        sort: HubSortOrder = .downloads
    ) async throws -> [HubRepository] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let searchTerm = trimmed.isEmpty ? "Irodori-TTS" : trimmed
        let items: [URLQueryItem] = [
            .init(name: "search", value: searchTerm),
            .init(name: "filter", value: "gguf"),
            .init(name: "sort", value: sort.apiValue),
            .init(name: "direction", value: "-1"),
            .init(name: "limit", value: "50")
        ]
        let models: [HubRepository] = try await read("/api/models", items: items)
        return models.filter { $0.gated != .restricted && validRepository($0.id) }
    }

    static func whisperVariants(in repository: String) async throws -> [WhisperVariant] {
        struct Directory: Decodable { let type: String; let path: String }
        guard validRepository(repository) else { throw URLError(.badURL) }
        let entries: [Directory] = try await read("/api/models/\(repository)/tree/main", items: [])
        return entries.compactMap { entry in
            guard entry.type == "directory",
                  entry.path.range(of: "^[A-Za-z0-9._-]*whisper[-A-Za-z0-9._]*$", options: .regularExpression) != nil else {
                return nil
            }
            return WhisperVariant(repository: repository, folder: entry.path)
        }
        .sorted { $0.folder.localizedStandardCompare($1.folder) == .orderedAscending }
    }

    static func whisperVariantSize(in repository: String, folder: String) async -> Int64? {
        struct Entry: Decodable {
            struct LFS: Decodable { let size: Int64 }
            let type: String
            let size: Int64?
            let lfs: LFS?
        }
        guard validRepository(repository) else { return nil }
        do {
            let entries: [Entry] = try await read(
                "/api/models/\(repository)/tree/main/\(folder)",
                items: [.init(name: "recursive", value: "true")]
            )
            let total = entries.reduce(Int64(0)) { sum, entry in
                guard entry.type == "file" else { return sum }
                return sum + (entry.lfs?.size ?? entry.size ?? 0)
            }
            return total > 0 ? total : nil
        } catch {
            return nil
        }
    }

    static func readme(for repository: String, revision: String = "main") async throws -> String {
        guard validRepository(repository) else { throw URLError(.badURL) }
        var components = URLComponents(string: "https://huggingface.co")
        components?.path = "/\(repository)/raw/\(revision)/README.md"
        guard let url = components?.url else { throw URLError(.badURL) }
        let (data, response) = try await URLSession.shared.data(from: url)
        guard let status = (response as? HTTPURLResponse)?.statusCode else {
            throw ConversationError.message("モデル説明を取得できませんでした")
        }
        if status == 404 {
            throw ConversationError.message("このリポジトリには README.md がありません")
        }
        guard status == 200 else {
            throw ConversationError.message("モデル説明を取得できませんでした (HTTP \(status))")
        }
        let raw = String(decoding: data, as: UTF8.self)
        return stripFrontmatter(raw)
    }

    static func webURL(for repository: String) -> URL? {
        guard validRepository(repository) else { return nil }
        var components = URLComponents(string: "https://huggingface.co")
        components?.path = "/\(repository)"
        return components?.url
    }

    static func compactCount(_ value: Int) -> String {
        if value >= 1_000_000 {
            return String(format: "%.1fM", Double(value) / 1_000_000)
        }
        if value >= 1_000 {
            return String(format: "%.1fK", Double(value) / 1_000)
        }
        return String(value)
    }

    private static func stripFrontmatter(_ markdown: String) -> String {
        let normalized = markdown.replacingOccurrences(of: "\r\n", with: "\n")
        guard normalized.hasPrefix("---\n") else { return normalized.trimmingCharacters(in: .whitespacesAndNewlines) }
        let searchStart = normalized.index(normalized.startIndex, offsetBy: 4)
        if let endRange = normalized.range(of: "\n---\n", range: searchStart..<normalized.endIndex) {
            return String(normalized[endRange.upperBound...]).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return normalized.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func validRepository(_ name: String) -> Bool {
        name.range(of: "^[A-Za-z0-9][A-Za-z0-9._-]*/[A-Za-z0-9][A-Za-z0-9._-]*$",
                   options: .regularExpression) != nil
    }

    private static func read<T: Decodable>(_ path: String, items: [URLQueryItem]) async throws -> T {
        var components = URLComponents(string: "https://huggingface.co")
        components?.path = path
        components?.queryItems = items.isEmpty ? nil : items
        guard let url = components?.url else { throw URLError(.badURL) }
        let (data, response) = try await URLSession.shared.data(from: url)
        guard (response as? HTTPURLResponse)?.statusCode == 200 else {
            throw ConversationError.message("Hugging Faceのモデル情報を取得できません")
        }
        return try JSONDecoder().decode(T.self, from: data)
    }
}
