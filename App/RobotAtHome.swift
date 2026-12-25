import Foundation

/// RoboCup@Home tasks in a simulated arena, planned by the loaded LLM. The same method, prompts and tasks as
/// `robot_sim/athome.py`, which writes `RobotAtHomeTasks.json` and does the scoring: keep both the same.
struct AtHomeStep: Sendable {
    var action: String
    var target = ""
    var text = ""
    var isAutomatic = false

    var line: String { [action, target, text].filter { !$0.isEmpty }.joined(separator: " ") }
}

/// Keeps the order in which keys were added, so that prompts are the same every time.
struct OrderedMap<Value: Sendable>: Sendable {
    private(set) var keys: [String] = []
    private var values: [String: Value] = [:]

    var pairs: [(key: String, value: Value)] { keys.map { ($0, values[$0]!) } }

    subscript(key: String) -> Value? {
        get { values[key] }
        set {
            if newValue == nil { keys.removeAll { $0 == key } } else if values[key] == nil { keys.append(key) }
            values[key] = newValue
        }
    }
}

struct AtHomePerson: Sendable, Equatable {
    var room: String
    var at: String?
    var name: String?
    var pose: String
    var gesture: String?
    var wearing: String?
    var says: String?
    var leads: String?
    var hasToldName = false

    init(_ json: [String: Any]) {
        func text(_ key: String) -> String? { json[key] as? String }
        room = text("room") ?? ""
        at = text("at")
        name = text("name")
        pose = text("pose") ?? "standing"
        gesture = text("gesture")
        wearing = text("wearing")
        says = text("says")
        leads = text("leads")
    }
}

struct AtHomeThing: Sendable { let category: String, volume: Int, grams: Int, thickness: Int }

/// Who comes later: when `watch` is in `room` (or at the start), these people and things appear.
struct AtHomeArrival: Sendable {
    let watch: String?, room: String?
    let people: [(key: String, person: AtHomePerson)]
    let things: [(name: String, place: String)]
    let news: String
    let known: [String]
}

struct AtHomeTask: Sendable, Identifiable {
    let id: Int
    let kind, boss, notes: String
    /// Can be changed in the app; the arena stays the same.
    var request: String
    let verbs: [String]
    let showsSizes, isLong, allowsFloor: Bool
    let maxRounds, reasonLength: Int
    let world: AtHomeWorld

    init(_ json: [String: Any], id: Int) {
        func text(_ key: String) -> String { json[key] as? String ?? "" }
        self.id = id
        kind = text("kind")
        request = text("request")
        boss = text("boss")
        notes = text("notes")
        verbs = json["verbs"] as? [String] ?? []
        showsSizes = json["sizes"] as? Bool ?? false
        isLong = json["check"] as? Bool ?? false
        allowsFloor = json["floor"] as? Bool ?? false
        maxRounds = json["rounds"] as? Int ?? 12
        reasonLength = json["think"] as? Int ?? 90
        world = AtHomeWorld(json["world"] as? [String: Any] ?? [:])
    }

    /// The tasks in the app, with what the robot knows about itself and the objects.
    static let library: (facts: String, things: [String: AtHomeThing], tasks: [AtHomeTask]) = {
        guard let url = Bundle.main.url(forResource: "RobotAtHomeTasks", withExtension: "json"), let data = try? Data(contentsOf: url) else { return ("", [:], []) }
        return read(data)
    }()

    static func read(_ data: Data) -> (facts: String, things: [String: AtHomeThing], tasks: [AtHomeTask]) {
        guard let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return ("", [:], []) }
        var things: [String: AtHomeThing] = [:]
        for row in json["things"] as? [[Any]] ?? [] where row.count == 5 {
            guard let name = row[0] as? String, let category = row[1] as? String else { continue }
            func number(_ i: Int) -> Int { (row[i] as? NSNumber)?.intValue ?? 0 }
            things[name] = AtHomeThing(category: category, volume: number(2), grams: number(3), thickness: number(4))
        }
        let tasks = (json["tasks"] as? [[String: Any]] ?? []).enumerated().map { AtHomeTask($1, id: $0) }
        return (json["facts"] as? String ?? "", things, tasks)
    }
}

