import Foundation

/// One thing the robot can do. `move` is for exploring: the other actions walk to where they happen by themselves.
struct RobotStep: Sendable, Equatable {
    enum Action: String, Sendable { case move, open, close, pick, put, give, say, ask, show }

    var action: Action
    var target = ""
    var text = ""
    /// Added by the robot (walking, opening the fridge), not written by the model.
    var isAutomatic = false

    var line: String {
        [action.rawValue, action == .ask ? "" : target, text].filter { !$0.isEmpty }.joined(separator: " ")
    }
}

/// What the robot sees where it stands.
struct RobotObservation: Sendable {
    var room: String
    var holding: String?
    var things: [String]
    var people: [String]
    var fridgeOpen: Bool
    /// nil while the inside cannot be seen.
    var fridgeContents: [String]?
}

/// The body: a real robot or `RobotHomeSimulator`.
protocol RobotBody: AnyObject, Sendable {
    var rooms: [String] { get }
    var people: [String] { get }
    var user: String { get }
    var fridge: String { get }
    var fridgeRoom: String { get }
    func observe() async -> RobotObservation
    /// Returns why it failed, nil when it worked.
    func perform(_ step: RobotStep) async -> String?
    /// The user's answer to a question.
    func answer(to question: String) async -> String
    func weight(of thing: String) -> Double?
}

/// What the robot was told and what it has seen. Seeing always wins, so wrong first information disappears from the
/// prompt: small models keep trusting it otherwise, whatever the instructions say.
struct RobotBelief: Sendable {
    private(set) var things: [(name: String, place: String)] = []
    private(set) var people: [String: String] = [:]
    private(set) var missing: [(name: String, place: String)] = []
    private(set) var seenRooms: Set<String> = []
    private(set) var seenFridge = false
    private(set) var closedRooms: [String: Int] = [:]
    private(set) var holding: String?
    private(set) var fridgeOpen = false
    private(set) var room = ""
    /// Where things were when the robot first knew of them.
    private(set) var first: [String: String] = [:]
    let wasTold: Bool
    /// The user wants to know how many there are. The program counts: the model miscounts from four on.
    var counts = false
    /// In someone's hands since an earlier request: the robot may take these back.
    private(set) var held: Set<String> = []

    init(things: [(name: String, place: String)]?, people: [String: String]?, everyone: [String] = []) {
        held = Set((things ?? []).filter { everyone.contains($0.place) }.map(\.name))
        wasTold = things != nil
        self.things = things ?? []
        first = Dictionary(self.things.map { ($0.name, $0.place) }, uniquingKeysWith: { a, _ in a })
        self.people = people ?? [:]
    }

    /// Things whose names end alike: 赤いタオル and 青いタオル are two タオル.
    private var kinds: [(word: String, names: [String])] {
        var out: [(word: String, names: [String])] = []
        for a in things.map(\.name) {
            for b in things.map(\.name) where a != b {
                let common = String(zip(a.reversed(), b.reversed()).prefix { $0 == $1 }.map(\.0).reversed())
                guard common.count >= 2 else { continue }
                let word = String(common.drop { "いなの".contains($0) })
                if let i = out.firstIndex(where: { $0.word == word }) { out[i].names += [a, b].filter { !out[i].names.contains($0) } } else { out.append((word, [a, b])) }
            }
        }
        return out.map { ($0.word, $0.names.sorted()) }
    }

    func place(of thing: String) -> String? { things.first { $0.name == thing }?.place }

    private mutating func set(_ thing: String, _ place: String) {
        if let i = things.firstIndex(where: { $0.name == thing }) { things[i].place = place } else { things.append((thing, place)) }
        if first[thing] == nil { first[thing] = place }
        missing.removeAll { $0.name == thing }
        held.remove(thing)
    }

    mutating func gave(_ thing: String, to person: String) { set(thing, person) }

    mutating func noteClosed(_ room: String) { closedRooms[room, default: 0] += 1 }

    /// Returns whether something new came to light.
    @discardableResult
    mutating func update(_ seen: RobotObservation, fridge: String, fridgeRoom: String) -> Bool {
        let before = snapshot
        room = seen.room
        holding = seen.holding
        fridgeOpen = seen.fridgeOpen
        seenRooms.insert(room)
        func lose(from place: String, visible: [String]) {
            for (name, _) in things.filter({ $0.place == place && !visible.contains($0.name) && $0.name != seen.holding }) {
                things.removeAll { $0.name == name }
                missing.removeAll { $0.name == name }
                missing.append((name, place))
            }
        }
        lose(from: room, visible: seen.things)
        for thing in seen.things { set(thing, room) }
        if room == fridgeRoom, let inside = seen.fridgeContents {
            seenFridge = true
            lose(from: fridge, visible: inside)
            for thing in inside { set(thing, fridge) }
        }
        if let held = seen.holding { set(held, Self.hand) }
        for (person, place) in people where place == room && !seen.people.contains(person) { people[person] = nil }
        for person in seen.people { people[person] = room }
        return before != snapshot
    }

