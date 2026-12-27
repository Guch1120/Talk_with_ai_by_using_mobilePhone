import Foundation
import llama
#if canImport(os)
import os
#endif

/// Frees the model once neither the conversation session nor the judge uses it.
final class LlamaModelHandle: @unchecked Sendable {
    let model: OpaquePointer

    init(_ model: OpaquePointer) { self.model = model }

    deinit { llama_model_free(model) }
}

/// Asks the loaded LLM two-way questions and reads the answer from the first token's logits.
/// Small models rarely call a tool while they talk, but answer "is a search needed?" correctly when only asked that.
///
/// It has its own small context: the conversation's KV cache stays untouched, and it answers while a reply is being
/// generated. Each question keeps its fixed instruction cached in a sequence of its own.
final class LLMJudge: @unchecked Sendable {
    enum Question: Int32, CaseIterable, Sendable {
        case search = 0
        case reaction = 1
        case action = 2
        case all = 3
        case careful = 4
        case correction = 5
        case howMany = 6

        // Gemma 4 E2B on held-out examples: 19 of 20 utterances right for search, 31-32 of 32 interjections for reaction
        // (from a score of 2, `reactionMinScore`).
        var instruction: String {
            switch self {
            case .search:
                return """
                あなたは音声アシスタントの頭脳です。最後の発言に、手元の知識だけで正しく答えられるかを判定します。
                - 不足: 実在の店、値段、日程、天気、結果、最近のことなど、今の情報を調べないと答えが不正確になる。前に頼まれた調べものの続きも含む
                - 十分: あいさつ、感想、相談、遊び、計算、時刻、昔から変わらない知識、話し相手自身のこと
                「不足」か「十分」だけを出力してください。
                """
            case .reaction:
                return """
                AIが話している途中で、聞き手が短い声を出しました。その声の種類を判定します。
                - 相槌: AIの話を楽しんで聞いているだけの反応や感想。AIはそのまま話し続けてよい
                - 発言: AIに何かを求めている。質問、指示、話し方への注文、聞き返し、不満、反対、自分の話や予定、自分の好み
                迷ったら「発言」にしてください。
                「相槌」か「発言」だけを出力してください。
                """
            // Gemma 4 E4B: 11 of 12 corrections above 7, one at 0.1; 14 other remarks below -8.
            case .correction:
                return """
                家庭用ロボットが、頼まれたことを始めた、または終えたところです。そのあとの相手の言葉が、その頼みを直すものかを判定します。
                - 訂正: 渡す相手、物、場所、数などを言い直している。違う、間違えた、そっちじゃない、もう一つの方、など。相手や物の名前だけを言い直す短い言葉も入る
                - 別: お礼、感想、相槌、世間話、質問、まったく新しい頼み
                「訂正」か「別」だけを出力してください。
                """
            // Gemma 4 E4B: 17 of 18 new examples right at a limit of 1.5.
            case .careful:
                return """
                家庭用ロボットへの頼みを読み、同じ種類の物がいくつか見つかったときにどうするかを判定します。
                - 任せる: どれを持っていってもよい、1つあれば足りる、または全部が対象。ふつうの頼みはこちら
                - 確かめる: 話している人には決まった1つがある、取り違えると困ると言っている。なのに、どれなのかは言葉から分からない
                「任せる」か「確かめる」だけを出力してください。
                """
            // Gemma 4 E4B: requests for a number 7.2 and above, others 2.9 and below.
            case .howMany:
                return """
                家庭用ロボットへの頼みを読み、物や人の数を答えることが求められているかを判定します。
                - 個数: いくつあるか、何個、何枚、何人かを知りたがっている
                - 用事: 運ぶ、渡す、伝える、場所を教えるなど。「1つ」「2枚とも」のように数が出てきても、数を知りたいのでなければこちら
                「個数」か「用事」だけを出力してください。
                """
            // Gemma 4 E4B: 20 of 20 new examples right at a limit of 2.
            case .all:
                return """
                家庭用ロボットへの頼みの言葉を読み、対象の決まり方を判定します。
                - 全部: ある種類や場所に当てはまる物や人を、残らず対象にする頼み。いくつあるかは言われておらず、探して漏れなく集める必要がある
                - 特定: 名前を挙げた物や人だけ、1つだけ、選んだ物だけが対象。お礼や雑談、質問も特定に入れる
                「全部」か「特定」だけを出力してください。
                """
            // Gemma 4 E4B: 30 of 31 new examples right at a limit of 1, 13 of them about the home.
            case .action:
                return """
                あなたは家にいるロボットの頭脳です。最後の発言に応えるには、ロボットが体を動かす必要があるかを判定します。
                - 行動: 物を持ってくる、運ぶ、渡す、探す、片付ける、家にいる人に伝えに行く、様子を見に行く、この家のどこに何がいくつあるかを見て答えるなど。前に頼まれたことの続きや変更、頼みについてロボットが聞いたことへの答えも含む
                - 会話: あいさつ、お礼、雑談、感想、相談、知識の質問、調べもの、話し方への注文、過去や予定の話など、話すだけで応えられる
                「行動」か「会話」だけを出力してください。
                """
            }
        }