/// The arena and what happens in it.
struct AtHomeWorld: Sendable {
    static let hand = "hand"
    private(set) var furniture: [(room: String, places: [String])]
    private(set) var surfaces: [String]
    private(set) var things = OrderedMap<String>()
    private(set) var people = OrderedMap<AtHomePerson>()
    private(set) var room: String
    private(set) var at: String?
    private(set) var holding: String?
    private(set) var closed: Set<String>
    private(set) var openable: Set<String>
    private(set) var folded: Set<String> = []
    private(set) var log: [[String]] = []
    var news: [(text: String, known: [String])] = []
    private var slips: Set<String>
    private var arrivals: [AtHomeArrival]

    init(_ json: [String: Any]) {
        func pairs(_ value: Any?) -> [(String, Any)] {
            (value as? [[Any]] ?? []).compactMap { row in
                guard row.count == 2, let key = row[0] as? String else { return nil }
                return (key, row[1])
            }
        }
        func texts(_ key: String) -> [String] { json[key] as? [String] ?? [] }
        func persons(_ value: Any?) -> [(key: String, person: AtHomePerson)] { pairs(value).map { ($0.0, AtHomePerson($0.1 as? [String: Any] ?? [:])) } }
        func places(_ value: Any?) -> [(name: String, place: String)] { pairs(value).map { ($0.0, $0.1 as? String ?? "") } }
        furniture = pairs(json["furniture"]).map { ($0.0, $0.1 as? [String] ?? []) }
        surfaces = texts("put")
        room = json["start"] as? String ?? ""
        closed = Set(texts("closed"))
        openable = Set(texts("can_open"))
        slips = Set(texts("slip"))
        arrivals = (json["arrivals"] as? [[String: Any]] ?? []).map {
            AtHomeArrival(watch: $0["watch"] as? String, room: $0["room"] as? String, people: persons($0["people"]), things: places($0["things"]),
                          news: $0["news"] as? String ?? "", known: $0["keys"] as? [String] ?? [])
        }
        for (name, place) in places(json["things"]) { things[name] = place }
        for (key, person) in persons(json["people"]) { people[key] = person }
    }

    var rooms: [String] { furniture.map(\.room) }
    var allFurniture: [String] { furniture.flatMap(\.places) }

    func room(of place: String) -> String? {
        if rooms.contains(place) { return place }
        if place.hasSuffix(" floor") { return String(place.dropLast(6)) }
        if let person = people[place] { return person.room }
        return furniture.first { $0.places.contains(place) }?.room
    }

    private mutating func go(_ key: String?, to place: String) {
        room = room(of: place) ?? room
        at = place
        guard let key, var person = people[key] else { return }
        person.room = room
        person.at = rooms.contains(place) ? nil : place
        people[key] = person
    }