    static let hand = "手", nowhere = "は家のどこにも見当たらない"

    private var snapshot: [String] {
        things.map { "\($0.name)@\($0.place)" }.sorted() + people.map { "\($0.key)@\($0.value)" }.sorted()
            + (wasTold ? [] : seenRooms.sorted())
    }

    /// Rooms still worth a visit.
    func unseenRooms(_ rooms: [String]) -> [String] {
        rooms.filter { !seenRooms.contains($0) && closedRooms[$0, default: 0] < 2 }
    }

    func isShutOut(_ error: String?, times: Int) -> Bool {
        // Seen everywhere and not there: the model would bring something else instead.
        times >= 2 && wasTold && missing.isEmpty && error?.contains("中に入れない") == true || error?.hasSuffix(Self.nowhere) == true
    }

    func describe(_ body: RobotBody) -> String {
        func label(_ thing: String) -> String {
            body.weight(of: thing).map { "\(thing)(\($0 == $0.rounded() ? String(Int($0)) : String($0))kg)" } ?? thing
        }
        func list(_ names: [String], none: String) -> String { names.isEmpty ? none : names.joined(separator: "、") }
        var out = ["- ロボットは\(room)にいる。" + (holding.map { "手に\($0)を持っている" } ?? "何も持っていない")]
        for place in body.rooms {
            if let count = closedRooms[place] { out.append("- \(place): ドアが開かず入れない（\(count)回試した）") }
            if !seenRooms.contains(place), !wasTold {
                out.append("- \(place): まだ見ていない")
                continue
            }
            let here = body.people.filter { people[$0] == place }
            let stuff = things.filter { $0.place == place }.map { label($0.name) }
            out.append("- \(place)（\(seenRooms.contains(place) ? "見た" : "聞いた話")）: 人は\(list(here, none: "いない"))。物は\(list(stuff, none: "ない"))" + (counts && !stuff.isEmpty ? "（\(stuff.count)個）" : ""))
        }
        let inside = things.filter { $0.place == body.fridge }.map { label($0.name) }
        out.append("- \(body.fridge)は\(body.fridgeRoom)にあり、\(fridgeOpen ? "開いている" : "閉まっている")。中身: \(list(inside, none: seenFridge ? "空" : "まだ見ていない"))"
            + (counts && !inside.isEmpty ? "（\(inside.count)個。\(body.fridgeRoom)の物と合わせて\(inside.count + things.filter { $0.place == body.fridgeRoom }.count)個）" : ""))
        let left = !unseenRooms(body.rooms).isEmpty
        if counts {
            let isPartial = !wasTold && left
            out += kinds.map { "- \($0.word)は\(isPartial ? "今まで見た中で" : "全部で")\($0.names.count)個（\($0.names.joined(separator: "、"))）" }
            if !isPartial { out.append("- 家の物は、\(body.fridge)の中も入れて全部で\(things.filter { !body.people.contains($0.place) }.count)個") }
        }
        if !left { out.append("- 行ける部屋は全部見た。ここに書いていない物や人は、探しても見つからない") }
        out += things.filter { body.people.contains($0.place) }.map { held.contains($0.name) ? "- \($0.name)は\($0.place)に渡してある。ほかの人に渡すなら、先に pick \($0.name) で受け取る" : "- \($0.name)は\($0.place)に渡し終えた" }
        out += missing.map { "- \($0.name)は\($0.place)に無かった。" + (left ? "今どこにあるかは不明" : "行ける部屋は全部見たが、どこにも無かった") }
        out += body.people.filter { people[$0] == nil }.map { "- \($0)は" + (left ? "今どこにいるか不明" : "家のどこにも見当たらない") }
        return out.joined(separator: "\n")
    }