        var yes: String {
            switch self {
            case .search: "不足"
            case .reaction: "相槌"
            case .action: "行動"
            case .all: "全部"
            case .careful: "確かめる"
            case .correction: "訂正"
            case .howMany: "個数"
            }
        }

        var no: String {
            switch self {
            case .search: "十分"
            case .reaction: "発言"
            case .action: "会話"
            case .all: "特定"
            case .careful: "任せる"
            case .correction: "別"
            case .howMany: "用事"
            }
        }
    }

    static let searchMinScore: Float = 1
    /// After the AI offered to look something up: a yes scored 0.8 to 1.6, a no below -0.5.
    static let acceptedOfferMinScore: Float = 0.2

    static func searchPrompt(text: String, history: [(user: String, assistant: String)]) -> String {
        let lines = history.map { "相手: \($0.user.prefix(120))\nあなた: \($0.assistant.suffix(120))" }
        return (lines + ["相手: \(text.prefix(300))"]).joined(separator: "\n") + "\n\n判定:"
    }

    static let actionMinScore: Float = 1
    /// Above: the user corrects what the robot has just done. Down to the negative of it: better ask.
    static let correctionMinScore: Float = 4

    static func correctionPrompt(text: String, request: String, did: String) -> String {
        "頼み: \(request)\nロボットがしたこと: \(did)\n相手の言葉: \(text)\n\n判定:"
    }
    static let allMinScore: Float = 2
    static let carefulMinScore: Float = 1.5
    static let howManyMinScore: Float = 5

    static func requestPrompt(request: String, conversation: [(user: String, assistant: String)]) -> String {
        conversation.map { "ユーザー: \($0.user)\nロボット: \($0.assistant)\n" }.joined() + "ユーザー: \(request)\n\n判定:"
    }

    static func reactionPrompt(text: String, aiText: String) -> String {
        "AIの話: 「\(aiText.suffix(60))」\n聞き手の声: 「\(text)」\n\n判定:"
    }

    private static let tokensPerSequence = 1024
    private let handle: LlamaModelHandle
    private let vocabulary: OpaquePointer
    private let format: @Sendable (_ system: String, _ user: String) -> String
    private let queue = DispatchQueue(label: "llm.judge", qos: .userInitiated)
    // Everything below is used on `queue` only.
    private var context: OpaquePointer?
    private var creationFailed = false
    private var cached: [Question: [llama_token]] = [:]

    init(handle: LlamaModelHandle, format: @escaping @Sendable (String, String) -> String) {
        self.handle = handle
        self.vocabulary = llama_model_get_vocab(handle.model)
        self.format = format
    }

    deinit {
        if let context { llama_free(context) }
    }

    /// Creates the context and caches both instructions, so the first real question is fast.
    func prepare() {
        queue.async { [self] in
            for question in Question.allCases { _ = evaluate(question, prompt: "") }
        }
    }