    /// Returns why it failed, nil when it worked.
    mutating func perform(_ step: AtHomeStep) -> String? {
        let target = step.target
        switch step.action {
        case "move":
            room = room(of: target) ?? room
            at = rooms.contains(target) ? nil : target
            log.append(["move", target])
        case "open", "close":
            guard openable.contains(target) else { return "\(target) は開け閉めできない" }
            if step.action == "open" { closed.remove(target) } else { closed.insert(target) }
            log.append([step.action, target])
        case "pick":
            let place = things[target]
            if let place, closed.contains(place) { return "\(place) の扉が閉まっていて取れない" }
            guard let place, room(of: place) == room else { return "\(target) がここに見当たらない" }
            if slips.remove(target) != nil { return "\(target) をつかみ損ねた。同じ場所にある" }
            things[target] = Self.hand
            holding = target
            log.append(["pick", target])
        case "place":
            if closed.contains(target) { return "\(target) の扉が閉まっていて置けない" }
            guard let held = holding else { return "何も持っていない" }
            things[held] = target == "floor" ? "\(room) floor" : target
            at = target
            log.append(["place", held, target])
            holding = nil
        case "give":
            guard let held = holding else { return "何も持っていない" }
            things[held] = target
            log.append(["give", held, target])
            holding = nil
        case "say", "ask":
            log.append([step.action, target, step.text])
        case "guide":
            let (who, place) = AtHomePlanner.halves(target)
            people[who]?.pose = ["sofa", "left armchair", "right armchair"].contains(place) ? "sitting" : "standing"
            go(who, to: place)
            log.append(["guide", who, place])
        case "follow":
            guard let place = people[target]?.leads else { return "\(target) は歩き出さない" }
            people[target]?.leads = nil
            go(target, to: place)
            log.append(["follow", target, place])
        case "fold":
            guard things[target] == "laundry table" else { return "\(target) は laundry table に無いので、たためない" }
            folded.insert(target)
            log.append(["fold", target])
        default:
            return "\(step.action) はできない"
        }
        arrive()
        return nil
    }

    mutating func arrive() {
        let now = arrivals.indices.filter { i in arrivals[i].watch.map { people[$0]?.room == arrivals[i].room } ?? true }
        let coming = now.map { arrivals[$0] }
        for i in now.reversed() { arrivals.remove(at: i) }
        for arrival in coming {
            for (key, person) in arrival.people { people[key] = person }
            for (name, place) in arrival.things { things[name] = place }
            news.append((arrival.news, arrival.known))
        }
    }

    mutating func answer(_ key: String) -> String {
        guard let person = people[key] else { return "" }
        if person.name != nil { people[key]?.hasToldName = true }
        return person.says ?? person.name.map { "My name is \($0)." } ?? "I don't know. Please do what you think is best."
    }
}

/// What the robot has seen, and the prompts made from it.
struct AtHomePlanner {
    enum Phase { case start, failed, progress }

    struct Round: Sendable {
        var reason: String
        var plan: [AtHomeStep]
        var performed: [(step: AtHomeStep, error: String?)] = []
        var error: String?
        var thought: RobotPlanner.Thought
    }

    enum Event: Sendable {
        case thinking
        case planned(Round)
        case performed(AtHomeStep, error: String?, AtHomeWorld)
    }

    static let maxOutputTokens = 480
    private static let verbs: [String: (form: String, meaning: String)] = [
        "move": ("move 部屋", "まだ見ていない部屋へ行く。部屋に入ると、そこにある物と人が全部見える。見えている物や人の所へは、ほかの行動をするときに自動で歩いて行くので move は要らない"),
        "pick": ("pick 物", "その物の所へ行き、手に取る。人が差し出す物も受け取れる"),
        "place": ("place 家具", "手に持っている物を、その家具へ運んで置く。"),
        "give": ("give 人", "手に持っている物を、その人の所へ運んで渡す"),
        "say": ("say 人 言葉", "その人の所へ行って話す。相手には英語で話す"),
        "ask": ("ask 人 質問", "その人の所へ行って英語で質問し、答えを聞く"),
        "guide": ("guide 人 > 場所", "その人の所へ行き、場所まで連れて行く。席に案内するなら、場所には席の名前を書く"),
        "follow": ("follow 人", "その人の所へ行き、その人が歩いて行く先までついて行く"),
        "open": ("open 物 / close 物", "扉を開ける / 閉める"),
        "fold": ("fold 服", "laundry table に置いてある服をたたむ"),
    ]
    private static let endings = ["できない", "返事だけでよい", "あきらめて伝える", "全部終わった"]

    let task: AtHomeTask
    let facts: String
    let catalog: [String: AtHomeThing]
    private(set) var world: AtHomeWorld
    private var seen: Set<String> = []
    private var things = OrderedMap<String>()
    private var people = OrderedMap<AtHomePerson>()
    /// Something was not where the robot thought: looking again makes sense.
    private var isLost = false
    private var repeats = 0