    /// The things that the user's word fits just as well, if there are several: "タオル" fits both towels.
    func alike(_ name: String, request: String, body: RobotBody) -> (things: [String], word: String)? {
        guard let thing = find(name, rooms: body.rooms).thing else { return nil }
        let letters = Array(thing)
        var parts: [String] = []
        for i in letters.indices { for j in i..<letters.count { parts.append(String(letters[i...j])) } }
        parts = parts.filter { request.contains($0) }.sorted { $0.count > $1.count }
        var out = [thing], word = ""
        for other in things.map(\.name) where other != thing {
            guard let common = parts.first(where: { other.contains($0) }), common.count >= 2 || common == thing else { continue }
            // The request has the whole name of only this one.
            if request.contains(thing), !other.contains(thing) { continue }
            // "赤" is enough for the red towel, unless the word that belongs to the other one was said as well.
            func ownSign(_ a: String, _ b: String) -> Bool { a.unicodeScalars.contains { $0.value > 0x30FF && !b.unicodeScalars.contains($0) && request.unicodeScalars.contains($0) } }
            if ownSign(thing, other), !ownSign(other, thing) { continue }
            out.append(other)
            word = common
        }
        return out.count > 1 ? (out, word) : nil
    }

    /// The thing the model means: "水" is the 水のペットボトル if nothing else fits.
    func find(_ name: String, rooms: [String]) -> (thing: String?, problem: String?) {
        let known = things.map(\.name)
        if known.contains(name) { return (name, nil) }
        if people[name] != nil { return (nil, "\(name)は人なので、手に取れない") }
        let short = name.hasPrefix("お") ? String(name.dropFirst()) : name
        let fits = short.isEmpty ? [] : known.filter { $0.contains(short) || name.contains($0) }
        if fits.count == 1 { return (fits[0], nil) }
        if fits.count > 1 { return (nil, "「\(name)」に当てはまる物が\(fits.joined(separator: "と"))の\(fits.count)つある") }
        return (nil, unseenRooms(rooms).isEmpty ? name + Self.nowhere + (seenFridge ? "" : "。冷蔵庫の中はまだ見ていない") : "\(name)がどこにあるか分からない")
    }
}

/// Plans, watches what happens, names the cause of a failure and plans again, until the request is done or impossible.
///
/// Made for a small model on a phone. Each round is a fresh, short prompt (what was done, what is believed now), and the
/// answer is a few short lines: a reason, one of a few judgements, then the steps. The grammar only allows steps that
/// follow from the judgement. The prompts were tuned in `robot_sim/planner.py`; keep both the same.
struct RobotPlanner: Sendable {
    struct Thought: Sendable {
        var text: String
        var promptTokens = 0
        var cachedTokens = 0
        var outputTokens = 0
        var promptMs = 0.0
        var generateMs = 0.0
    }

    struct PerformedStep: Sendable {
        var step: RobotStep
        var error: String?
        var after: RobotObservation
    }

    struct Round: Sendable {
        var reason = ""
        var judgement = ""
        var plan: [RobotStep] = []
        var performed: [PerformedStep] = []
        var error: String?
        var thought: Thought
    }

    struct Outcome: Sendable {
        var rounds: [Round]
        /// False when it was still trying after `maxRounds`.
        var finished: Bool
        /// Set when it stopped to wait for the user's answer (`stopsAtQuestion`).
        var question: String?
        /// Set when the question came from reading the request again: what that reading would bring where.
        var doubt: [(thing: String, place: String)]?
        /// What the robot knows now, for the next request.
        var belief: RobotBelief
    }

    enum Event: Sendable {
        case thinking
        case planned(Round)
        /// The first plan is about to be carried out. Sent while the robot already walks; it takes nothing into its hand before this returns.
        case understood(Round)
        case performed(PerformedStep)
    }

    /// The LLM behind the planner.
    struct Think: Sendable {
        typealias Ask = @Sendable (_ system: String, _ user: String, _ grammar: String) async throws -> Thought
        var plan: Ask
        /// The same without what was learned for planning.
        var read: Ask?
        typealias Judge = @Sendable (_ request: String, _ conversation: [(user: String, assistant: String)]) async -> Bool
        /// Whether a request means everything that fits, so that the robot has to make sure that none is left.
        var wantsAll: Judge?
        /// Whether the user means a certain one without saying which, and a mix-up would be bad.
        var isCareful: Judge?
        /// Whether the user wants to know a number.
        var asksHowMany: Judge?

        func callAsFunction(_ system: String, _ user: String, _ grammar: String) async throws -> Thought { try await plan(system, user, grammar) }
    }

    static let maxRounds = 12
    static let maxOutputTokens = 320

    enum Phase { case start, failed, progress }

    private static let cannot = "できない", ask = "聞かないと決められない", replyOnly = "返事だけでよい"
    private static let retry = "もう一度試す", elsewhere = "別の場所を探す", otherWay = "別のやり方をする", giveUp = "あきらめて伝える"
    private static let allDone = "全部終わった"

    private static func field(_ phase: Phase) -> String {
        switch phase {
        case .start: "何をしてほしいか（物、相手、条件）"
        case .failed: "失敗の原因"
        case .progress: "もう済んだことと、まだ残っていること"
        }
    }

