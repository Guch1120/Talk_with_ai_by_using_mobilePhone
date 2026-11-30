import Foundation
import llama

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
    var id: String { url.lastPathComponent }
    var name: String { url.deletingPathExtension().lastPathComponent }
    var isProjector: Bool { id.lowercased().contains("mmproj") }
    var fit: ModelMemoryFit { ModelMemoryFit.estimate(sizeBytes: size) }
}

struct ConversationTurn: Identifiable, Sendable, Equatable {
    let id = UUID()
    let user: String
    let assistant: String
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
    private var session: GGUFSession?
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
        allGGUFFiles().filter { !$0.isProjector }
    }

    static func registeredProjectors() -> [InstalledLLM] {
        allGGUFFiles().filter { $0.isProjector }
    }

    private static func allGGUFFiles() -> [InstalledLLM] {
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

    func loadedState() -> (modelID: String?, architecture: String?, supportsAudio: Bool) {
        (loadedID, session?.architecture, session?.supportsAudio ?? false)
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
        return InstalledLLM(url: destination, size: size)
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

    func select(_ model: InstalledLLM) async throws -> (architecture: String?, supportsAudio: Bool) {
        let targetURL = model.url
        let projURL = Self.projectorURL
        if loadedID == model.id, let session, session.projectorPath == projURL?.path {
            UserDefaults.standard.set(model.id, forKey: Self.selectionKey)
            return (session.architecture, session.supportsAudio)
        }
        session = nil
        loadedID = nil
        let loaded = try await Task.detached(priority: .userInitiated) {
            try GGUFSession(url: targetURL, projectorURL: projURL)
        }.value
        UserDefaults.standard.set(model.id, forKey: Self.selectionKey)
        session = loaded
        loadedID = model.id
        return (loaded.architecture, loaded.supportsAudio)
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

    func reply(to text: String, system: String, history: [ConversationTurn],
               onPhrase: (@Sendable (String) -> Void)? = nil) async throws -> String {
        let runtime = try await ensureSession()
        return try runtime.generate(system: system, user: text, history: history, onPhrase: onPhrase)
    }

    func replyToAudio(_ pcm16k: Data, system: String, history: [ConversationTurn],
                      onPhrase: (@Sendable (String) -> Void)? = nil) async throws -> String {
        let runtime = try await ensureSession()
        return try runtime.generateFromAudio(pcm16k: pcm16k, system: system, history: history, onPhrase: onPhrase)
    }

    private func ensureSession() async throws -> GGUFSession {
        if let session { return session }
        let targetURL = Self.modelURL
        guard FileManager.default.fileExists(atPath: targetURL.path) else {
            throw ConversationError.message("「モデル」タブからGGUFモデルをロードしてください")
        }
        let projURL = Self.projectorURL
        let loaded = try await Task.detached(priority: .userInitiated) {
            try GGUFSession(url: targetURL, projectorURL: projURL)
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

    private let model: OpaquePointer
    private let context: OpaquePointer
    private let vocabulary: OpaquePointer
    private let multimodal: OpaquePointer?
    private let chatTemplate: String?
    private let usesGemma4Template: Bool
    private var cachedTokens: [llama_token] = []
    let architecture: String?
    let projectorPath: String?
    var supportsAudio: Bool { multimodal.map { mtmd_support_audio($0) } ?? false }

    private let contextSize = 2048
    private let batchSize: Int32 = 512
    private let replyLimit = 192

    init(url: URL, projectorURL: URL? = nil) throws {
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
        let threads = Int32(max(2, min(6, ProcessInfo.processInfo.activeProcessorCount - 2)))
        let preferQ8KV = UserDefaults.standard.object(forKey: "llm.kvCacheQuantized") as? Bool ?? true
        let ctxSize = UInt32(2048)
        let bSize = UInt32(512)

        func makeContext(quantizedKV: Bool) -> OpaquePointer? {
            var options = llama_context_default_params()
            options.n_ctx = ctxSize
            options.n_batch = bSize
            options.n_ubatch = bSize
            options.n_threads = threads
            options.n_threads_batch = threads
            options.flash_attn_type = LLAMA_FLASH_ATTN_TYPE_ENABLED
            if quantizedKV {
                options.type_k = GGML_TYPE_Q8_0
                options.type_v = GGML_TYPE_Q8_0
            }
            return llama_init_from_model(model, options)
        }

        let createdContext: OpaquePointer?
        if preferQ8KV {
            if let quantized = makeContext(quantizedKV: true) {
                createdContext = quantized
            } else {
                // Fall back to default F16 KV cache if a model architecture rejects Q8_0 KV.
                LlamaLogCapture.reset()
                createdContext = makeContext(quantizedKV: false)
            }
        } else {
            createdContext = makeContext(quantizedKV: false)
        }

        guard let context = createdContext else {
            let detail = LlamaLogCapture.summary()
            llama_model_free(model)
            throw ConversationError.message(
                detail.map { "LLMのコンテキストを初期化できません: \($0)" } ?? "LLMのコンテキストを初期化できません"
            )
        }
        var createdMultimodal: OpaquePointer?
        if let projectorURL {
            var mtmdParams = mtmd_context_params_default()
            #if targetEnvironment(simulator)
            mtmdParams.use_gpu = false
            #else
            mtmdParams.use_gpu = true
            #endif
            mtmdParams.n_threads = threads
            mtmdParams.print_timings = false
            guard let mtmd = mtmd_init_from_file(projectorURL.path, model, mtmdParams) else {
                let detail = LlamaLogCapture.summary()
                llama_free(context)
                llama_model_free(model)
                throw ConversationError.message(
                    detail.map { "音声プロジェクタ(mmproj)をロードできません: \($0)" }
                        ?? "音声プロジェクタ(mmproj)をロードできません"
                )
            }
            createdMultimodal = mtmd
        }

        self.model = model
        self.context = context
        self.vocabulary = llama_model_get_vocab(model)
        self.multimodal = createdMultimodal
        self.projectorPath = projectorURL?.path
        self.chatTemplate = llama_model_chat_template(model, nil).map { String(cString: $0) }
        self.architecture = Self.metadata(model, "general.architecture")
        self.usesGemma4Template = self.architecture == "gemma4"
    }

    deinit {
        if let multimodal { mtmd_free(multimodal) }
        llama_free(context)
        llama_model_free(model)
    }

    private static func metadata(_ model: OpaquePointer, _ key: String) -> String? {
        var buffer = [CChar](repeating: 0, count: 256)
        guard llama_model_meta_val_str(model, key, &buffer, buffer.count) >= 0 else { return nil }
        return String(cString: buffer)
    }

    private func formatPrompt(system: String, user: String, history: ArraySlice<ConversationTurn>) -> String {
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
            return result
        }

        var formatted = chatTemplate.flatMap { Self.applyTemplate($0, to: rows) }
            ?? Self.applyTemplate("chatml", to: rows)
            ?? rows.map { "\($0.role): \($0.content)" }.joined(separator: "\n") + "\nassistant: "

        // Suppress verbose reasoning blocks for spoken replies on thinking-capable models.
        if chatTemplate?.contains("</think>") == true {
            formatted += "<think>\n\n</think>\n\n"
        }
        return formatted
    }

    private static func applyTemplate(_ template: String, to rows: [(role: String, content: String)]) -> String? {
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
        var length = llama_chat_apply_template(template, messages, messages.count, true, &buffer, Int32(buffer.count))
        if length > Int32(buffer.count) {
            buffer = [CChar](repeating: 0, count: Int(length) + 1)
            length = llama_chat_apply_template(template, messages, messages.count, true, &buffer, Int32(buffer.count))
        }
        guard length > 0, Int(length) <= buffer.count else { return nil }
        return String(bytes: buffer.prefix(Int(length)).map { UInt8(bitPattern: $0) }, encoding: .utf8)
    }

    func generate(system: String, user: String, history: [ConversationTurn],
                  onPhrase: (@Sendable (String) -> Void)?) throws -> String {
        let budget = contextSize - replyLimit
        var tokens = [llama_token](repeating: 0, count: budget)
        var promptCount: Int32 = 0
        for dropped in 0...history.count {
            let prompt = formatPrompt(system: system, user: user, history: history.dropFirst(dropped))
            promptCount = llama_tokenize(vocabulary, prompt, Int32(prompt.utf8.count), &tokens, Int32(budget), true, true)
            if promptCount > 0 { break }
        }
        guard promptCount > 0 else {
            throw ConversationError.message("入力が長すぎます。システムプロンプトやメモリを短くしてください")
        }
        let promptTokens = Array(tokens.prefix(Int(promptCount)))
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

        return try sampleResponse(from: nextPosition, promptTokens: promptTokens, cacheResult: true, onPhrase: onPhrase)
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

        let marker = String(cString: mtmd_default_marker())
        let prompt = formatPrompt(system: system, user: "\n\(marker)\n", history: history[...])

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
        return try sampleResponse(from: position, promptTokens: [], cacheResult: false, onPhrase: onPhrase)
    }

    private func sampleResponse(
        from startPosition: llama_pos,
        promptTokens: [llama_token],
        cacheResult: Bool,
        onPhrase: (@Sendable (String) -> Void)?
    ) throws -> String {
        guard let sampler = llama_sampler_init_greedy() else {
            cachedTokens.removeAll()
            throw ConversationError.message("LLMのサンプラーを初期化できません")
        }
        defer { llama_sampler_free(sampler) }

        var nextPosition = startPosition
        var bytes = [UInt8]()
        var generatedTokens: [llama_token] = []
        var phraseStart = 0
        for _ in 0..<replyLimit {
            if Task.isCancelled {
                cachedTokens.removeAll()
                throw CancellationError()
            }
            let token = llama_sampler_sample(sampler, context, -1)
            if llama_vocab_is_eog(vocabulary, token) { break }
            generatedTokens.append(token)
            var piece = [CChar](repeating: 0, count: 256)
            let count = llama_token_to_piece(vocabulary, token, &piece, 256, 0, false)
            guard count >= 0 else {
                cachedTokens.removeAll()
                throw ConversationError.message("LLMの出力を変換できません")
            }
            bytes.append(contentsOf: piece.prefix(Int(count)).map { UInt8(bitPattern: $0) })
            if let onPhrase, let phrase = String(bytes: bytes[phraseStart...], encoding: .utf8),
               !phrase.contains("<think>"),
               phrase.count >= 36 || (phrase.count >= 6 && phrase.last.map({ "。！？.!?\n".contains($0) }) == true) {
                onPhrase(phrase)
                phraseStart = bytes.count
            }
            nextPosition = try decodeTokens([token], from: nextPosition)
        }

        if cacheResult {
            cachedTokens = promptTokens + generatedTokens
        } else {
            cachedTokens.removeAll()
        }

        if let onPhrase, phraseStart < bytes.count {
            let tail = Self.stripThinking(String(decoding: bytes[phraseStart...], as: UTF8.self))
            if !tail.isEmpty { onPhrase(tail) }
        }
        let raw = String(decoding: bytes, as: UTF8.self)
        let response = Self.stripThinking(raw).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !response.isEmpty else { throw ConversationError.message("LLMの応答が空です") }
        return response
    }

    private static func stripThinking(_ text: String) -> String {
        text.replacingOccurrences(of: "<think>[\\s\\S]*?</think>", with: "", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func decodeTokens(_ tokens: [llama_token], from start: llama_pos) throws -> llama_pos {
        var position = start
        var offset = 0
        var mutableTokens = tokens
        while offset < mutableTokens.count {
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