    init(task: AtHomeTask, facts: String, catalog: [String: AtHomeThing]) {
        self.task = task
        self.facts = facts
        self.catalog = catalog
        world = task.world
        look()
    }

    static func halves(_ target: String) -> (String, String) {
        guard let mark = target.range(of: " > ") else { return (target, "") }
        return (String(target[..<mark.lowerBound]), String(target[mark.upperBound...]))
    }

    private var snapshot: [String] {
        things.pairs.map { "\($0.key)@\($0.value)" }.sorted() + people.pairs.map { "\($0.key)@\($0.value.room)/\($0.value.at ?? "")" }.sorted() + seen.sorted()
    }

    /// Returns whether something changed in what the robot knows.
    @discardableResult
    private mutating func look() -> Bool {
        let before = snapshot
        seen.insert(world.room)
        func isHere(_ place: String) -> Bool { world.room(of: place) == world.room && !world.closed.contains(place) }
        let visible = world.things.pairs.filter { $0.value == AtHomeWorld.hand || world.people[$0.value] != nil || isHere($0.value) }
        let names = Set(visible.map(\.key))
        for (name, place) in things.pairs where !names.contains(name) && place != AtHomeWorld.hand && isHere(place) { things[name] = nil }
        for (name, place) in visible where world.people[place].map({ $0.room == world.room }) ?? true || things[name] != nil { things[name] = place }
        for (key, person) in people.pairs where person.room == world.room && world.people[key]?.room != world.room { people[key] = nil }
        for (key, person) in world.people.pairs where person.room == world.room { people[key] = person }
        return before != snapshot
    }

    // MARK: Prompts

    private func describe() -> String {
        var out = ["- ロボットは \(world.at ?? world.room) にいる。" + (world.holding.map { "手に \($0) を持っている" } ?? "何も持っていない")]
        func label(_ name: String) -> String {
            guard let thing = catalog[name] else { return name }
            var notes = [thing.category]
            if task.showsSizes, things[name].flatMap(world.room(of:)) == world.room { notes.append("\(thing.volume)cm3 \(thing.grams)g 厚さ\(thing.thickness)cm") }
            if world.folded.contains(name) { notes.append("たたんだ") }
            return "\(name)[\(notes.joined(separator: ", "))]"
        }
        for (room, places) in world.furniture {
            guard seen.contains(room) else {
                out.append("- \(room): まだ見ていない")
                continue
            }
            var parts: [String] = []
            for place in places + ["\(room) floor"] {
                let here = things.pairs.filter { $0.value == place }.map { label($0.key) }
                if !here.isEmpty { parts.append("\(place) に \(here.joined(separator: "、"))") }
                else if world.closed.contains(place) { parts.append("\(place) は閉まっている") }
                else if world.openable.contains(place) { parts.append("\(place) は開いている") }
            }
            let used = Set(things.pairs.map(\.value))
            let empty = places.filter { world.surfaces.contains($0) && !world.closed.contains($0) && !used.contains($0) }
            if task.isLong, !empty.isEmpty { parts.append("\(empty.joined(separator: "、")) は空") }
            out.append("- \(room): 物は、" + (parts.isEmpty ? "見当たらない" : parts.joined(separator: "。")))
        }
        for (key, person) in people.pairs {
            let name = person.name.map { person.hasToldName ? "名前は \($0)" : "名前は聞いていない" }
            let about = [person.at ?? person.room, person.pose, person.gesture, person.wearing.map { "wearing \($0)" }, name].compactMap { $0 }
            let holds = things.pairs.filter { $0.value == key }.map(\.key)
            out.append("- \(key): \(about.joined(separator: ", "))" + (holds.isEmpty ? "" : "。\(holds.joined(separator: "、")) を持っている"))
        }
        return out.joined(separator: "\n")
    }

