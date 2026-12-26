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
}