    /// Leaves out what cannot help any more: a second question, one more try after repeated failures.
    static func choices(_ phase: Phase, mayAsk: Bool, sameFailure: Int, roomsLeft: Bool, isShutOut: Bool = false, isUnclear: Bool = false) -> [String] {
        switch phase {
        case .start: return ["できる", cannot] + (mayAsk ? [ask] : []) + [replyOnly]
        case .failed:
            // The way is shut and nothing suggests that the thing is elsewhere.
            if isShutOut { return [giveUp] }
            // Two things fit the name: only the user knows which one, searching does not help.
            if isUnclear { return (mayAsk ? [ask] : [otherWay]) + [giveUp] }
            return (sameFailure < 2 ? [retry] : []) + (roomsLeft ? [elsewhere] : []) + (sameFailure < 3 ? [otherWay] : []) + [giveUp]
        case .progress: return ["まだ終わっていない", allDone]
        }
    }

    static func system(_ body: RobotBody) -> String {
        let others = body.people.filter { $0 != body.user }.map { $0 == "ケン" ? "ケン（子ども）" : $0 }
        return """
        あなたは家庭用ロボットの頭脳です。ユーザーの言葉を聞いて、ロボットの行動計画を作ってください。ロボットは計画を上から順に実行し、失敗したらそこで止まって報告します。

        使える行動（1行に1つ）:
        move 部屋 … その部屋へ行く。入ると、そこにある物と人が見える
        pick 物 … その物がある部屋へ行き、手に取る。冷蔵庫の中なら開けて取る
        give 人 … 持っている物を、その人がいる部屋へ行って渡す
        show 人 … 持っている物を、その人がいる部屋へ行って見せる。渡さないので、手に持ったまま
        put 部屋 … 持っている物を、その部屋へ行って置く
        say 人 言葉 … その人がいる部屋へ行き、話す
        open 冷蔵庫 / close 冷蔵庫 … 冷蔵庫を開ける / 閉める
        ask 言葉 … ユーザーに質問して答えを待つ
        done … 頼みが全部終わった

        ロボットの条件: 手は1つで、一度に1つの物しか持てない。次の物を取る前に、give か put で手を空ける。持てる重さは3kgまで。電話や連絡の機能はなく、家の外へは行けない。
        部屋: \(body.rooms.joined(separator: "、"))
        家にいる人: \(([body.user] + others).joined(separator: "、"))

        判断の選び方:
        - できる … 頼みの内容が分かる。物や人の場所が分からなくても、探せばよいので「できる」
        - できない … 持てない重さの物や、家にいない人への伝言など、ロボットの条件に合わない。ユーザーに理由を伝える
        - 聞かないと決められない … 誰に渡すのか、どれのことかなど、ユーザーにしか分からないことが抜けている
        - 返事だけでよい … お礼やあいさつ、「待って」「動かないで」など、体を動かさなくてよい

        渡す相手が言われていなければ、ユーザーに渡します。頼まれていないことはしないでください。
        """
    }

    static func prompt(
        request: String, conversation: [(user: String, assistant: String)], before: [RobotStep] = [], done: [String], phase: Phase,
        options: [String], belief: RobotBelief, body: RobotBody
    ) -> String {
        var out: [String] = []
        if !conversation.isEmpty {
            // What was done goes right behind the words about it: "that one" then means the right thing.
            let deeds = before.map { step in
                switch step.action {
                case .pick: "\(step.target)を取って"
                case .give: "\(step.target)に渡した"
                default: "\(step.target)に置いた"
                }
            }.joined(separator: "、")
            out.append("これまでの会話:\n" + conversation.map { "ユーザー: \($0.user)\nロボット: \($0.assistant)" }.joined(separator: "\n")
                + (deeds.isEmpty ? "" : "（\(deeds)）"))
        }
        out.append("ユーザーの頼み: \(request)")
        if !done.isEmpty { out.append("ここまでにしたこと:\n" + done.joined(separator: "\n")) }
        out.append("今の状況:\n" + belief.describe(body))
        if phase == .failed {
            out.append("計画が途中で止まりました。原因を考えて、立て直してください。たまたまの失敗なら、もう一度試せばうまくいくことがあります。同じ失敗が続くなら、もう一度試すのはやめてください。")
        }
        if phase == .progress, let held = belief.holding { out.append("\(held)を手に持ったままです。") }
        let unseen = belief.unseenRooms(body.rooms)
        if !unseen.isEmpty, !belief.wasTold || !belief.missing.isEmpty || body.people.contains(where: { belief.people[$0] == nil }) {
            out.append("場所が分からない物や人は、まだ見ていない部屋（\(unseen.joined(separator: "、"))）のどれかに move すれば見つかるかもしれません。")
        }
        out.append("書き方:\n\(field(phase)): （短く）\n判断: \(options.joined(separator: " / "))\n計画:\n（1行に1つの行動）")
        return out.joined(separator: "\n\n")
    }