    private func system() -> String {
        let actions = task.verbs.compactMap { Self.verbs[$0].map { "\($0.form) … \($0.meaning)" } }
        let places = world.furniture.map { $0.places.isEmpty ? $0.room : "\($0.room)（\($0.places.joined(separator: "、"))）" }.joined(separator: "。")
        return ([
            "あなたは家庭用ロボットの頭脳です。依頼を果たすための行動計画を作ってください。ロボットは計画を上から順に実行し、失敗したらそこで止まって報告します。", "", "使える行動（1行に1つ）:",
        ] + actions + [
            "done … 依頼が全部終わった", "",
            "ロボットの条件: 手は1つで、一度に1つの物しか持てない。次の物を取る前に、place か give で手を空ける。",
            "場所: \(places)",
        ] + (task.notes.isEmpty ? [] : [task.notes]) + [
            facts, "",
            "判断の選び方:", "- できる … 物や人の場所が分からなくても、探せばよいので「できる」", "- できない … どうやっても無理なとき。依頼者に理由を伝える", "- 返事だけでよい … 体を動かさず、依頼者に答えるだけで済む", "",
            "人の名前は、見ただけでは分かりません。名前で頼まれたら、その部屋の人に ask で名前を聞いて確かめてください。部屋に入れば見えること(物の数、人の姿勢や服)は、人に聞かずに自分で見て答えてください。",
            "見たり聞いたりして分かったことは、依頼者へ伝える必要があれば必ず say で伝えてください。頼まれていないことはしないでください。",
        ]).joined(separator: "\n")
    }

    private static func field(_ phase: Phase) -> String {
        switch phase {
        case .start: "依頼者が本当に必要としている結果"
        case .failed: "失敗の原因"
        case .progress: "結果と残っていること"
        }
    }

    private func options(_ phase: Phase, sameFailure: Int) -> [String] {
        switch phase {
        case .start: ["できる", "できない", "返事だけでよい"]
        case .failed:
            (sameFailure < 2 ? ["もう一度試す"] : []) + (unseen.isEmpty ? [] : ["別の場所を探す"]) + (sameFailure < 3 ? ["別のやり方をする"] : []) + ["あきらめて伝える"]
        case .progress: ["まだ終わっていない", "全部終わった"]
        }
    }

    private var unseen: [String] { world.rooms.filter { !seen.contains($0) } }

    private func prompt(_ done: [String], _ phase: Phase, _ options: [String]) -> String {
        var out = ["依頼者（\(task.boss)）からの依頼: \(task.request)"]
        if !done.isEmpty { out.append("ここまでにしたこと:\n" + ((done.count > 36 ? ["（それより前は省略）"] : []) + done.suffix(36)).joined(separator: "\n")) }
        out.append("今の状況:\n" + describe())
        if phase == .failed { out.append("計画が途中で止まりました。原因を考えて、立て直してください。たまたまの失敗なら、もう一度試せばうまくいくことがあります。同じ失敗が続くなら、もう一度試すのはやめてください。") }
        if phase == .progress, repeats > 0 { out.append("前の計画は、もう済んだことの繰り返しで、何も変わりませんでした。まだ済んでいないことだけを計画に書いてください。") }
        if phase == .progress { out.append("調べて分かった答えも、say で相手に伝えるまでは終わっていません。") }
        let shut = world.allFurniture.filter(world.closed.contains)
        if !shut.isEmpty, task.verbs.contains("open") { out.append("\(shut.joined(separator: "、")) は閉まっています。open するまで、中の物は見えず、出し入れもできません。") }
        if phase == .progress, let held = world.holding { out.append("\(held) を手に持ったままです。") }
        if !unseen.isEmpty { out.append("見つからない物や人は、まだ見ていない所（\(unseen.joined(separator: "、"))）に move すれば見つかるかもしれません。") }
        out.append("書き方:\n\(Self.field(phase)): （\(task.isLong ? "何をどこへ、を全部" : "短く")）\n判断: \(options.joined(separator: " / "))\n計画:\n（1行に1つの行動）")
        return out.joined(separator: "\n\n")
    }

