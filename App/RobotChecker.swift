import Foundation

/// Looks over a request for "all of" something before the robot stops: small models believe too early that they are done.
///
/// The model only says what the request means, as a place for every known thing, without seeing what the robot did.
/// Comparing that with the home is the program's job. Tuned in `robot_sim/check.py`; keep both the same.
enum RobotChecker {
    static let instructions = """
    あなたは家庭用ロボットへの頼みを読み、頼みが果たされたとき、家のそれぞれの物がどこにあるはずかを答える係です。
    すべての物について、動かす必要があれば行き先（部屋か人）を、頼みに関係なければ「そのまま」と答えます。
    - 「持ってきて」「ちょうだい」の行き先はユーザー。人に渡す物の行き先はその人
    - 「1つだけ」「軽い方」など選ぶ頼みでは、選ばれる物だけに行き先を書き、残りは「そのまま」
    - 「〜なら…、違えば…」では、今の家に合う方だけを考える
    - 触るなと言われた物、重くて持てない物（3kgまで）は「そのまま」
    - 見る、伝える、聞く、返事をするだけの頼みや、家にない物の頼みでは、全部「そのまま」
    最後に、頼みを漏れなく果たすには家中を見て回る必要があるか（「全部」「みんな」など）を答えます。

    例（別の家）: 皿は台所、鍵は廊下、傘は廊下。頼み「廊下のもん、全部書斎に置いといて」
    意味: 廊下にある物を残らず書斎へ
    皿: そのまま
    鍵: 書斎
    傘: 書斎
    家中を見る: いいえ
    例: 頼み「傘どこにあるか教えて」
    意味: 傘の場所を答えるだけ
    皿: そのまま
    鍵: そのまま
    傘: そのまま
    家中を見る: いいえ
    """

    private static let stays = "そのまま"

    static func prompt(request: String, conversation: [(user: String, assistant: String)], belief: RobotBelief, body: RobotBody) -> String {
        let past = conversation.isEmpty ? "" : "これまでの会話:\n" + conversation.map { "ユーザー: \($0.user)\nロボット: \($0.assistant)" }.joined(separator: "\n") + "\n\n"
        let things = belief.things.map { thing in
            "- \(thing.name): \(belief.first[thing.name] ?? thing.place)" + (body.weight(of: thing.name).map { "（\($0 == $0.rounded() ? String(Int($0)) : String($0))kg）" } ?? "")
        }
        let people = body.people.compactMap { person in belief.people[person].map { "- \(person)は\($0)にいる" } }
        return "\(past)今の家:\n\((things + people).joined(separator: "\n"))\n\n頼み: \(request)"
    }

    /// Every known thing gets an answer, so that none is forgotten.
    static func grammar(belief: RobotBelief, body: RobotBody) -> String {
        let lines = belief.things.map { "\"\($0.name): \" at \"\\n\"" }.joined(separator: " ")
        let places = (body.rooms + body.people).map { "\"\($0)\"" }.joined(separator: " | ")
        return "root ::= \"意味: \" [^\\n]{2,60} \"\\n\" \(lines) \"家中を見る: \" (\"はい\" | \"いいえ\")\nat ::= \"\(stays)\" | \(places)"
    }

    /// Where things belong that the request moves.
    static func goals(_ text: String, belief: RobotBelief) -> [(thing: String, place: String)] {
        text.split(separator: "\n").dropFirst().compactMap { line in
            let parts = line.components(separatedBy: ": ")
            guard parts.count == 2, parts[1] != stays, let start = belief.first[parts[0]], start != parts[1] else { return nil }
            return (parts[0], parts[1])
        }
    }

    /// With a person counts as in their room, and the other way round.
    static func missing(_ goals: [(thing: String, place: String)], belief: RobotBelief, body: RobotBody) -> [(thing: String, place: String)] {
        func room(_ place: String?) -> String? { place.map { belief.people[$0] ?? $0 } }
        return goals.filter { (body.weight(of: $0.thing) ?? 0) <= 3 && belief.place(of: $0.thing) != $0.place && room(belief.place(of: $0.thing)) != room($0.place) }
    }

    typealias Goal = (thing: String, place: String)

    /// The same question asked another way: only the things that must move are named. Works in a home nobody has described, too.
    static let needInstructions = """
    あなたは家庭用ロボットへの頼みを読み、頼みを果たすには、家にある物のうちどれを、最後にどこへ（誰へ）運べばよいかを答える係です。
    - 言葉に出た物をそのまま写さず、相手が何をしたいのかを考えて、それに要る物を選ぶ
    - 「持ってきて」「ちょうだい」の行き先はユーザー。人に渡す物の行き先はその人
    - 運ぶ物が2つ以上あれば、全部を1行ずつ書く
    - 触るなと言われた物、重くて持てない物（3kgまで）は書かない
    - 話す、聞く、教える、返事をするだけなら「なし」

    例（別の家）: 頼み「窓がくもってるから、あれ貸して」
    意味: 窓をふく物がほしい
    運ぶ物:
    雑巾 → ユーザー
    例: 頼み「傘どこにあるか教えて」
    意味: 傘の場所を答えるだけ
    運ぶ物:
    なし
    """

