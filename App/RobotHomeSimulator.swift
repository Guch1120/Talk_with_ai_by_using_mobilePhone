import Foundation

/// A four-room home to try `RobotPlanner` without a robot, with the same rules as `robot_sim/recovery.py`.
/// It can go wrong on purpose: things and people are elsewhere than told, a grip slips, a door is stuck.
final class RobotHomeSimulator: RobotBody, @unchecked Sendable {
    struct World: Sendable {
        /// In order, so that prompts are the same every time.
        var things: [(name: String, place: String)]
        var people: [String: String]
        /// The first grip on these fails.
        var slips: Set<String> = []
        /// These fall down once while being carried.
        var drops: Set<String> = []
        /// How often the fridge does not open.
        var stuckFridge = 0
        var blockedRooms: Set<String> = []

        static let usual = World(
            things: [
                ("コップ", "キッチン"), ("水のペットボトル", "冷蔵庫"), ("新聞", "玄関"), ("薬", "寝室"), ("リモコン", "寝室"),
                ("赤いタオル", "寝室"), ("青いタオル", "キッチン"), ("りんご", "キッチン"), ("段ボール箱", "玄関"),
            ],
            people: ["ユーザー": "リビング", "お母さん": "キッチン", "ケン": "寝室"]
        )
    }

    let rooms = ["リビング", "キッチン", "玄関", "寝室"]
    let people = ["ユーザー", "お母さん", "ケン"]
    let user = "ユーザー"
    let fridge = "冷蔵庫"
    let fridgeRoom = "キッチン"
    static let defaultAnswer = "ごめん、私にも分からない。家の中を探して、あとは任せるよ。"

    private let lock = NSLock()
    private var world: World
    private var room = "リビング"
    private var holding: String?
    private var fridgeOpen = false
    private var events: [[String]] = []
    private let reply: @Sendable (String) async -> String

    init(world: World = .usual, reply: @escaping @Sendable (String) async -> String = { _ in defaultAnswer }) {
        self.world = world
        self.reply = reply
    }

    /// The end state and what happened, for scoring.
    var record: (things: [(name: String, place: String)], people: [String: String], room: String, holding: String?, fridgeOpen: Bool, events: [[String]]) {
        lock.withLock { (world.things, world.people, room, holding, fridgeOpen, events) }
    }

    func weight(of thing: String) -> Double? { ["段ボール箱": 8, "水のペットボトル": 2, "りんご": 0.3][thing] }

    func answer(to question: String) async -> String { await reply(question) }

    func observe() async -> RobotObservation {
        lock.withLock {
            RobotObservation(
                room: room, holding: holding,
                things: world.things.filter { $0.place == room }.map(\.name),
                people: people.filter { world.people[$0] == room },
                fridgeOpen: fridgeOpen,
                fridgeContents: fridgeOpen && room == fridgeRoom ? world.things.filter { $0.place == fridge }.map(\.name) : nil
            )
        }
    }

    func perform(_ step: RobotStep) async -> String? { lock.withLock { act(step) } }

    private func place(_ thing: String, _ place: String) {
        if let i = world.things.firstIndex(where: { $0.name == thing }) { world.things[i].place = place }
    }