    private func grammar(_ options: [String], _ phase: Phase) -> String {
        func any(_ words: [String]) -> String { "(" + words.map { "\"\($0)\"" }.joined(separator: " | ") + ")" }
        let branches = options.map { "\"\($0)\\n計画:\\n\" " + (Self.endings.contains($0) ? "\"say \(task.boss) \" text \"\\ndone\"" : "steps") }
        // The robot walks to things and people by itself, so "move" is for rooms it has not seen, or to look again after a failure.
        let rooms = unseen.isEmpty ? world.rooms.filter { $0 != world.room } : unseen
        let verbs = task.verbs.filter { ($0 != "move" || !unseen.isEmpty || isLost) && ($0 != "pick" || !unseen.isEmpty || !things.keys.isEmpty) }
        let rules = [
            "move": "\"move \" goal", "place": "\"place \" spot", "give": "\"give \" person", "say": "\"say \" person \" \" text", "ask": "\"ask \" person \" \" text",
            "guide": "\"guide \" person \" > \" place", "follow": "\"follow \" person", "open": "(\"open \" | \"close \") " + any(world.openable.sorted()), "fold": "\"fold \" thing",
        ]
        func either(_ verbs: [String]) -> String { verbs.compactMap { rules[$0] }.joined(separator: " | ") }
        let hands = ["pick", "place", "give"]
        let known = world.furniture.filter { !seen.contains($0.room) || $0.places.isEmpty }.map(\.room)
        // One hand: after "pick" the next thing done with the hand is "place" or "give".
        let first = world.holding != nil ? "(walk \"\\n\"){0,3} free (\"\\n\" part){0,6}" : "(part (\"\\n\" part){0,6} | carry)"
        return """
        root ::= "\(Self.field(phase)): " [^\\n]{1,\(task.reasonLength)} "\\n判断: " (\(branches.joined(separator: " | ")))
        steps ::= \(first) ("\\n" carry)? ("\\ndone")?
        part ::= walk | pick ("\\n" walk){0,2} "\\n" free
        carry ::= pick ("\\n" walk){0,2}
        walk ::= \(either(verbs.filter { !hands.contains($0) }))
        pick ::= "pick " thing
        free ::= \(either(verbs.filter { ["place", "give"].contains($0) }))
        goal ::= \(any(rooms))
        thing ::= \(things.keys.isEmpty ? "\"nothing\"" : any(things.keys))\(unseen.isEmpty ? "" : " | [a-z] [a-z ]{2,18}")
        place ::= \(any(known + world.allFurniture))
        spot ::= \(any(world.surfaces + (task.allowsFloor ? ["floor"] : []) + world.allFurniture.filter { $0.contains("trash") }))
        person ::= \(any(people.keys))
        text ::= [^\\n]{1,140}
        """
    }

    // MARK: Plans

    private func parse(_ text: String) -> (reason: String, plan: [AtHomeStep], done: Bool) {
        let mark = text.range(of: "計画:")
        let reason = (mark.map { String(text[..<$0.lowerBound]) } ?? text).trimmingCharacters(in: .whitespacesAndNewlines).replacingOccurrences(of: "\n", with: " / ")
        var plan: [AtHomeStep] = []
        for raw in (mark.map { String(text[$0.upperBound...]) } ?? "").components(separatedBy: "\n") {
            let words = raw.trimmingCharacters(in: .whitespaces).split(separator: " ", maxSplits: 1).map(String.init)
            guard let action = words.first else { continue }
            if action == "done" { return (reason, plan, true) }
            let rest = words.count > 1 ? words[1].trimmingCharacters(in: .whitespaces) : ""
            if action == "say" || action == "ask" {
                let who = people.keys.sorted { $0.count > $1.count }.first { rest.hasPrefix($0) } ?? ""
                plan.append(AtHomeStep(action: action, target: who, text: rest.dropFirst(who.count).trimmingCharacters(in: .whitespaces)))
            } else if Self.verbs[action] != nil || action == "close" {
                plan.append(AtHomeStep(action: action, target: rest))
            }
        }
        return (reason, plan, false)
    }