    /// One hand: a pick is followed by a give or put before the next pick. Only things that may exist can be picked.
    static func grammar(_ options: [String], phase: Phase, belief: RobotBelief, body: RobotBody, lastThing: String? = nil) -> String {
        func any(_ words: [String]) -> String { "(" + words.map { "\"\($0)\"" }.joined(separator: " | ") + ")" }
        let branches = options.map { option -> String in
            let steps: String
            switch option {
            case ask: steps = "\"ask \" text"
            case allDone: steps = "\"done\""
            case cannot, replyOnly, giveUp: steps = "\"say \(body.user) \" text \"\\ndone\""
            default: steps = "steps"
            }
            return "\"\(option)\\n計画:\\n\" \(steps)"
        }
        let names = belief.things.filter { $0.place != RobotBelief.hand && (!body.people.contains($0.place) || belief.held.contains($0.name)) }.map(\.name)
        let picks = (names.isEmpty ? [] : [any(names)]) + (names.isEmpty || !belief.unseenRooms(body.rooms).isEmpty ? ["[^\\n ]{1,16}"] : [])
        let steps = belief.holding == nil ? #"act ("\n" act){0,9}"# : #"(mid "\n"){0,3} drop ("\n" act){0,8}"#
        let regive = belief.holding == nil && lastThing.map(belief.held.contains) == true ? #" | "give " person"# : ""
        let fridge = "\"open \(body.fridge)\" | \"close \(body.fridge)\""
        return """
        root ::= "\(field(phase)): " [^\\n]{1,70} "\\n判断: " (\(branches.joined(separator: " | ")))
        steps ::= \(steps) ("\\ndone")?
        act ::= "move " room | \(fridge) | "say " person " " text | "pick " name "\\n" (mid "\\n"){0,3} drop\(regive)
        mid ::= \(fridge) | "say " person " " text | "move " room | "show " person
        drop ::= "put " room | "give " person
        name ::= \(picks.joined(separator: " | "))
        room ::= \(any(body.rooms))
        person ::= \(any(body.people))
        text ::= [^\\n]{1,60}
        """
    }

    static func parse(_ text: String, user: String) -> (reason: String, judgement: String, plan: [RobotStep], done: Bool) {
        let halves = text.components(separatedBy: "計画:")
        let head = halves[0].split(separator: "\n").map(String.init)
        func value(_ line: String?) -> String {
            guard let line, let colon = line.range(of: ":") else { return "" }
            return line[colon.upperBound...].trimmingCharacters(in: .whitespaces)
        }
        let reason = value(head.first), judgement = value(head.dropFirst().first)
        var plan: [RobotStep] = []
        for raw in halves.dropFirst().joined(separator: "計画:").split(separator: "\n") {
            let words = raw.trimmingCharacters(in: .whitespaces).split(separator: " ", maxSplits: 1).map(String.init)
            guard let first = words.first else { continue }
            if first == "done" { return (reason, judgement, plan, true) }
            guard let action = RobotStep.Action(rawValue: first) else { continue }
            let rest = words.count > 1 ? words[1] : ""
            switch action {
            case .say:
                let parts = rest.split(separator: " ", maxSplits: 1).map(String.init)
                plan.append(RobotStep(action: .say, target: parts.first ?? "", text: parts.count > 1 ? parts[1] : ""))
            case .ask: plan.append(RobotStep(action: .ask, target: user, text: rest))
            default: plan.append(RobotStep(action: action, target: rest))
            }
        }
        return (reason, judgement, plan, false)
    }

