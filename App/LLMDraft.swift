import Foundation
import llama
#if canImport(Accelerate)
import Accelerate
#endif

/// The small model that guesses the next few words of the loaded LLM (Gemma 4's MTP drafter, 60-170 MB).
///
/// The LLM checks several guessed tokens in one evaluation and keeps the right ones, so the text is what it would have
/// written anyway, in fewer evaluations. The file sits next to the LLM: `mtp-<name of the LLM without its quantization>…`.
final class LLMDraftModel: @unchecked Sendable {
    let handle: LlamaModelHandle
    let name: String

    init?(file: URL, target: OpaquePointer) {
        var parameters = llama_model_default_params()
        #if targetEnvironment(simulator)
        parameters.n_gpu_layers = 0
        #else
        parameters.n_gpu_layers = 999
        #endif
        guard let model = llama_model_load_from_file(file.path, parameters) else { return nil }
        handle = LlamaModelHandle(model)
        name = file.lastPathComponent
        // A drafter of another size would read the wrong state.
        guard llama_model_n_embd_out(model) == llama_model_n_embd_out(target) else { return nil }
    }

    static func isDraft(_ fileName: String) -> Bool { fileName.lowercased().hasPrefix("mtp-") }

    /// "gemma-4-E4B-it-qat-UD-Q4_K_XL.gguf" goes with "mtp-gemma-4-E4B-it-qat-Q8_0.gguf".
    static func file(for llm: URL) -> URL? { LLMCompanionFile.find("mtp-", for: llm) }
}

/// Small files that belong to one LLM and sit next to it, named by a prefix and the LLM's name.
enum LLMCompanionFile {
    static func find(_ prefix: String, for llm: URL) -> URL? {
        let folder = llm.deletingLastPathComponent(), name = llm.lastPathComponent.lowercased()
        let files = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? []
        return files.first { file in
            let words = file.deletingPathExtension().lastPathComponent.lowercased().split(separator: "-")
            // Without the prefix and the quantization.
            return file.lastPathComponent.lowercased().hasPrefix(prefix) && words.count > 2 && name.hasPrefix(words.dropFirst().dropLast().joined(separator: "-"))
        }
    }
}

/// Guesses for one context of the LLM. It reads that context's KV cache and has none of its own.
final class LLMDrafter {
    struct Counts: Sendable {
        var evaluations = 0
        var guessed = 0
        var accepted = 0
    }

    /// More guesses cost more when they are wrong.
    static let maxGuesses = 4
    /// Stops guessing when the drafter itself is unsure.
    private static let minProbability: Float = 0.4

    private(set) var counts = Counts()
    private let model: LLMDraftModel
    private let target: OpaquePointer
    private let context: OpaquePointer
    private let batch: OpaquePointer
    private let width: Int
    private let vocabularySize: Int
    private var state: [Float]
    private var scratch: [Float] = []
    private var hasState = false

    init?(_ model: LLMDraftModel, target: OpaquePointer) {
        var options = llama_context_default_params()
        options.n_ctx = llama_n_ctx(target)
        options.n_batch = 32
        options.n_ubatch = 32
        options.n_threads = llama_n_threads(target)
        options.n_threads_batch = llama_n_threads_batch(target)
        options.flash_attn_type = LLAMA_FLASH_ATTN_TYPE_ENABLED
        options.ctx_type = LLAMA_CONTEXT_TYPE_MTP
        options.ctx_other = target
        options.no_perf = true
        guard let context = llama_init_from_model(model.handle.model, options) else { return nil }
        guard let batch = llama_batch_ext_init(context) else {
            llama_free(context)
            return nil
        }
        self.model = model
        self.target = target
        self.context = context
        self.batch = batch
        width = Int(llama_model_n_embd_out(model.handle.model))
        vocabularySize = Int(llama_vocab_n_tokens(llama_model_get_vocab(model.handle.model)))
        state = [Float](repeating: 0, count: width)
        // Only the tokens with logits: the drafter starts from the last one that was accepted.
        llama_set_embeddings_nextn(target, true, true)
        llama_set_embeddings_nextn(context, true, true)
    }