    /// What the robot does for one line of the plan, or why it cannot.
    private func expand(_ step: AtHomeStep) -> (steps: [AtHomeStep], problem: String?) {
        var step = step
        let target = step.target
        var goal = target
        switch step.action {
        case "place", "give":
            if world.holding == nil { return ([], "何も持っていない") }
        case "pick", "fold":
            if step.action == "pick", world.allFurniture.contains(target) { return ([], "\(target) は家具なので取れない。\(target) に置くなら place \(target) だけでよい") }
            var fits = things[target] != nil ? [target] : things.keys.filter { target.contains($0) || $0.contains(target) }
            if fits.isEmpty {  // a category such as "a drink": the one in this room first
                fits = things.pairs.filter { catalog[$0.key]?.category == target && $0.value != AtHomeWorld.hand }.map(\.key)
                let here = fits.filter { things[$0].flatMap(world.room(of:)) == world.room }
                if !here.isEmpty { fits = here }
            }
            guard fits.count == 1, let thing = fits.first, let place = things[thing] else {
                return ([], fits.isEmpty ? "\(target) がどこにあるか分からない" : "「\(target)」に当てはまる物が複数ある: \(fits.joined(separator: "、"))")
            }
            step.target = thing
            if step.action == "pick", place == AtHomeWorld.hand { return ([], "\(thing) はもう手に持っている") }
            if step.action == "pick", let held = world.holding { return ([], "手に \(held) を持っているので、ほかの物を取れない") }
            goal = place
        case "guide": goal = Self.halves(target).0
        default: break
        }
        if world.people[goal] != nil, people[goal] == nil { return ([], "\(goal) がどこにいるか分からない") }
        let room = people[goal]?.room ?? (goal == "floor" || goal == AtHomeWorld.hand ? world.room : world.room(of: goal))
        guard step.action != "move", let room, room != world.room else { return ([step], nil) }
        return ([AtHomeStep(action: "move", target: room, isAutomatic: true), step], nil)
    }