    /// One line of the plan as the robot carries it out: it walks to where things and people are believed to be.
    /// `lastThing`: what the previous request was about. "give" with an empty hand means that: it is taken back first.
    static func expand(_ step: RobotStep, belief: RobotBelief, body: RobotBody, lastThing: String? = nil) -> (steps: [RobotStep], problem: String?) {
        if step.action == .give, belief.holding == nil, let thing = lastThing, belief.held.contains(thing), belief.place(of: thing) == step.target {
            return ([], nil)
        }
        if step.action == .give, belief.holding == nil, let thing = lastThing, belief.held.contains(thing),
           let holder = belief.place(of: thing), holder != step.target, let from = belief.people[holder], let to = belief.people[step.target] {
            var steps = [RobotStep(action: .pick, target: thing, isAutomatic: true)]
            if from != belief.room { steps.insert(RobotStep(action: .move, target: from, isAutomatic: true), at: 0) }
            if to != from { steps.append(RobotStep(action: .move, target: to, isAutomatic: true)) }
            return (steps + [step], nil)
        }
        var step = step
        var room: String? = belief.room
        var extra: [RobotStep] = []
        switch step.action {
        case .move: break
        case .open, .close: room = body.fridgeRoom
        case .put, .give, .show:
            guard belief.holding != nil else { return ([], "何も持っていない") }
            room = step.action == .put ? step.target : belief.people[step.target]
        case .say: room = belief.people[step.target]
        case .ask: room = belief.people[body.user]
        case .pick:
            // "the towel" is the one of the previous request if there are two.
            let isLast = lastThing.map { $0 != step.target && !step.target.isEmpty && $0.contains(step.target) && belief.held.contains($0) } ?? false
            let (thing, problem) = belief.find(isLast ? lastThing! : step.target, rooms: body.rooms)
            guard let thing, let place = belief.place(of: thing) else { return ([], problem) }
            step.target = thing
            if place == RobotBelief.hand { return ([], "\(thing)はもう手に持っている") }
            if body.people.contains(place), !belief.held.contains(thing) { return ([], "\(thing)はもう\(place)に渡した") }
            if let held = belief.holding { return ([], "手に\(held)を持っているので、ほかの物を取れない") }
            room = body.people.contains(place) ? belief.people[place] : place
            if place == body.fridge {
                room = body.fridgeRoom
                if !belief.fridgeOpen { extra = [RobotStep(action: .open, target: body.fridge, isAutomatic: true)] }
            }
        }
        guard let room else { return ([], "\(step.target)がどこにいるか分からない") }
        let walk = room == belief.room ? [] : [RobotStep(action: .move, target: room, isAutomatic: true)]
        return (walk + extra + [step], nil)
    }

    /// Looking for something is a skill of the robot: where to look next for what the step needs. Nil when it is known, or when nowhere is left.
    /// The model hears only how the search ended.
    static func nextPlace(for step: RobotStep, belief: RobotBelief, body: RobotBody, lastThing: String?, tried: Set<String>) -> String? {
        switch step.action {
        case .pick:
            let isLast = lastThing.map { !step.target.isEmpty && $0.contains(step.target) && belief.held.contains($0) } ?? false
            guard belief.holding == nil, !isLast, !step.target.isEmpty, !body.people.contains(step.target) else { return nil }
            let (thing, problem) = belief.find(step.target, rooms: body.rooms)
            guard thing == nil, problem?.contains("に当てはまる物が") != true else { return nil }
        case .give, .say, .show:
            guard body.people.contains(step.target), step.action == .say || belief.holding != nil else { return nil }
            if let room = belief.people[step.target], !tried.contains(room) { return nil }
        default: return nil
        }
        return belief.unseenRooms(body.rooms).first { belief.closedRooms[$0] == nil && !tried.contains($0) }
    }