    private func act(_ step: RobotStep) -> String? {
        let target = step.target
        switch step.action {
        case .move:
            if world.blockedRooms.contains(target) { return "\(target)のドアが開かず、中に入れない" }
            if let held = holding, world.drops.contains(held), target != room {
                world.drops = []
                holding = nil
                place(held, room)
                return "\(held)を床に落としてしまった"
            }
            room = target
            events.append(["move", target])
        case .open, .close:
            if room != fridgeRoom { return "冷蔵庫はこの部屋にない" }
            if step.action == .open, world.stuckFridge > 0 {
                world.stuckFridge -= 1
                return "扉が固くて、今回は開かなかった"
            }
            fridgeOpen = step.action == .open
        case .pick:
            if let held = holding { return "手に\(held)を持っているので、ほかの物を取れない" }
            let at = world.things.first { $0.name == target }?.place
            let inFridge = at == fridge && room == fridgeRoom
            if inFridge, !fridgeOpen { return "冷蔵庫が閉まっている" }
            let isHandedOver = at.map { world.people[$0] == room } ?? false
            if at != room, !inFridge, !isHandedOver { return "\(target)がこの部屋に見当たらない" }
            if let kg = weight(of: target), kg > 3 { return "\(target)は\(Int(kg))kgあり、重すぎて持ち上がらない" }
            if world.slips.contains(target) {
                world.slips = []
                return "\(target)をつかみ損ねた。\(target)は同じ場所にある"
            }
            holding = target
            place(target, RobotBelief.hand)
            events.append(["pick", target])
        case .put:
            guard let held = holding else { return "何も持っていない" }
            if target != room { return "ロボットは\(room)にいるので、\(target)には置けない" }
            place(held, room)
            holding = nil
        case .give:
            guard let held = holding else { return "何も持っていない" }
            if world.people[target] != room { return "\(target)がこの部屋にいない" }
            place(held, target)
            holding = nil
        case .show:
            guard let held = holding else { return "何も持っていない" }
            if world.people[target] != room { return "\(target)がこの部屋にいない" }
            events.append(["show", target, held])
        case .say:
            if world.people[target] != room { return "\(target)がこの部屋にいないので、声が届かない" }
            events.append(["say", target, step.text])
        case .ask:
            if world.people[user] != room { return "ユーザーがこの部屋にいないので、質問できない" }
            events.append(["ask", user, step.text])
        }
        return nil
    }
}

/// The JSON of `POST /api/robot/run`, which lets `robot_sim/phone.py` score the phone with the same tasks as the PC.
enum RobotRunJSON {
    static func world(_ json: [String: Any]?) -> RobotHomeSimulator.World {
        var world = RobotHomeSimulator.World.usual
        guard let json else { return world }
        if let things = json["things"] as? [[String]] { world.things = things.filter { $0.count == 2 }.map { ($0[0], $0[1]) } }
        if let people = json["people"] as? [String: String] { world.people = people }
        world.slips = Set(json["slips"] as? [String] ?? [])
        world.drops = Set(json["drops"] as? [String] ?? [])
        world.stuckFridge = json["stuck_fridge"] as? Int ?? 0
        world.blockedRooms = Set(json["blocked_rooms"] as? [String] ?? [])
        return world
    }

    /// `stops`: ends at a question, such as the one after reading again (`doubt` in the answer). `reads_again` (default true).
    /// Body: `request`, optional `conversation` ([[user, robot]]), `world`, `told` (default true: the usual home).
    static func run(_ json: [String: Any], think: RobotPlanner.Think) async throws -> [String: Any] {
        let home = RobotHomeSimulator(world: world(json["world"] as? [String: Any]))
        let usual = RobotHomeSimulator.World.usual
        let conversation = (json["conversation"] as? [[String]] ?? []).filter { $0.count == 2 }.map { (user: $0[0], assistant: $0[1]) }
        let start = Date()
        let outcome = try await RobotPlanner.run(
            request: json["request"] as? String ?? "", conversation: conversation,
            told: json["told"] as? Bool ?? true ? (usual.things, usual.people) : nil,
            body: home, stopsAtQuestion: json["stops"] as? Bool ?? false, readsAgain: json["reads_again"] as? Bool ?? true, think: think
        )
        let end = home.record
        return [
            "finished": outcome.finished,
            "doubt": (outcome.doubt ?? []).map { [$0.thing, $0.place] },
            "seconds": Date().timeIntervalSince(start),
            "rounds": outcome.rounds.map(dictionary),
            "end": [
                "things": end.things.map { [$0.name, $0.place] }, "people": end.people, "room": end.room,
                "holding": end.holding ?? "", "fridge_open": end.fridgeOpen, "events": end.events,
            ] as [String: Any],
        ]
    }

    private static func dictionary(_ round: RobotPlanner.Round) -> [String: Any] {
        [
            "reason": round.reason, "judgement": round.judgement, "plan": round.plan.map(\.line), "error": round.error ?? "",
            "text": round.thought.text,
            "prompt_tokens": round.thought.promptTokens, "cached_tokens": round.thought.cachedTokens,
            "output_tokens": round.thought.outputTokens, "prompt_ms": round.thought.promptMs, "generate_ms": round.thought.generateMs,
            "steps": round.performed.map {
                ["action": $0.step.action.rawValue, "target": $0.step.target, "text": $0.step.text, "auto": $0.step.isAutomatic,
                 "error": $0.error ?? "", "room": $0.after.room, "holding": $0.after.holding ?? ""] as [String: Any]
            },
        ]
    }
}
