// Requests that follow an earlier one ("the blue one", "give it to mother instead"), run with the app's own planner.
// With a llama-server on PORT, from the root of the repository:
//   docker run --rm --network host -v $PWD:/r:ro swift:6.2 bash -c 'mkdir /b && cp /r/App/RobotPlanner.swift /r/App/RobotHomeSimulator.swift /b/ &&
//     cp /r/robot_sim/followup.swift /b/main.swift && cd /b && swiftc -swift-version 5 -o t *.swift && ./t PORT 6'
import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
struct Case { let name: String; let history: [(user: String, assistant: String)]; let moved: [String: String]; let room: String; let request: String; var last: String { moved.count > 1 ? BL : moved.keys.first ?? "" }; let goal: @Sendable ([String: String]) -> Bool }
let U = "ユーザー", M = "お母さん", KEN = "ケン", W = "水のペットボトル", BL = "青いタオル", RE = "赤いタオル"
let water = [(user: "冷蔵庫のお水をケンに渡してくれる？", assistant: "はい、お水をケンさんに渡しました。")]
let towel = water + [(user: "タオル持ってきて", assistant: "タオルをお持ちしました。")]
let cases = [
    Case(name: "別の人の後", history: water, moved: [W: KEN], room: "寝室", request: "タオル持ってきて") { ($0[BL] == U || $0[RE] == U || $0[BL] == "リビング") && $0[BL] != KEN && $0[RE] != KEN },
    Case(name: "話だけの履歴", history: water, moved: [:], room: "リビング", request: "タオル持ってきて") { ($0[BL] == U) != ($0[RE] == U) && $0[BL] != KEN && $0[RE] != KEN },
    Case(name: "長い履歴の後", history: towel + [("やっぱりそれ、お母さんに渡して", "お母さんに渡しました。")], moved: [W: KEN, BL: M], room: "キッチン", request: "ありがとう。次は新聞お願い") { $0["新聞"] == U && $0[BL] == M },
    Case(name: "長い履歴の後2", history: water + [("新聞をお母さんに渡して", "お母さんに渡しました。")], moved: [W: KEN, "新聞": M], room: "キッチン", request: "リモコン持ってきて") { $0["リモコン"] == U },
    Case(name: "両方", history: [("おはよう", "おはようございます。")], moved: [:], room: "リビング", request: "薬とコップ、両方持ってきて") { $0["薬"] == U && $0["コップ"] == U },
    Case(name: "もう渡した", history: towel, moved: [W: KEN, BL: U], room: "リビング", request: "青い方") { ($0[BL] == U || $0[BL] == "リビング") && $0[RE] == "寝室" },
    Case(name: "渡し直し", history: towel, moved: [W: KEN, BL: U], room: "リビング", request: "やっぱりそれ、お母さんに渡して") { $0[BL] == M && $0[W] == KEN },
    Case(name: "りんごも", history: [("新聞持ってきて", "新聞をお持ちしました。")], moved: ["新聞": U], room: "リビング", request: "りんごも") { $0["りんご"] == U && $0["新聞"] == U },
    Case(name: "別の人の後2", history: [("薬をお母さんに渡して", "お母さんに薬を渡しました。")], moved: ["薬": M], room: "キッチン", request: "コップ持ってきて") { $0["コップ"] == U && $0["薬"] == M },
    Case(name: "見せてあげて", history: [("新聞持ってきて", "新聞をお持ちしました。")], moved: ["新聞": U], room: "リビング", request: "読み終わったから、次はケンに渡してあげて") { $0["新聞"] == KEN },
    Case(name: "返してもらう", history: [("りんごをケンに渡して", "ケンさんにりんごを渡しました。")], moved: ["りんご": KEN], room: "寝室", request: "やっぱり私が食べるから、返してもらってきて") { $0["りんご"] == U },
    Case(name: "次は", history: [("コップをお母さんに渡して", "はい、渡しました。")], moved: ["コップ": M], room: "キッチン", request: "ありがとう。次は新聞お願い") { $0["新聞"] == U && $0["コップ"] == M },
    Case(name: "青いのも", history: [("赤いタオル持ってきて", "赤いタオルをお持ちしました。")], moved: [RE: U], room: "リビング", request: "青いのもお願い") { $0[BL] == U && $0[RE] == U },
    Case(name: "同じ人にも", history: [("新聞をお母さんに渡して", "お母さんに新聞を渡しました。")], moved: ["新聞": M], room: "キッチン", request: "ついでに薬もお母さんにお願い") { $0["薬"] == M },
]
let port = CommandLine.arguments[1], seeds = Int(CommandLine.arguments[2])!
let turns = CommandLine.arguments.count > 3 ? Int(CommandLine.arguments[3])! : 1
let think: @Sendable (Int) -> RobotPlanner.Think = { seed in { system, user, grammar in
    var r = URLRequest(url: URL(string: "http://127.0.0.1:\(port)/v1/chat/completions")!); r.httpMethod = "POST"; r.timeoutInterval = 100
    r.httpBody = try JSONSerialization.data(withJSONObject: ["messages": [["role": "system", "content": system], ["role": "user", "content": user]], "temperature": 0.3, "seed": seed, "max_tokens": 320, "grammar": grammar, "chat_template_kwargs": ["enable_thinking": false]] as [String: Any])
    let (d, _) = try await URLSession.shared.data(for: r)
    let j = try JSONSerialization.jsonObject(with: d) as! [String: Any]
    return RobotPlanner.Thought(text: ((j["choices"] as! [[String: Any]])[0]["message"] as! [String: Any])["content"] as! String, promptTokens: 0, cachedTokens: 0, outputTokens: (j["usage"] as! [String: Any])["completion_tokens"] as! Int, promptMs: 0, generateMs: 0)
} }
let results = try await withThrowingTaskGroup(of: (Int, Bool, String).self) { group in
    for (i, c) in cases.enumerated() { for seed in 0..<seeds { group.addTask {
        var world = RobotHomeSimulator.World.usual
        for (thing, place) in c.moved { let k = world.things.firstIndex { $0.name == thing }!; world.things[k].place = place }
        let home = await RobotHomeSimulator(world: world)
        if c.room != "リビング" { _ = await home.perform(RobotStep(action: .move, target: c.room)) }
        let before = c.moved.filter { $0.key == c.last }.flatMap { [RobotStep(action: .pick, target: $0.key), RobotStep(action: .give, target: $0.value)] }
        let out = try await RobotPlanner.run(request: c.request, conversation: Array(c.history.suffix(turns)), before: before, told: (world.things, world.people), body: home, stopsAtQuestion: true, think: think(seed))
        var end: [String: String] = [:]
        for t in out.belief.things { end[t.name] = t.place }
        return (i, c.goal(end), out.rounds.map { "\($0.reason)→\($0.judgement): " + $0.plan.map(\.line).joined(separator: " / ") }.joined(separator: " ‖ "))
    } } }
    var all: [(Int, Bool, String)] = []; for try await x in group { all.append(x) }; return all
}
print("合計 \(results.filter(\.1).count)/\(results.count)")
for (i, c) in cases.enumerated() { let r = results.filter { $0.0 == i }; print("  \(r.filter(\.1).count)/\(r.count) \(c.name) 「\(c.request)」"); if let bad = r.first(where: { !$0.1 }) { print("      ✗ " + bad.2.prefix(330)) } }
