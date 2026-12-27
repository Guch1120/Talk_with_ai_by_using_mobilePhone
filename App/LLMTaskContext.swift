import Foundation
import llama
#if canImport(Accelerate)
import Accelerate
#endif
#if canImport(os)
import os
#endif

/// Lets the loaded LLM do a separate piece of work, such as planning for a robot, next to the conversation.
///
/// It has its own context, so the conversation's KV cache stays warm and the next reply is as fast as before.
/// The start of the prompt that stays the same between calls is not evaluated again.
/// What the LLM learned for planning (a LoRA adapter, `plan-<name of the LLM>…`) applies here only: it talks as before.
final class LLMTaskContext: @unchecked Sendable {
    struct Output: Sendable {
        var text = ""
        var promptTokens = 0
        var cachedTokens = 0
        var outputTokens = 0
        var promptMs = 0.0
        var generateMs = 0.0
        var stoppedAtLimit = false
        /// How often the LLM ran for the output, and how many tokens came from right guesses.
        var evaluations = 0
        var acceptedGuesses = 0
        /// Parts of `generateMs`: choosing words, guessing, evaluating.
        var sampleMs = 0.0
        var guessMs = 0.0
        var evaluateMs = 0.0
    }

    private let contextTokens: Int
    private static let batchTokens = 512

    private let handle: LlamaModelHandle
    private let vocabulary: OpaquePointer
    private let format: @Sendable (_ system: String, _ user: String) -> String
    private let queue = DispatchQueue(label: "llm.task", qos: .userInitiated)
    // Everything below is used on `queue` only.
    private var context: OpaquePointer?
    private var cached: [llama_token] = []
    private let draft: LLMDraftModel?
    private var drafter: LLMDrafter?

    /// The adapter in use. It belongs to the model and is freed with it.
    let adapterName: String?
    private let adapter: OpaquePointer?
    private var usesAdapter = true

    /// A second one without the adapter, for reading a request: switching would throw away what this one has evaluated.
    let reader: LLMTaskContext?

    static func isAdapter(_ fileName: String) -> Bool { fileName.lowercased().hasPrefix("plan-") }

    init(handle: LlamaModelHandle, draft: LLMDraftModel? = nil, adapter file: URL? = nil, contextTokens: Int = 4096, hasReader: Bool = false,
         format: @escaping @Sendable (String, String) -> String) {
        self.handle = handle
        self.vocabulary = llama_model_get_vocab(handle.model)
        self.format = format
        self.draft = draft
        self.contextTokens = contextTokens
        reader = hasReader ? LLMTaskContext(handle: handle, draft: draft, contextTokens: 3072, format: format) : nil
        adapter = file.flatMap { llama_adapter_lora_init(handle.model, $0.path) }
        adapterName = adapter == nil ? nil : file?.lastPathComponent
    }

    deinit {
        drafter = nil
        if let context { llama_free(context) }
    }

    private final class Flag: @unchecked Sendable {
        private let lock = NSLock()
        private var value = false
        var isSet: Bool { lock.withLock { value } }
        func set() { lock.withLock { value = true } }
    }