    /// Log-odds of "yes" over "no"; nil when it cannot tell in time.
    func score(_ question: Question, prompt: String, timeoutMs: Int) async -> Float? {
        await withCheckedContinuation { continuation in
            let once = ResumeOnce(continuation)
            queue.async { [self] in
                // Nobody waits for the answer any more: do not hold up the next question.
                if once.isDone { return }
                once.resume(evaluate(question, prompt: prompt))
            }
            DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + .milliseconds(timeoutMs)) {
                once.resume(nil)
            }
        }
    }

    private final class ResumeOnce: @unchecked Sendable {
        private let lock = NSLock()
        private var continuation: CheckedContinuation<Float?, Never>?

        init(_ continuation: CheckedContinuation<Float?, Never>) { self.continuation = continuation }

        var isDone: Bool { lock.withLock { continuation == nil } }

        func resume(_ value: Float?) {
            let waiting = lock.withLock { () -> CheckedContinuation<Float?, Never>? in
                defer { continuation = nil }
                return continuation
            }
            waiting?.resume(returning: value)
        }
    }

    private func evaluate(_ question: Question, prompt: String) -> Float? {
        guard let context = context ?? makeContext(),
              let yes = tokenize(question.yes, special: false).first,
              let no = tokenize(question.no, special: false).first, yes != no else { return nil }
        let tokens = tokenize(format(question.instruction, prompt), special: true)
        guard !tokens.isEmpty, tokens.count < Self.tokensPerSequence else { return nil }

        let memory = llama_get_memory(context)
        let sequence = question.rawValue
        let previous = cached[question] ?? []
        var reused = 0
        // The last token is always decoded again: its logits are the answer.
        while reused < min(previous.count, tokens.count - 1), previous[reused] == tokens[reused] { reused += 1 }
        // A sliding-window cache may have dropped the start.
        if reused > 0, llama_memory_seq_pos_min(memory, sequence) > 0
            || !llama_memory_seq_rm(memory, sequence, llama_pos(reused), -1) { reused = 0 }
        if reused == 0 { _ = llama_memory_seq_rm(memory, sequence, -1, -1) }
        cached[question] = nil

        let batchSize = 256
        var batch = llama_batch_init(Int32(batchSize), 0, 1)
        defer { llama_batch_free(batch) }
        var start = reused
        while start < tokens.count {
            let count = min(batchSize, tokens.count - start)
            for i in 0..<count {
                batch.token[i] = tokens[start + i]
                batch.pos[i] = llama_pos(start + i)
                batch.n_seq_id[i] = 1
                batch.seq_id[i]?[0] = sequence
                batch.logits[i] = start + i == tokens.count - 1 ? 1 : 0
            }
            batch.n_tokens = Int32(count)
            guard llama_decode(context, batch) == 0 else {
                _ = llama_memory_seq_rm(memory, sequence, -1, -1)
                return nil
            }
            start += count
        }
        cached[question] = tokens
        guard let logits = llama_get_logits_ith(context, -1) else { return nil }
        return logits[Int(yes)] - logits[Int(no)]
    }

    private func makeContext() -> OpaquePointer? {
        guard !creationFailed else { return nil }
        #if os(iOS)
        let available = Int64(os_proc_available_memory())
        // Not remembered as a failure: memory may be free again later.
        if available > 0, available < 500 * 1_048_576 { return nil }
        #endif
        var options = llama_context_default_params()
        options.n_ctx = UInt32(Self.tokensPerSequence * Question.allCases.count)
        options.n_seq_max = UInt32(Question.allCases.count)
        options.n_batch = 256
        options.n_ubatch = 256
        options.n_threads = 2
        options.n_threads_batch = 2
        options.flash_attn_type = LLAMA_FLASH_ATTN_TYPE_ENABLED
        options.no_perf = true
        context = llama_init_from_model(handle.model, options)
        creationFailed = context == nil
        return context
    }

    private func tokenize(_ text: String, special: Bool) -> [llama_token] {
        let bytes = Int32(text.utf8.count)
        var tokens = [llama_token](repeating: 0, count: Int(bytes) + 16)
        let count = llama_tokenize(vocabulary, text, bytes, &tokens, Int32(tokens.count), special, special)
        return count > 0 ? Array(tokens.prefix(Int(count))) : []
    }
}

/// Lets the app ask the judge without waiting for the `LocalLanguageModel` actor, which is busy during a reply.
final class LLMJudgeBox: @unchecked Sendable {
    private let lock = NSLock()
    private var judge: LLMJudge?
    private var entries: [String] = []

    var log: [String] { lock.withLock { entries } }

    func set(_ judge: LLMJudge?) { lock.withLock { self.judge = judge } }

    func prepare() { lock.withLock { judge }?.prepare() }

    func score(_ question: LLMJudge.Question, prompt: String, label: String, timeoutMs: Int) async -> Float? {
        guard let judge = lock.withLock({ judge }) else { return nil }
        let start = ProcessInfo.processInfo.systemUptime
        let score = await judge.score(question, prompt: prompt, timeoutMs: timeoutMs)
        let elapsed = (ProcessInfo.processInfo.systemUptime - start) * 1000
        let value = score.map { String(format: "%+.1f", $0) } ?? "none"
        lock.withLock {
            entries.append("\(question) \(value) \(Int(elapsed))ms \"\(label.prefix(40))\"")
            if entries.count > 30 { entries.removeFirst() }
        }
        return score
    }
}
