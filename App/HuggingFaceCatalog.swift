import Foundation

struct HubRepository: Decodable, Identifiable, Sendable {
    let id: String
    let gated: Gate?

    enum Gate: Decodable, Equatable, Sendable {
        case open, restricted

        init(from decoder: Decoder) throws {
            let value = try decoder.singleValueContainer()
            self = (try? value.decode(Bool.self)) == false ? .open : .restricted
        }
    }
}

struct HubModelFile: Identifiable, Sendable {
    let repository: String
    let revision: String
    let path: String
    let size: Int64

    var id: String { "\(repository)@\(revision):\(path)" }
    var name: String { (path as NSString).lastPathComponent }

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
    static func search(_ query: String) async throws -> [HubRepository] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        var items = [
            URLQueryItem(name: "filter", value: "gguf"),
            URLQueryItem(name: "pipeline_tag", value: "text-generation"),
            URLQueryItem(name: "sort", value: "downloads"),
            URLQueryItem(name: "direction", value: "-1"),
            URLQueryItem(name: "limit", value: "40")
        ]
        if !trimmed.isEmpty { items.append(URLQueryItem(name: "search", value: trimmed)) }
        let models: [HubRepository] = try await read("/api/models", items: items)
        return models.filter { $0.gated != .restricted && validRepository($0.id) }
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
                  !filename.contains("mmproj"),
                  filename.range(of: "-[0-9]{5}-of-[0-9]{5}\\.gguf$", options: .regularExpression) == nil,
                  !components.contains(where: { $0.isEmpty || $0 == "." || $0 == ".." }) else { return nil }
            return HubModelFile(repository: repository, revision: revision.sha, path: entry.path, size: size)
        }
        .sorted { $0.size < $1.size }
    }

    static func whisperRepositories(_ query: String) async throws -> [HubRepository] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let models: [HubRepository] = try await read("/api/models", items: [
            .init(name: "search", value: trimmed.isEmpty ? "whisperkit" : trimmed),
            .init(name: "pipeline_tag", value: "automatic-speech-recognition"),
            .init(name: "limit", value: "30")
        ])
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
    }

    private static func validRepository(_ name: String) -> Bool {
        name.range(of: "^[A-Za-z0-9][A-Za-z0-9._-]*/[A-Za-z0-9][A-Za-z0-9._-]*$",
                   options: .regularExpression) != nil
    }

    private static func read<T: Decodable>(_ path: String, items: [URLQueryItem]) async throws -> T {
        var components = URLComponents(string: "https://huggingface.co")
        components?.path = path
        components?.queryItems = items
        guard let url = components?.url else { throw URLError(.badURL) }
        let (data, response) = try await URLSession.shared.data(from: url)
        guard (response as? HTTPURLResponse)?.statusCode == 200 else {
            throw ConversationError.message("Hugging Faceのモデル情報を取得できません")
        }
        return try JSONDecoder().decode(T.self, from: data)
    }
}
