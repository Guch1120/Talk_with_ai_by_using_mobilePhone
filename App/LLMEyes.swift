import CoreGraphics
import Foundation
import ImageIO
import llama
#if canImport(os)
import os
#endif

/// Lets the loaded LLM look at a picture and answer a question about it, next to the conversation and the planning.
///
/// It has its own small context and forgets every picture after the answer: what was seen is kept as words by the caller.
/// The projector (`mmproj-<name of the LLM>…`, about 1 GB) is loaded with the first picture and stays until `close()`.
final class LLMEyes: @unchecked Sendable {
    struct Answer: Sendable {
        var text = ""
        var pictureTokens = 0, promptTokens = 0, outputTokens = 0
        /// Loading the projector (first picture only), the picture itself, and writing the answer.
        var loadMs = 0.0, seeMs = 0.0, generateMs = 0.0
    }

    private static let contextTokens = 2048
    private static let batchTokens = 512

    private let handle: LlamaModelHandle
    private let file: URL?
    private let vocabulary: OpaquePointer
    private let format: @Sendable (_ system: String, _ user: String) -> String
    private let queue = DispatchQueue(label: "llm.eyes", qos: .userInitiated)
    // Used on `queue` only.
    private var context: OpaquePointer?
    private var projector: OpaquePointer?

    /// Whether there is a projector for this LLM.
    var isAvailable: Bool { file != nil }

    init(handle: LlamaModelHandle, projector file: URL?, format: @escaping @Sendable (String, String) -> String) {
        self.handle = handle
        self.file = file
        self.format = format
        vocabulary = llama_model_get_vocab(handle.model)
    }

    deinit { free() }

    private func free() {
        if let context { llama_free(context) }
        if let projector { mtmd_free(projector) }
        context = nil
        projector = nil
    }

    /// Gives the memory back until the next picture.
    func close() async {
        await withCheckedContinuation { done in queue.async { self.free(); done.resume() } }
    }

    /// `picture`: a JPEG or PNG file.
    func look(at picture: Data, question: String, grammar: String?, maxTokens: Int) async throws -> Answer {
        try await withCheckedThrowingContinuation { continuation in
            queue.async { continuation.resume(with: Result { try self.run(picture, question, grammar, maxTokens) }) }
        }
    }

    /// Which of these things are in the picture? One "thing: ある/ない" per line. The model only decides between the two words;
    /// everything else is given to it, several tokens at once.
    func check(_ picture: Data, for things: [String]) async throws -> Answer {
        let question = "この写真に次の物は写っていますか。1つずつ、写っていれば「ある」、写っていなければ「ない」と答えてください。\n" + things.joined(separator: "\n")
        return try await withCheckedThrowingContinuation { continuation in
            queue.async { continuation.resume(with: Result { try self.run(picture, question, nil, 0, things: things) }) }
        }
    }

    private func decide(_ things: [String], from start: llama_pos, _ context: OpaquePointer, _ answer: inout Answer) throws {
        let yes = tokens(" ある"), no = tokens(" ない")
        guard let first = yes.first, let second = no.first, first != second else { throw ConversationError.message("このLLMでは一覧の確認ができません") }
        var position = start, pending: [llama_token] = []
        for (index, thing) in things.enumerated() {
            pending += tokens((index == 0 ? "" : "\n") + thing + ":")
            var batch = llama_batch_init(Int32(pending.count), 0, 1)
            defer { llama_batch_free(batch) }
            for (i, token) in pending.enumerated() {
                batch.token[i] = token
                batch.pos[i] = position + llama_pos(i)
                batch.n_seq_id[i] = 1
                batch.seq_id[i]?[0] = 0
                batch.logits[i] = i == pending.count - 1 ? 1 : 0
            }
            batch.n_tokens = Int32(pending.count)
            guard Int(position) + pending.count < Self.contextTokens, llama_decode(context, batch) == 0,
                  let logits = llama_get_logits_ith(context, -1) else { throw ConversationError.message("画像への答えの処理に失敗しました") }
            position += llama_pos(pending.count)
            answer.outputTokens += pending.count
            let isThere = logits[Int(first)] > logits[Int(second)]
            answer.text += (index == 0 ? "" : "\n") + thing + (isThere ? ": ある" : ": ない")
            pending = isThere ? yes : no
        }
    }

    private func tokens(_ text: String) -> [llama_token] {
        let bytes = Int32(text.utf8.count)
        var out = [llama_token](repeating: 0, count: Int(bytes) + 8)
        let count = llama_tokenize(vocabulary, text, bytes, &out, Int32(out.count), false, false)
        return count > 0 ? Array(out.prefix(Int(count))) : []
    }