    /// Call it before the target context is freed.
    deinit {
        llama_batch_ext_free(batch)
        llama_free(context)
    }

    func reset() {
        hasState = false
        counts = Counts()
    }

    /// Remembers what the LLM thought at the token at `index` of the last batch, the starting point of the next guesses.
    func keepState(at index: Int32) {
        guard let row = llama_get_embeddings_nextn_ith(target, index) else {
            hasState = false
            return
        }
        state.withUnsafeMutableBufferPointer { $0.baseAddress?.update(from: row, count: width) }
        hasState = true
    }

    /// The likely tokens after `token`, which goes to `position` and is not in the KV cache yet.
    func guess(after token: llama_token, at position: Int, limit: Int) -> [llama_token] {
        guard hasState, limit > 0 else { return [] }
        var guesses: [llama_token] = [], next = token, position = llama_pos(position)
        while guesses.count < min(limit, Self.maxGuesses) {
            llama_batch_ext_clear(batch)
            let index = llama_batch_ext_add_token(batch, 0, next)
            guard index >= 0, llama_batch_ext_set_pos(batch, index, &position), llama_batch_ext_set_output_logits(batch, index, true) else { break }
            // Every guess keeps the first position: the drafter was trained so, it only reads the LLM's cache.
            let isSet = state.withUnsafeBufferPointer {
                llama_batch_ext_set_embd_state(batch, index, llama_embd(data: $0.baseAddress, n_rows: 1, n_embd: width))
            }
            guard isSet, llama_process(context, LLAMA_PROCESS_TYPE_DECODE, batch) == 0,
                  let logits = llama_get_logits_ith(context, index), let row = llama_get_embeddings_nextn_ith(context, index) else { break }
            let (best, probability) = top(logits)
            if probability < Self.minProbability { break }
            guesses.append(best)
            next = best
            state.withUnsafeMutableBufferPointer { $0.baseAddress?.update(from: row, count: width) }
        }
        hasState = false
        return guesses
    }

    func note(guessed: Int, accepted: Int) {
        counts.evaluations += 1
        counts.guessed += guessed
        counts.accepted += accepted
    }

    /// The best token and its probability.
    private func top(_ logits: UnsafeMutablePointer<Float>) -> (llama_token, Float) {
        #if canImport(Accelerate)
        // 262,000 entries: a plain loop takes longer than the drafter itself in a debug build.
        let size = vDSP_Length(vocabularySize)
        var highest: Float = 0, index: vDSP_Length = 0, sum: Float = 0
        vDSP_maxvi(logits, 1, &highest, &index, size)
        if scratch.count != vocabularySize { scratch = [Float](repeating: 0, count: vocabularySize) }
        var offset = -highest, count = Int32(vocabularySize)
        scratch.withUnsafeMutableBufferPointer { buffer in
            let out = buffer.baseAddress!
            vDSP_vsadd(logits, 1, &offset, out, 1, size)
            vvexpf(out, out, &count)
            vDSP_sve(out, 1, &sum, size)
        }
        return (llama_token(index), sum > 0 ? 1 / sum : 0)
        #else
        var best = [(id: Int, logit: Float)]()
        var limit = -Float.infinity
        for i in 0..<vocabularySize where logits[i] > limit {
            best.append((i, logits[i]))
            if best.count > 10 {
                best.remove(at: best.indices.min { best[$0].logit < best[$1].logit }!)
                limit = best.map(\.logit).min()!
            }
        }
        guard let first = best.max(by: { $0.logit < $1.logit }) else { return (0, 0) }
        return (llama_token(first.id), 1 / best.reduce(0) { $0 + exp($1.logit - first.logit) })
        #endif
    }
}