    static func needs(
        _ read: RobotPlanner.Think.Ask, _ request: String, _ conversation: [(user: String, assistant: String)], _ belief: RobotBelief, _ body: RobotBody
    ) async throws -> [Goal] {
        let past = conversation.isEmpty ? "" : "これまでの会話:\n" + conversation.map { "ユーザー: \($0.user)\nロボット: \($0.assistant)" }.joined(separator: "\n") + "\n\n"
        let things = belief.things.map { thing in
            "- \(thing.name): \(thing.place)" + (body.weight(of: thing.name).map { "（\($0 == $0.rounded() ? String(Int($0)) : String($0))kg）" } ?? "")
        }
        let people = body.people.compactMap { person in belief.people[person].map { "- \(person)は\($0)にいる" } }
        let isUnknown = !belief.wasTold && !belief.unseenRooms(body.rooms).isEmpty
        func any(_ words: [String]) -> String { "(" + words.map { "\"\($0)\"" }.joined(separator: " | ") + ")" }
        let names = (belief.things.isEmpty ? [] : [any(belief.things.map(\.name))]) + (isUnknown || belief.things.isEmpty ? ["[^\\n →]{1,12}"] : [])
        let answer = try await read(
            needInstructions,
            "\(past)今の家:\n\(things.joined(separator: "\n"))\n\(people.joined(separator: "\n"))" + (isUnknown ? "\n（まだ見ていない部屋がある。家にありそうな物の名前で答えてよい）" : "") + "\n\n頼み: \(request)",
            """
            root ::= "意味: " [^\\n]{2,50} "\\n運ぶ物:\\n" ("なし" | one ("\\n" one){0,5})
            one ::= thing " → " \(any(body.rooms + body.people))
            thing ::= \(names.joined(separator: " | "))
            """
        )
        return answer.text.split(separator: "\n").compactMap { line in
            let parts = line.components(separatedBy: " → ")
            return parts.count == 2 ? (parts[0], parts[1]) : nil
        }
    }

    /// Rooms only: to a person or to their room is the same here.
    static func places(_ goals: [Goal], belief: RobotBelief, body: RobotBody) -> [String: String] {
        let last = Dictionary(goals.map { ($0.thing, $0.place) }, uniquingKeysWith: { $1 })
        return last.filter { belief.place(of: $0.key) != $0.value && (body.weight(of: $0.key) ?? 0) <= 3 }.mapValues { belief.people[$0] ?? $0 }
    }

    /// Where the plan would leave the things it carries.
    static func ends(_ plan: [RobotStep], belief: RobotBelief, body: RobotBody) -> [Goal] {
        var hand: String?, out: [Goal] = []
        for step in plan {
            switch step.action {
            case .pick: hand = belief.find(step.target, rooms: body.rooms).thing ?? step.target
            case .give, .put:
                if let thing = hand { out.append((thing, step.target)) }
                hand = nil
            default: break
            }
        }
        return out
    }

    /// What both readings say if they agree and the plan does something else. Neither has seen the plan. The second is only asked for when the first differs.
    static func doubt(
        _ read: RobotPlanner.Think.Ask, _ request: String, _ conversation: [(user: String, assistant: String)], _ belief: RobotBelief, _ body: RobotBody,
        plan: [RobotStep]
    ) async throws -> [Goal]? {
        // The readings do not know showing and call it bringing: what the plan shows to that person is no difference.
        var hand: String?, shown: [Goal] = []
        for step in plan {
            if step.action == .pick { hand = belief.find(step.target, rooms: body.rooms).thing ?? step.target }
            if step.action == .show, let hand { shown.append((hand, step.target)) }
        }
        let needed = try await needs(read, request, conversation, belief, body).filter { need in !shown.contains { $0 == need } }
        let wanted = places(needed, belief: belief, body: body)
        guard !wanted.isEmpty, wanted != places(ends(plan, belief: belief, body: body), belief: belief, body: body) else { return nil }
        let answer = try await read(instructions, prompt(request: request, conversation: conversation, belief: belief, body: body), grammar(belief: belief, body: body))
        guard wanted == places(goals(answer.text, belief: belief), belief: belief, body: body) else { return nil }
        return needed.filter { wanted[$0.thing] != nil }
    }
}