    private func run(_ picture: Data, _ question: String, _ grammar: String?, _ maxTokens: Int, things: [String] = []) throws -> Answer {
        var answer = Answer()
        let start = ProcessInfo.processInfo.systemUptime
        try load()
        guard let context, let projector else { throw ConversationError.message("画像を見る準備ができません") }
        let loaded = ProcessInfo.processInfo.systemUptime
        answer.loadMs = (loaded - start) * 1000

        let (width, height, pixels) = try Self.pixels(of: picture)
        guard let bitmap = pixels.withUnsafeBufferPointer({ mtmd_bitmap_init(UInt32(width), UInt32(height), $0.baseAddress) }),
              let chunks = mtmd_input_chunks_init() else { throw ConversationError.message("画像を変換できません") }
        defer { mtmd_bitmap_free(bitmap); mtmd_input_chunks_free(chunks) }
        var bitmaps: [OpaquePointer?] = [bitmap]
        // Without the empty instructions that the format puts first.
        let text = format("", String(cString: mtmd_default_marker()) + question).replacingOccurrences(of: "<|turn>system\n<turn|>\n", with: "")
        let status = text.withCString { text -> Int32 in
            var input = mtmd_input_text(text: text, text_len: strlen(text), add_special: true, parse_special: true)
            return bitmaps.withUnsafeMutableBufferPointer { mtmd_tokenize(projector, chunks, &input, $0.baseAddress, $0.count) }
        }
        guard status == 0 else { throw ConversationError.message("画像の入力を作れません（\(status)）") }

        let memory = llama_get_memory(context)
        llama_memory_clear(memory, true)
        var position: llama_pos = 0
        let count = mtmd_input_chunks_size(chunks)
        for index in 0..<count {
            guard let chunk = mtmd_input_chunks_get(chunks, index) else { continue }
            let before = position
            guard mtmd_helper_eval_chunk_single(projector, context, chunk, before, 0, Int32(Self.batchTokens), index == count - 1, &position) == 0 else {
                throw ConversationError.message("画像の処理に失敗しました")
            }
            if mtmd_input_chunk_get_type(chunk) == MTMD_INPUT_CHUNK_TYPE_IMAGE { answer.pictureTokens += Int(position - before) }
        }
        llama_synchronize(context)
        answer.promptTokens = Int(position)
        let seen = ProcessInfo.processInfo.systemUptime
        answer.seeMs = (seen - loaded) * 1000

        if !things.isEmpty {
            try decide(things, from: position, context, &answer)
            answer.generateMs = (ProcessInfo.processInfo.systemUptime - seen) * 1000
            return answer
        }
        let sampler = try LLMTaskContext.Sampler(vocabulary: vocabulary, grammar: grammar, temperature: 0, seed: 0)
        var batch = llama_batch_init(1, 0, 1), bytes: [UInt8] = []
        defer { llama_batch_free(batch) }
        let limit = min(maxTokens, Self.contextTokens - Int(position))
        while answer.outputTokens < limit {
            guard let token = sampler.next(context, -1) else { throw ConversationError.message("画像への答えを作れません") }
            if llama_vocab_is_eog(vocabulary, token) { break }
            sampler.accept(token)
            var buffer = [CChar](repeating: 0, count: 256)
            let length = llama_token_to_piece(vocabulary, token, &buffer, 256, 0, false)
            if length > 0 { bytes += buffer.prefix(Int(length)).map { UInt8(bitPattern: $0) } }
            answer.outputTokens += 1
            batch.token[0] = token
            batch.pos[0] = position
            batch.n_seq_id[0] = 1
            batch.seq_id[0]?[0] = 0
            batch.logits[0] = 1
            batch.n_tokens = 1
            guard llama_decode(context, batch) == 0 else { throw ConversationError.message("画像への答えの処理に失敗しました") }
            position += 1
        }
        answer.generateMs = (ProcessInfo.processInfo.systemUptime - seen) * 1000
        answer.text = String(decoding: bytes, as: UTF8.self)
        return answer
    }

    private func load() throws {
        if projector == nil {
            guard let file else { throw ConversationError.message("このLLM用の画像プロジェクタ（mmproj）がありません") }
            #if os(iOS) && !targetEnvironment(simulator)
            let available = Int64(os_proc_available_memory())
            if available > 0, available < 1_800 * 1_048_576 { throw ConversationError.message("メモリが足りないため、画像を見られません") }
            #endif
            var options = mtmd_context_params_default()
            #if targetEnvironment(simulator)
            options.use_gpu = false
            #else
            options.use_gpu = true
            #endif
            options.n_threads = 2
            options.print_timings = false
            guard let made = mtmd_init_from_file(file.path, handle.model, options) else { throw ConversationError.message("画像プロジェクタを読み込めません") }
            guard mtmd_support_vision(made) else {
                mtmd_free(made)
                throw ConversationError.message("このプロジェクタは画像に対応していません")
            }
            projector = made
        }
        if context == nil {
            var options = llama_context_default_params()
            options.n_ctx = UInt32(Self.contextTokens)
            options.n_batch = UInt32(Self.batchTokens)
            options.n_ubatch = UInt32(Self.batchTokens)
            options.n_threads = 2
            options.n_threads_batch = 2
            options.flash_attn_type = LLAMA_FLASH_ATTN_TYPE_ENABLED
            options.no_perf = true
            guard let made = llama_init_from_model(handle.model, options) else { throw ConversationError.message("画像用の領域を作れません") }
            context = made
        }
    }

    /// RGB, 8 bits each, without padding.
    private static func pixels(of picture: Data) throws -> (Int, Int, [UInt8]) {
        guard let source = CGImageSourceCreateWithData(picture as CFData, nil), let image = CGImageSourceCreateImageAtIndex(source, 0, nil) else {
            throw ConversationError.message("画像を読めません")
        }
        let width = image.width, height = image.height
        var rgba = [UInt8](repeating: 255, count: width * height * 4)
        let drawn = rgba.withUnsafeMutableBytes { bytes -> Bool in
            guard let canvas = CGContext(
                data: bytes.baseAddress, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
                space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
            ) else { return false }
            canvas.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
            return true
        }
        guard drawn else { throw ConversationError.message("画像を読めません") }
        var rgb = [UInt8](repeating: 0, count: width * height * 3)
        for i in 0..<(width * height) {
            rgb[i * 3] = rgba[i * 4]
            rgb[i * 3 + 1] = rgba[i * 4 + 1]
            rgb[i * 3 + 2] = rgba[i * 4 + 2]
        }
        return (width, height, rgb)
    }
}