    /// Plans, acts and replans until the model says the request is done.
    mutating func run(think: RobotPlanner.Think, onEvent: (@Sendable (Event) async -> Void)? = nil) async throws -> (rounds: [Round], finished: Bool) {
        var rounds: [Round] = [], done: [String] = [], worked: Set<String> = [], failures: [String: Int] = [:]
        world.arrive()
        while rounds.count < task.maxRounds {
            try Task.checkCancellation()
            for item in world.news {
                done.append("（\(item.text)）")
                for key in item.known { people[key] = world.people[key] }
            }
            world.news = []
            let last = rounds.last
            let phase: Phase = last == nil ? .start : last?.error != nil ? .failed : .progress
            let options = options(phase, sameFailure: last?.error.flatMap { failures[$0] } ?? 0)
            await onEvent?(.thinking)
            let thought = try await think(system(), prompt(done, phase, options), grammar(options, phase))
            let (reason, plan, saysDone) = parse(thought.text)
            var round = Round(reason: reason, plan: plan, thought: thought)
            await onEvent?(.planned(round))
            done.append("（\(reason)）")
            var news = false, isFresh = false, hasAsked = false, isSkipping = false, did = false

            for (n, step) in plan.enumerated() {
                let talks = step.action == "say" || step.action == "ask"
                if talks, worked.contains(step.line) { continue }
                if step.action == "move", seen.contains(step.target), !isLost { continue }
                if isSkipping {  // the thing is already there
                    isSkipping = step.action != "place" && step.action != "give"
                    continue
                }
                if step.action == "pick", let next = plan[(n + 1)...].first(where: { ["pick", "place", "give"].contains($0.action) }),
                   next.action == "place", things[step.target] == next.target {
                    isSkipping = true
                    continue
                }
                if hasAsked, step.action != "ask" { break }  // an answer may change the rest
                if isFresh, talks || step.action == "guide" || step.action == "follow" || (step.action == "give" && step.target != task.boss) {
                    done.append("（初めての部屋を見たので、人に関わることは見えたものに合わせて考え直す）")
                    news = true
                    break
                }
                let (todo, problem) = expand(step)
                round.error = problem
                if let problem {
                    round.performed.append((step, problem))
                    await onEvent?(.performed(step, error: problem, world))
                }
                for action in todo {
                    try Task.checkCancellation()
                    round.error = world.perform(action)
                    isFresh = isFresh || !seen.contains(world.room)
                    if look(), action.action == "move" { news = true }
                    round.performed.append((action, round.error))
                    await onEvent?(.performed(action, error: round.error, world))
                    if round.error != nil { break }
                }
                if let error = round.error {
                    done.append("\(step.line) → 失敗。\(error)")
                    failures[error, default: 0] += 1
                    break
                }
                did = did || !worked.contains(step.line) || ["pick", "place", "give"].contains(step.action)
                worked.insert(step.line)
                if step.action == "ask" {
                    done.append("\(step.line) → 答え「\(world.answer(step.target))」")
                    look()
                    news = true
                    hasAsked = true
                    continue
                }
                done.append("\(step.line) → できた")
                if !world.news.isEmpty {
                    news = true
                    break
                }
            }
            rounds.append(round)
            isLost = round.error?.contains("見当たらない") ?? false
            repeats = did || round.error != nil ? 0 : repeats + 1
            if plan.isEmpty || repeats >= (task.isLong ? 3 : 2) { return (rounds, true) }
            guard round.error == nil else { continue }
            if Self.endings.contains(where: { reason.contains("判断: \($0)") }) { return (rounds, true) }
            // Walking alone never finishes a request, and long ones get one last look.
            if !news, saysDone, did, world.holding == nil, !task.isLong, plan.contains(where: { $0.action != "move" }) { return (rounds, true) }
        }
        return (rounds, false)
    }
}

/// The JSON of `POST /api/robot/athome`: body `task` (0…, from the library) and `seed`. `robot_sim/athome.py` scores the result.
enum AtHomeRunJSON {
    static func run(_ json: [String: Any], library: (facts: String, things: [String: AtHomeThing], tasks: [AtHomeTask]) = AtHomeTask.library, think: RobotPlanner.Think) async throws -> [String: Any] {
        let index = json["task"] as? Int ?? 0
        guard library.tasks.indices.contains(index) else { return ["error": "no such task", "tasks": library.tasks.count] }
        var planner = AtHomePlanner(task: library.tasks[index], facts: library.facts, catalog: library.things)
        let start = Date()
        let (rounds, finished) = try await planner.run(think: think)
        let end = planner.world
        return [
            "request": library.tasks[index].request, "finished": finished, "seconds": Date().timeIntervalSince(start),
            "rounds": rounds.map { round in
                [
                    "why": round.reason, "plan": round.plan.map(\.line), "error": round.error ?? "",
                    "tokens": round.thought.outputTokens, "prompt": round.thought.promptTokens, "ms": round.thought.promptMs + round.thought.generateMs,
                    "steps": round.performed.map { ["action": $0.step.action, "target": $0.step.target, "text": $0.step.text, "auto": $0.step.isAutomatic, "error": $0.error ?? ""] as [String: Any] },
                ] as [String: Any]
            },
            "end": [
                "things": end.things.pairs.map { [$0.key, $0.value] }, "closed": end.closed.sorted(), "folded": end.folded.sorted(), "log": end.log,
                "people": end.people.pairs.map { [$0.key, $0.value.room, $0.value.at ?? ""] },
            ] as [String: Any],
        ]
    }
}
