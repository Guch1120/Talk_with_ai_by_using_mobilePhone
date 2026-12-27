// The app's own planner on Linux with a llama-server (started with --lora) on PORT: one JSON request per line in, one result per line out, for phone.py.
//   docker run --rm -v $PWD:/r:ro -v OUT:/o swift:6.2 bash -c 'mkdir /b && cp /r/App/RobotPlanner.swift /r/App/RobotChecker.swift /r/App/RobotHomeSimulator.swift /b/ &&
//     sed "s/^import llama//" /r/App/LLMJudge.swift | sed -n "/enum Question/,/^    private static let tokensPerSequence/p" > /tmp/j && (echo "import Foundation"; echo "enum LLMJudge {"; sed "\$d" /tmp/j; echo "}") > /b/LLMJudge.swift &&
//     cp /r/robot_sim/planner_test.swift /b/main.swift && cd /b && swiftc -swift-version 5 -static-stdlib -o /o/planner_test *.swift'
import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
let port = CommandLine.arguments[1]
@Sendable func ask(_ body: [String: Any]) async throws -> [String: Any] {
    var r = URLRequest(url: URL(string: "http://127.0.0.1:\(port)/v1/chat/completions")!); r.httpMethod = "POST"; r.timeoutInterval = 300
    r.httpBody = try JSONSerialization.data(withJSONObject: body.merging(["chat_template_kwargs": ["enable_thinking": false]]) { a, _ in a })
    return try JSONSerialization.jsonObject(with: await URLSession.shared.data(for: r).0) as! [String: Any]
}
func brain(_ seed: Int) -> RobotPlanner.Think {
    func plan(_ scale: Double) -> RobotPlanner.Think.Ask {
        { system, user, grammar in
            let j = try await ask(["messages": [["role": "system", "content": system], ["role": "user", "content": user]], "temperature": scale > 0 ? 0.3 : 0, "seed": seed, "max_tokens": 320, "grammar": grammar, "lora": [["id": 0, "scale": scale]]])
            guard let c = (j["choices"] as? [[String: Any]])?.first, let use = j["usage"] as? [String: Any] else { fatalError("\(j)\n\(grammar)") }
            let t = j["timings"] as? [String: Any] ?? [:]
            return RobotPlanner.Thought(text: (c["message"] as! [String: Any])["content"] as! String, promptTokens: use["prompt_tokens"] as! Int, outputTokens: use["completion_tokens"] as! Int, promptMs: (t["prompt_ms"] as? NSNumber)?.doubleValue ?? 0, generateMs: (t["predicted_ms"] as? NSNumber)?.doubleValue ?? 0)
        }
    }
    func judge(_ q: LLMJudge.Question, _ limit: Float) -> RobotPlanner.Think.Judge {
        { request, conversation in
            guard let j = try? await ask(["messages": [["role": "system", "content": q.instruction], ["role": "user", "content": LLMJudge.requestPrompt(request: request, conversation: conversation)]], "temperature": 0, "max_tokens": 1, "logprobs": true, "top_logprobs": 20, "lora": [["id": 0, "scale": 0.0]]]),
                  let c = (j["choices"] as? [[String: Any]])?.first, let first = ((c["logprobs"] as! [String: Any])["content"] as! [[String: Any]]).first else { return false }
            var yes = -25.0, no = -25.0
            for x in (first["top_logprobs"] as! [[String: Any]]).reversed() {
                let token = (x["token"] as! String).trimmingCharacters(in: .whitespaces), p = (x["logprob"] as! NSNumber).doubleValue
                if token.isEmpty { continue }
                if q.yes.hasPrefix(token) { yes = p }
                if q.no.hasPrefix(token) { no = p }
            }
            return yes - no > Double(limit)
        }
    }
    return RobotPlanner.Think(plan: plan(1), read: plan(0), wantsAll: judge(.all, LLMJudge.allMinScore), isCareful: judge(.careful, LLMJudge.carefulMinScore), asksHowMany: judge(.howMany, LLMJudge.howManyMinScore))
}
var lines: [String] = []; while let x = readLine() { if !x.isEmpty { lines.append(x) } }
let results = try await withThrowingTaskGroup(of: (Int, Data).self) { group in
    var next = 0, out = [Data](repeating: Data(), count: lines.count)
    func add() {
        guard next < lines.count else { return }
        let i = next, line = lines[i]; next += 1
        group.addTask {
            let json = try JSONSerialization.jsonObject(with: Data(line.utf8)) as! [String: Any]
            return (i, try JSONSerialization.data(withJSONObject: try await RobotRunJSON.run(json, think: brain(json["seed"] as? Int ?? 0))))
        }
    }
    for _ in 0..<8 { add() }
    for try await (i, data) in group { out[i] = data; add() }
    return out
}
for x in results { print(String(decoding: x, as: UTF8.self)) }
