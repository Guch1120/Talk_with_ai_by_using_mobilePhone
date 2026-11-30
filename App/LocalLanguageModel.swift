import Foundation
import llama

struct InstalledLLM: Identifiable, Sendable {
    let url: URL
    let size: Int64
    var id: String { url.lastPathComponent }
    var name: String { url.deletingPathExtension().lastPathComponent }
}

struct ConversationTurn: Sendable {
    let user: String
    let assistant: String
}

actor LocalLanguageModel {
    private var session: GGUFSession?

    static let directory = URL.applicationSupportDirectory.appending(path: "Models")
    private static let selectionKey = "models.activeGGUF"

    static var modelURL: URL {
        let selection = UserDefaults.standard.string(forKey: selectionKey) ?? "conversation.gguf"
        return directory.appending(path: (selection as NSString).lastPathComponent)
    }

    static func registeredModels() -> [InstalledLLM] {
        let files = (try? FileManager.default.contentsOfDirectory(
            at: directory, includingPropertiesForKeys: [.fileSizeKey, .isRegularFileKey],
            options: [.skipsHiddenFiles]
        )) ?? []
        return files.compactMap { url -> InstalledLLM? in
            guard url.pathExtension.lowercased() == "gguf",
                  let values = try? url.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey]),
                  values.isRegularFile == true, let size = values.fileSize else { return nil }
            return InstalledLLM(url: url, size: Int64(size))
        }.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    func install(_ source: URL, name: String? = nil, move: Bool = false) throws {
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
    }

    func select(_ model: InstalledLLM) throws {
        if Self.modelURL == model.url, session != nil { return }
        session = nil
        let loaded = try GGUFSession(url: model.url)
        UserDefaults.standard.set(model.id, forKey: Self.selectionKey)
        session = loaded
    }

    func reply(to text: String, system: String, history: [ConversationTurn],
               onPhrase: (@Sendable (String) -> Void)? = nil) throws -> String {
        let runtime: GGUFSession
        if let session {
            runtime = session
        } else {
            guard FileManager.default.fileExists(atPath: Self.modelURL.path) else {
                throw ConversationError.message("iPhoneの設定からGGUFモデルを読み込んでください")
            }
            runtime = try GGUFSession(url: Self.modelURL)
            session = runtime
        }
        return try runtime.generate(system: system, user: text, history: history, onPhrase: onPhrase)
    }
}

private final class GGUFSession {
    private static let backend: Void = llama_backend_init()

    private let model: OpaquePointer
    private let context: OpaquePointer
    private let vocabulary: OpaquePointer
    private let contextSize = 1024
    private let replyLimit = 128

    init(url: URL) throws {
        _ = Self.backend
        var parameters = llama_model_default_params()
        #if targetEnvironment(simulator)
        parameters.n_gpu_layers = 0
        #else
        parameters.n_gpu_layers = 999
        #endif
        guard let model = llama_model_load_from_file(url.path, parameters) else {
            throw ConversationError.message("GGUFモデルをロードできません")
        }
        var options = llama_context_default_params()
        options.n_ctx = UInt32(contextSize)
        options.n_batch = UInt32(contextSize)
        options.n_ubatch = 256
        guard let context = llama_init_from_model(model, options) else {
            llama_model_free(model)
            throw ConversationError.message("LLMのコンテキストを初期化できません")
        }
        self.model = model
        self.context = context
        vocabulary = llama_model_get_vocab(model)
    }

    deinit {
        llama_free(context)
        llama_model_free(model)
    }

    private func prompt(system: String, user: String, history: ArraySlice<ConversationTurn>) throws -> String? {
        guard let template = llama_model_chat_template(model, nil) else {
            throw ConversationError.message("対応するチャットテンプレートがありません")
        }
        let rows = [("system", system)]
            + history.flatMap { [("user", $0.user), ("assistant", $0.assistant)] }
            + [("user", user)]
        var pointers: [UnsafeMutablePointer<CChar>] = []
        defer { pointers.forEach { free($0) } }
        var messages: [llama_chat_message] = []
        for (role, content) in rows {
            guard let rolePointer = strdup(role) else { throw POSIXError(.ENOMEM) }
            pointers.append(rolePointer)
            guard let contentPointer = strdup(content) else { throw POSIXError(.ENOMEM) }
            pointers.append(contentPointer)
            messages.append(llama_chat_message(role: rolePointer, content: contentPointer))
        }
        var buffer = [CChar](repeating: 0, count: 32_768)
        let length = llama_chat_apply_template(template, messages, messages.count, true, &buffer, 32_768)
        guard length > 0 else {
            throw ConversationError.message("チャットテンプレートを適用できません")
        }
        return Int(length) < buffer.count ? String(cString: buffer) : nil
    }

    func generate(system: String, user: String, history: [ConversationTurn],
                  onPhrase: (@Sendable (String) -> Void)?) throws -> String {
        let budget = contextSize - replyLimit
        var tokens = [llama_token](repeating: 0, count: budget)
        var promptCount: Int32 = 0
        for dropped in 0...history.count {
            guard let prompt = try prompt(system: system, user: user, history: history.dropFirst(dropped)) else { continue }
            promptCount = llama_tokenize(vocabulary, prompt, Int32(prompt.utf8.count), &tokens, Int32(budget), true, true)
            if promptCount > 0 { break }
        }
        guard promptCount > 0 else {
            throw ConversationError.message("入力が長すぎます。システムプロンプトやメモリを短くしてください")
        }
        llama_memory_clear(llama_get_memory(context), true)
        try tokens.withUnsafeMutableBufferPointer { buffer in
            try decode(buffer.baseAddress!, count: promptCount)
        }

        guard let sampler = llama_sampler_init_greedy() else {
            throw ConversationError.message("LLMのサンプラーを初期化できません")
        }
        defer { llama_sampler_free(sampler) }

        var bytes = [UInt8]()
        var phraseStart = 0
        for _ in 0..<replyLimit {
            try Task.checkCancellation()
            var token = llama_sampler_sample(sampler, context, -1)
            if llama_vocab_is_eog(vocabulary, token) { break }
            var piece = [CChar](repeating: 0, count: 256)
            let count = llama_token_to_piece(vocabulary, token, &piece, 256, 0, false)
            guard count >= 0 else {
                throw ConversationError.message("LLMの出力を変換できません")
            }
            bytes.append(contentsOf: piece.prefix(Int(count)).map { UInt8(bitPattern: $0) })
            if let onPhrase, let phrase = String(bytes: bytes[phraseStart...], encoding: .utf8),
               phrase.count >= 36 || (phrase.count >= 6 && phrase.last.map({ "。！？.!?\n".contains($0) }) == true) {
                onPhrase(phrase)
                phraseStart = bytes.count
            }
            try decode(&token, count: 1)
        }

        if let onPhrase, phraseStart < bytes.count {
            onPhrase(String(decoding: bytes[phraseStart...], as: UTF8.self))
        }
        let response = String(decoding: bytes, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !response.isEmpty else { throw ConversationError.message("LLMの応答が空です") }
        return response
    }

    private func decode(_ tokens: UnsafeMutablePointer<llama_token>, count: Int32) throws {
        guard llama_decode(context, llama_batch_get_one(tokens, count)) == 0 else {
            throw ConversationError.message("LLMのトークン処理に失敗しました")
        }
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