    func generate(
        system: String, user: String, grammar: String?, maxTokens: Int, temperature: Float = 0.3, seed: UInt32 = 0, adapted: Bool = true
    ) async throws -> Output {
        let cancelled = Flag()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                queue.async { [self] in
                    continuation.resume(with: Result {
                        try use(adapted)
                        return try run(system: system, user: user, grammar: grammar, maxTokens: maxTokens, temperature: temperature, seed: seed, cancelled: cancelled)
                    })
                }
            }
        } onCancel: {
            cancelled.set()
        }
    }

    /// With or without what was learned for planning. What was evaluated the other way does not count any more.
    private func use(_ adapted: Bool) throws {
        guard adapter != nil, adapted != usesAdapter else { return }
        if let context {
            llama_memory_clear(llama_get_memory(context), true)
            try apply(adapted, to: context)
        }
        cached = []
        usesAdapter = adapted
    }

    private func apply(_ adapted: Bool, to context: OpaquePointer) throws {
        var adapters: [OpaquePointer?] = adapted && adapter != nil ? [adapter] : [], scales: [Float] = adapters.map { _ in 1 }
        guard llama_set_adapters_lora(context, &adapters, adapters.count, &scales) == 0 else { throw ConversationError.message("計画用の追加学習を読み込めません") }
    }

    private func run(
        system: String, user: String, grammar: String?, maxTokens: Int, temperature: Float, seed: UInt32, cancelled: Flag
    ) throws -> Output {
        if cancelled.isSet { throw CancellationError() }
        let context = try self.context ?? makeContext()
        self.context = context
        if drafter == nil, let draft { drafter = LLMDrafter(draft, target: context) }
        drafter?.reset()
        let tokens = tokenize(format(system, user))
        guard !tokens.isEmpty, tokens.count + maxTokens <= contextTokens else {
            throw ConversationError.message("計画用の入力が長すぎます（\(tokens.count)トークン）")
        }
        var output = Output()
        output.promptTokens = tokens.count
        let start = ProcessInfo.processInfo.systemUptime

        let memory = llama_get_memory(context)
        var reused = 0
        // The last token is always decoded again: its logits choose the first word.
        while reused < min(cached.count, tokens.count - 1), cached[reused] == tokens[reused] { reused += 1 }
        // A sliding-window cache may have dropped the start.
        if reused > 0, llama_memory_seq_pos_min(memory, 0) > 0 || !llama_memory_seq_rm(memory, 0, llama_pos(reused), -1) { reused = 0 }
        if reused == 0 { llama_memory_clear(memory, true) }
        cached = []
        output.cachedTokens = reused
        var batch = llama_batch_init(Int32(Self.batchTokens), 0, 1)
        defer { llama_batch_free(batch) }
        var position = reused
        while position < tokens.count {
            if cancelled.isSet { throw CancellationError() }
            let count = min(Self.batchTokens, tokens.count - position)
            for i in 0..<count { fill(&batch, i, tokens[position + i], position + i, last: position + i == tokens.count - 1) }
            batch.n_tokens = Int32(count)
            try decode(batch, context)
            position += count
        }
        let prompted = ProcessInfo.processInfo.systemUptime
        output.promptMs = (prompted - start) * 1000

        let sampler = try Sampler(vocabulary: vocabulary, grammar: grammar, temperature: temperature, seed: seed)
        var written: [llama_token] = [], bytes: [UInt8] = []
        output.stoppedAtLimit = true
        // Tokens the LLM has been given but not yet confirmed, and the place in the last batch to read next.
        var guesses: [llama_token] = [], row: Int32 = -1
        drafter?.keepState(at: -1)
        while written.count < maxTokens {
            if cancelled.isSet { throw CancellationError() }
            let t0 = ProcessInfo.processInfo.systemUptime
            // Waits for the GPU here, so that the time of the evaluation is not counted as choosing.
            llama_synchronize(context)
            let t1 = ProcessInfo.processInfo.systemUptime
            output.evaluateMs += (t1 - t0) * 1000
            guard let token = sampler.next(context, row) else { throw ConversationError.message("計画の生成に失敗しました") }
            if llama_vocab_is_eog(vocabulary, token) {
                output.stoppedAtLimit = false
                break
            }
            sampler.accept(token)
            output.sampleMs += (ProcessInfo.processInfo.systemUptime - t1) * 1000
            bytes += piece(token)
            written.append(token)
            if let guess = guesses.first, guess == token {
                guesses.removeFirst()
                position += 1
                row += 1
                output.acceptedGuesses += 1
                continue
            }
            // Wrong guesses leave the cache again.
            if !guesses.isEmpty { llama_memory_seq_rm(memory, 0, llama_pos(position), -1) }
            if row >= 0 { drafter?.keepState(at: row) }
            let t2 = ProcessInfo.processInfo.systemUptime
            guesses = drafter?.guess(after: token, at: position, limit: maxTokens - written.count) ?? []
            let t3 = ProcessInfo.processInfo.systemUptime
            output.guessMs += (t3 - t2) * 1000
            fill(&batch, 0, token, position, last: true)
            for (i, guess) in guesses.enumerated() { fill(&batch, i + 1, guess, position + i + 1, last: true) }
            batch.n_tokens = Int32(guesses.count + 1)
            try decode(batch, context)
            output.evaluations += 1
            output.evaluateMs += (ProcessInfo.processInfo.systemUptime - t3) * 1000
            position += 1
            row = 0
        }
        if !guesses.isEmpty { llama_memory_seq_rm(memory, 0, llama_pos(position), -1) }
        output.generateMs = (ProcessInfo.processInfo.systemUptime - prompted) * 1000
        output.outputTokens = written.count
        output.text = String(decoding: bytes, as: UTF8.self)
        cached = tokens + written
        return output
    }

    /// The LLM as the brain of `RobotPlanner`.
    func brain(judges: LLMJudgeBox, seed: UInt32 = .random(in: 0..<UInt32.max), maxTokens: Int = RobotPlanner.maxOutputTokens) -> RobotPlanner.Think {
        func ask(adapted: Bool) -> RobotPlanner.Think.Ask {
            { system, user, grammar in
                let out = try await (adapted ? self : self.reader ?? self).generate(
                    system: system, user: user, grammar: grammar, maxTokens: maxTokens, temperature: adapted ? 0.3 : 0, seed: seed, adapted: adapted
                )
                return RobotPlanner.Thought(
                    text: out.text, promptTokens: out.promptTokens, cachedTokens: out.cachedTokens,
                    outputTokens: out.outputTokens, promptMs: out.promptMs, generateMs: out.generateMs
                )
            }
        }
        func judge(_ question: LLMJudge.Question, above limit: Float) -> RobotPlanner.Think.Judge {
            { request, conversation in
                let score = await judges.score(question, prompt: LLMJudge.requestPrompt(request: request, conversation: conversation), label: request, timeoutMs: 3000)
                return (score ?? 0) > limit
            }
        }
        return RobotPlanner.Think(
            plan: ask(adapted: true), read: ask(adapted: false),
            wantsAll: judge(.all, above: LLMJudge.allMinScore), isCareful: judge(.careful, above: LLMJudge.carefulMinScore),
            asksHowMany: judge(.howMany, above: LLMJudge.howManyMinScore)
        )
    }

    private func fill(_ batch: inout llama_batch, _ i: Int, _ token: llama_token, _ position: Int, last: Bool) {
        batch.token[i] = token
        batch.pos[i] = llama_pos(position)
        batch.n_seq_id[i] = 1
        batch.seq_id[i]?[0] = 0
        batch.logits[i] = last ? 1 : 0
    }

    private func decode(_ batch: llama_batch, _ context: OpaquePointer) throws {
        guard llama_decode(context, batch) == 0 else {
            llama_memory_clear(llama_get_memory(context), true)
            throw ConversationError.message("計画用のトークン処理に失敗しました")
        }
    }

    private func makeContext() throws -> OpaquePointer {
        #if os(iOS)
        let available = Int64(os_proc_available_memory())
        if available > 0, available < 600 * 1_048_576 {
            throw ConversationError.message("メモリが足りないため、計画用の領域を作れません")
        }
        #endif
        var options = llama_context_default_params()
        options.n_ctx = UInt32(contextTokens)
        options.n_batch = UInt32(Self.batchTokens)
        options.n_ubatch = 256
        options.n_threads = 2
        options.n_threads_batch = 2
        options.flash_attn_type = LLAMA_FLASH_ATTN_TYPE_ENABLED
        options.type_k = GGML_TYPE_Q8_0
        options.type_v = GGML_TYPE_Q8_0
        options.no_perf = true
        guard let context = llama_init_from_model(handle.model, options) else {
            throw ConversationError.message("計画用の領域を作れません")
        }
        do { try apply(usesAdapter, to: context) } catch {
            llama_free(context)
            throw error
        }
        return context
    }

    private func tokenize(_ text: String) -> [llama_token] {
        let bytes = Int32(text.utf8.count)
        var tokens = [llama_token](repeating: 0, count: Int(bytes) + 16)
        let count = llama_tokenize(vocabulary, text, bytes, &tokens, Int32(tokens.count), true, true)
        return count > 0 ? Array(tokens.prefix(Int(count))) : []
    }

    private func piece(_ token: llama_token) -> [UInt8] {
        var buffer = [CChar](repeating: 0, count: 256)
        let count = llama_token_to_piece(vocabulary, token, &buffer, 256, 0, false)
        return count > 0 ? buffer.prefix(Int(count)).map { UInt8(bitPattern: $0) } : []
    }

    /// Chooses freely first and asks the grammar about that one token. Only a refused token makes it check the whole
    /// vocabulary, which is slow with 262,000 entries.
    final class Sampler {
        private let chain: UnsafeMutablePointer<llama_sampler>
        private let grammar: UnsafeMutablePointer<llama_sampler>?
        private var candidates: [llama_token_data]
        private let fresh: [llama_token_data]

        init(vocabulary: OpaquePointer, grammar text: String?, temperature: Float, seed: UInt32) throws {
            var made: UnsafeMutablePointer<llama_sampler>?
            if let text {
                made = llama_sampler_init_grammar(vocabulary, text, "root")
                guard made != nil else { throw ConversationError.message("計画の文法を読み込めません") }
            }
            guard let chain = llama_sampler_chain_init(llama_sampler_chain_default_params()) else {
                if let made { llama_sampler_free(made) }
                throw ConversationError.message("サンプラーを初期化できません")
            }
            llama_sampler_chain_add(chain, llama_sampler_init_top_k(40))
            llama_sampler_chain_add(chain, llama_sampler_init_top_p(0.95, 1))
            llama_sampler_chain_add(chain, llama_sampler_init_min_p(0.05, 1))
            llama_sampler_chain_add(chain, llama_sampler_init_temp(temperature))
            llama_sampler_chain_add(chain, llama_sampler_init_dist(seed))
            self.chain = chain
            grammar = made
            fresh = (0..<llama_vocab_n_tokens(vocabulary)).map { llama_token_data(id: $0, logit: 0, p: 0) }
            candidates = fresh
        }

        deinit {
            llama_sampler_free(chain)
            if let grammar { llama_sampler_free(grammar) }
        }

        func next(_ context: OpaquePointer, _ row: Int32) -> llama_token? {
            guard let logits = llama_get_logits_ith(context, row) else { return nil }
            guard let free = choose(logits, following: nil) else { return nil }
            guard let grammar else { return free }
            var one = llama_token_data(id: free, logit: 1, p: 0)
            let allowed = withUnsafeMutablePointer(to: &one) { pointer -> Bool in
                var array = llama_token_data_array(data: pointer, size: 1, selected: -1, sorted: false)
                llama_sampler_apply(grammar, &array)
                return pointer.pointee.logit != -.infinity
            }
            return allowed ? free : choose(logits, following: grammar)
        }

        private func choose(_ logits: UnsafeMutablePointer<Float>, following grammar: UnsafeMutablePointer<llama_sampler>?) -> llama_token? {
            candidates.withUnsafeMutableBufferPointer { buffer in
                #if canImport(Accelerate)
                // The ids, then every logit into its entry of three 4-byte fields.
                fresh.withUnsafeBufferPointer { buffer.baseAddress!.update(from: $0.baseAddress!, count: $0.count) }
                buffer.baseAddress!.withMemoryRebound(to: Float.self, capacity: buffer.count * 3) {
                    vDSP_mmov(logits, $0 + 1, 1, vDSP_Length(buffer.count), 1, 3)
                }
                #else
                for i in 0..<buffer.count { buffer[i] = llama_token_data(id: llama_token(i), logit: logits[i], p: 0) }
                #endif
                var array = llama_token_data_array(data: buffer.baseAddress, size: buffer.count, selected: -1, sorted: false)
                if let grammar { llama_sampler_apply(grammar, &array) }
                llama_sampler_apply(chain, &array)
                guard array.selected >= 0, Int(array.selected) < array.size else { return nil }
                return buffer[Int(array.selected)].id
            }
        }

        func accept(_ token: llama_token) {
            if let grammar { llama_sampler_accept(grammar, token) }
            llama_sampler_accept(chain, token)
        }
    }
}