    /// `before`: what was done for the previous request, so that "that one" has a meaning.
    /// `told`: where things and people are said to be, nil when the robot has to find out.
    /// `readsAgain`: while it walks, the request is read a second and, if that differs from the plan, a third time. When both readings agree
    /// against the plan, it asks. Without `stopsAtQuestion` it hears the answer and plans again.
    static func run(
        request: String,
        conversation: [(user: String, assistant: String)] = [],
        before: [RobotStep] = [],
        told: (things: [(name: String, place: String)], people: [String: String])?,
        body: RobotBody,
        stopsAtQuestion: Bool = false,
        readsAgain: Bool = true,
        think: Think,
        onEvent: (@Sendable (Event) async -> Void)? = nil
    ) async throws -> Outcome {
        var belief = RobotBelief(things: told?.things, people: told?.people, everyone: body.people)
        belief.update(await body.observe(), fridge: body.fridge, fridgeRoom: body.fridgeRoom)
        let instructions = system(body)
        let lastThing = before.last { $0.action == .pick }?.target
        var rounds: [Round] = [], done: [String] = [], worked: Set<String> = []
        var failures: [String: Int] = [:], asked = false, checks = 0, careful: Bool?
        belief.counts = await think.asksHowMany?(request, conversation) ?? false
        /// Speaks about the first plan and reads the request again.
        var reading: Task<[(thing: String, place: String)]?, Error>?
        defer { reading?.cancel() }
        struct Doubt: Error { var wanted: [(thing: String, place: String)] }
        func waitForReading() async throws {
            guard let running = reading else { return }
            let wanted = try await withTaskCancellationHandler { try await running.value } onCancel: { running.cancel() }
            reading = nil
            if let wanted { throw Doubt(wanted: wanted) }
        }

        func visitUnseenRooms() async throws -> [PerformedStep] {
            var out: [PerformedStep] = []
            for place in belief.unseenRooms(body.rooms) where belief.closedRooms[place] == nil {
                try Task.checkCancellation()
                let step = RobotStep(action: .move, target: place, isAutomatic: true)
                let error = await body.perform(step), seen = await body.observe()
                if error != nil, seen.room != place { belief.noteClosed(place) }
                belief.update(seen, fridge: body.fridge, fridgeRoom: body.fridgeRoom)
                out.append(PerformedStep(step: step, error: error, after: seen))
                await onEvent?(.performed(out[out.count - 1]))
            }
            return out
        }

        /// Before the robot stops: looks into the other rooms and compares. Returns what is left to do.
        func leftover() async throws -> String? {
            checks += 1
            guard checks <= 2, let read = think.read, let wantsAll = think.wantsAll, !belief.things.isEmpty, await wantsAll(request, conversation) else { return nil }
            func goals() async throws -> [(thing: String, place: String)] {
                let answer = try await read(
                    RobotChecker.instructions, RobotChecker.prompt(request: request, conversation: conversation, belief: belief, body: body),
                    RobotChecker.grammar(belief: belief, body: body)
                )
                return RobotChecker.goals(answer.text, belief: belief)
            }
            var wanted = try await goals()
            // Nothing to carry, only to look or to tell.
            if wanted.isEmpty { return nil }
            let looks = try await visitUnseenRooms()
            rounds[rounds.count - 1].performed += looks
            if !looks.isEmpty { wanted = try await goals() }
            let left = RobotChecker.missing(wanted, belief: belief, body: body)
            return left.isEmpty ? nil : left.map { "\($0.thing)がまだ\(belief.place(of: $0.thing) ?? "どこか")にある。\($0.place)に運ぶ" }.joined(separator: "、")
        }

        /// The home was unknown and nothing was carried. If the request needs a thing after all, it looks everywhere and asks itself again.
        func overlooked() async throws -> String? {
            guard checks <= 2, !belief.wasTold, readsAgain, let read = think.read,
                  !rounds.contains(where: { $0.performed.contains { [.pick, .ask].contains($0.step.action) } }),
                  try await !RobotChecker.needs(read, request, conversation, belief, body).isEmpty else { return nil }
            rounds[rounds.count - 1].performed += try await visitUnseenRooms()
            let needs = try await RobotChecker.needs(read, request, conversation, belief, body)
            let wanted = RobotChecker.places(needs, belief: belief, body: body)
            let left = needs.filter { wanted[$0.thing] != nil && belief.place(of: $0.thing) != nil }
            return left.isEmpty ? nil : left.map { "\($0.thing)が\(belief.place(of: $0.thing)!)にある。\(wanted[$0.thing]!)に運ぶ" }.joined(separator: "、")
        }

        while rounds.count < maxRounds {
            try Task.checkCancellation()
            let last = rounds.last
            let phase: Phase = last == nil ? .start : last?.error != nil ? .failed : .progress
            let options = choices(
                phase, mayAsk: !asked, sameFailure: last?.error.flatMap { failures[$0] } ?? 0,
                roomsLeft: !belief.unseenRooms(body.rooms).isEmpty, isShutOut: belief.isShutOut(last?.error, times: last?.error.flatMap { failures[$0] } ?? 0),
                isUnclear: last?.error?.contains("に当てはまる物が") == true
            )
            await onEvent?(.thinking)
            let thought = try await think(
                instructions,
                prompt(request: request, conversation: conversation, before: before, done: done, phase: phase, options: options, belief: belief, body: body),
                grammar(options, phase: phase, belief: belief, body: body, lastThing: lastThing)
            )
            let (reason, judgement, plan, saysDone) = parse(thought.text, user: body.user)
            var round = Round(reason: reason, judgement: judgement, plan: plan, thought: thought)
            await onEvent?(.planned(round))
            if !reason.isEmpty { done.append("（\(field(phase)): \(reason) / 判断: \(judgement)）") }
            // It only wants to do again what already worked.
            let repeated = !plan.isEmpty && plan.allSatisfy { worked.contains($0.line) }
            var news = false, question = false
            if last == nil, judgement == "できる" {
                let known = belief, mayDoubt = readsAgain && known.wasTold, planned = round
                reading = Task {
                    await onEvent?(.understood(planned))
                    guard mayDoubt, let read = think.read else { return nil }
                    return try await RobotChecker.doubt(read, request, conversation, known, body, plan: plan)
                }
            }

            do {
            for planned in plan {
                var step = planned
                if step.action == .say, worked.contains(step.line) { continue }
                if step.action == .pick, belief.holding == nil {
                    if careful == nil { careful = await think.isCareful?(request, conversation) ?? false }
                    if careful == true {
                        // How many there are is not known before the search: look everywhere first, then ask if several fit.
                        careful = false
                        var several = belief.alike(step.target, request: request, body: body)
                        if several == nil {
                            round.performed += try await visitUnseenRooms()
                            several = belief.alike(step.target, request: request, body: body)
                        }
                        if let several {
                            step = RobotStep(action: .ask, target: body.user, text: "\(several.word)は、\(several.things.joined(separator: "と"))があります。どれにしますか？")
                        }
                    }
                }
                func act(_ action: RobotStep) async throws {
                    try Task.checkCancellation()
                    // Walking does no harm. Everything else waits for the second reading.
                    if ![.move, .open, .close].contains(action.action) { try await waitForReading() }
                    let held = belief.holding
                    round.error = await body.perform(action)
                    let seen = await body.observe()
                    if round.error != nil, action.action == .move, seen.room != action.target, held == seen.holding {
                        belief.noteClosed(action.target)
                    }
                    if belief.update(seen, fridge: body.fridge, fridgeRoom: body.fridgeRoom), action.action == .move || action.action == .open {
                        news = true
                    }
                    if round.error == nil, action.action == .give, let held { belief.gave(held, to: action.target) }
                    let performed = PerformedStep(step: action, error: round.error, after: seen)
                    round.performed.append(performed)
                    await onEvent?(.performed(performed))
                }
                var tried: Set<String> = []
                search: while true {
                    round.error = nil
                    while let place = nextPlace(for: step, belief: belief, body: body, lastThing: lastThing, tried: tried) {
                        tried.insert(place)
                        guard place != belief.room else { continue }
                        try await act(RobotStep(action: .move, target: place, isAutomatic: true))
                        // A shut door: look elsewhere. Anything else, such as something dropped, is for the model.
                        if round.error != nil, belief.closedRooms[place] == nil { break search }
                    }
                    let (todo, problem) = expand(step, belief: belief, body: body, lastThing: lastThing)
                    round.error = problem
                    if problem != nil {
                        let failed = PerformedStep(step: step, error: problem, after: await body.observe())
                        round.performed.append(failed)
                        await onEvent?(.performed(failed))
                    }
                    for action in todo {
                        try await act(action)
                        if round.error != nil { break }
                    }
                    // Not here after all: look on, unless there is nowhere left.
                    guard round.error?.contains("がこの部屋に") == true else { break }
                    tried.insert(belief.room)
                    if nextPlace(for: step, belief: belief, body: body, lastThing: lastThing, tried: tried) == nil { break }
                }
                if let error = round.error {
                    done.append("\(step.line) → 失敗。\(error)")
                    failures[error, default: 0] += 1
                    break
                }
                if step.action == .ask, stopsAtQuestion {
                    rounds.append(round)
                    return Outcome(rounds: rounds, finished: true, question: step.text, belief: belief)
                }
                if step.action == .ask {
                    question = true
                    asked = true
                    done.append("\(step.line) → ユーザーの返事「\(await body.answer(to: step.text))」")
                    break
                }
                done.append("\(step.line) → できた")
                worked.insert(step.line)
            }
            try await waitForReading()
            } catch let doubt as Doubt {
                let words = "確かめさせてください。" + doubt.wanted.map { "\($0.thing)を\($0.place == body.user ? "あなた" : $0.place)に" }.joined(separator: "、") + "、でいいですか？"
                let step = RobotStep(action: .ask, target: body.user, text: words)
                round.error = nil
                round.performed.append(PerformedStep(step: step, error: nil, after: await body.observe()))
                await onEvent?(.performed(round.performed[round.performed.count - 1]))
                if stopsAtQuestion {
                    rounds.append(round)
                    return Outcome(rounds: rounds, finished: true, question: words, doubt: doubt.wanted, belief: belief)
                }
                question = true
                asked = true
                done.append("\(step.line) → ユーザーの返事「\(await body.answer(to: words))」")
            }
            rounds.append(round)
            if plan.isEmpty || round.error == nil && !question && !news && (repeated || saysDone && belief.holding == nil) {
                var left = try await leftover()
                if left == nil { left = try await overlooked() }
                guard let left else { return Outcome(rounds: rounds, finished: true, belief: belief) }
                done.append("（見直し: まだ終わっていない。\(left)）")
                worked = []
            }
        }
        return Outcome(rounds: rounds, finished: false, belief: belief)
    }
}
