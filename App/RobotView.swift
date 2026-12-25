import SwiftUI

/// Runs `RobotPlanner` in the simulated home and publishes what happens, step by step.
@MainActor
final class RobotDemo: ObservableObject {
    enum Mishap: String, CaseIterable, Identifiable {
        case none = "なし", moved = "物と人が違う部屋にいる", slip = "つかみ損ねる", stuck = "冷蔵庫の扉が固い", blocked = "寝室に入れない"
        var id: String { rawValue }

        var world: RobotHomeSimulator.World {
            var world = RobotHomeSimulator.World.usual
            switch self {
            case .none: break
            case .moved:
                world.things = [
                    ("コップ", "寝室"), ("水のペットボトル", "冷蔵庫"), ("新聞", "寝室"), ("薬", "キッチン"), ("リモコン", "玄関"),
                    ("赤いタオル", "玄関"), ("青いタオル", "寝室"), ("りんご", "玄関"), ("段ボール箱", "玄関"),
                ]
                world.people = ["ユーザー": "リビング", "お母さん": "寝室", "ケン": "玄関"]
            case .slip: world.slips = Set(world.things.map(\.name))
            case .stuck: world.stuckFridge = 1
            case .blocked: world.blockedRooms = ["寝室"]
            }
            return world
        }
    }

    struct Entry: Identifiable {
        enum Kind { case thought, step, failure, result }
        let id = UUID()
        let kind: Kind
        let text: String
    }

    @Published var request = "新聞持ってきて"
    @Published var knowsLayout = true
    @Published var mishap = Mishap.none
    @Published private(set) var entries: [Entry] = []
    @Published private(set) var isRunning = false
    @Published private(set) var isThinking = false
    @Published private(set) var things: [(name: String, place: String)] = RobotHomeSimulator.World.usual.things
    @Published private(set) var people = RobotHomeSimulator.World.usual.people
    @Published private(set) var room = "リビング"
    @Published private(set) var holding: String?
    @Published private(set) var question: String?
    let rooms = RobotHomeSimulator().rooms

    private var task: Task<Void, Never>?
    private var pendingAnswer: CheckedContinuation<String, Never>?

    func run(brain: @escaping () async throws -> RobotPlanner.Think) {
        let request = request.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !isRunning, !request.isEmpty else { return }
        let usual = RobotHomeSimulator.World.usual
        let home = RobotHomeSimulator(world: mishap.world) { [weak self] question in
            await self?.ask(question) ?? RobotHomeSimulator.defaultAnswer
        }
        let told = knowsLayout ? (usual.things, usual.people) : nil
        entries = []
        isRunning = true
        show(home)
        task = Task { [weak self] in
            do {
                let outcome = try await RobotPlanner.run(request: request, told: told, body: home, think: brain()) { event in
                    await self?.handle(event, home: home)
                }
                self?.finish(outcome)
            } catch is CancellationError {
                self?.add(.result, "止めました")
            } catch {
                self?.add(.failure, error.localizedDescription)
            }
            self?.isRunning = false
            self?.isThinking = false
        }
    }

    func stop() {
        task?.cancel()
        answer("")
    }

    func answer(_ text: String) {
        question = nil
        pendingAnswer?.resume(returning: text.isEmpty ? RobotHomeSimulator.defaultAnswer : text)
        pendingAnswer = nil
    }

    private func ask(_ text: String) async -> String {
        await withCheckedContinuation { continuation in
            pendingAnswer = continuation
            question = text
        }
    }

    private func handle(_ event: RobotPlanner.Event, home: RobotHomeSimulator) async {
        switch event {
        case .thinking: isThinking = true
        case .planned(let round):
            isThinking = false
            let seconds = (round.thought.promptMs + round.thought.generateMs) / 1000
            add(.thought, "\(round.reason)\n→ \(round.judgement)（\(String(format: "%.1f", seconds))秒）")
        case .performed(let done):
            show(home)
            add(done.error == nil ? .step : .failure, Self.label(done.step) + (done.error.map { "\n失敗: \($0)" } ?? ""))
            // Slow enough to follow on the map.
            try? await Task.sleep(nanoseconds: 450_000_000)
        }
    }

    private func finish(_ outcome: RobotPlanner.Outcome) {
        let thinking = outcome.rounds.reduce(0) { $0 + $1.thought.promptMs + $1.thought.generateMs } / 1000
        let state = outcome.finished ? "終わりました" : "\(RobotPlanner.maxRounds)回考えても終わりませんでした"
        add(.result, "\(state)（考えた回数 \(outcome.rounds.count)回、合計 \(String(format: "%.1f", thinking))秒）")
    }

    private func show(_ home: RobotHomeSimulator) {
        let now = home.record
        things = now.things
        people = now.people
        room = now.room
        holding = now.holding
    }

    private func add(_ kind: Entry.Kind, _ text: String) { entries.append(Entry(kind: kind, text: text)) }

    private static func label(_ step: RobotStep) -> String {
        switch step.action {
        case .move: "\(step.target)へ移動"
        case .open: "\(step.target)を開ける"
        case .close: "\(step.target)を閉める"
        case .pick: "\(step.target)を取る"
        case .put: "\(step.target)に置く"
        case .give: "\(step.target)に渡す"
        case .say: "\(step.target)に「\(step.text)」"
        case .ask: "質問「\(step.text)」"
        }
    }
}

/// The same for the RoboCup@Home tasks.
@MainActor
final class AtHomeDemo: ObservableObject {
    @Published var taskID = 0 { didSet { reset() } }
    @Published var request = ""
    @Published private(set) var entries: [RobotDemo.Entry] = []
    @Published private(set) var isRunning = false
    @Published private(set) var isThinking = false
    @Published private(set) var world: AtHomeWorld?
    let tasks = AtHomeTask.library.tasks
    private var work: Task<Void, Never>?

    init() { reset() }

    var kinds: [String] { tasks.reduce(into: []) { if !$0.contains($1.kind) { $0.append($1.kind) } } }

    private func reset() {
        guard !isRunning, tasks.indices.contains(taskID) else { return }
        request = tasks[taskID].request
        world = tasks[taskID].world
        entries = []
    }

    func run(brain: @escaping () async throws -> RobotPlanner.Think) {
        let text = request.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !isRunning, !text.isEmpty, tasks.indices.contains(taskID) else { return }
        var task = tasks[taskID]
        task.request = text
        world = task.world
        entries = []
        isRunning = true
        work = Task { [weak self] in
            do {
                var planner = AtHomePlanner(task: task, facts: AtHomeTask.library.facts, catalog: AtHomeTask.library.things)
                let (rounds, finished) = try await planner.run(think: brain()) { event in await self?.handle(event) }
                let seconds = rounds.reduce(0) { $0 + $1.thought.promptMs + $1.thought.generateMs } / 1000
                self?.add(.result, "\(finished ? "終わりました" : "\(task.maxRounds)回考えても終わりませんでした")（考えた回数 \(rounds.count)回、合計 \(String(format: "%.1f", seconds))秒）")
            } catch is CancellationError {
                self?.add(.result, "止めました")
            } catch {
                self?.add(.failure, error.localizedDescription)
            }
            self?.isRunning = false
            self?.isThinking = false
        }
    }

    func stop() { work?.cancel() }

    private func add(_ kind: RobotDemo.Entry.Kind, _ text: String) { entries.append(.init(kind: kind, text: text)) }

    private func handle(_ event: AtHomePlanner.Event) async {
        switch event {
        case .thinking: isThinking = true
        case .planned(let round):
            isThinking = false
            add(.thought, "\(round.reason)（\(String(format: "%.1f", (round.thought.promptMs + round.thought.generateMs) / 1000))秒）")
        case .performed(let step, let error, let now):
            world = now
            add(error == nil ? .step : .failure, Self.label(step) + (error.map { "\n失敗: \($0)" } ?? ""))
            try? await Task.sleep(nanoseconds: 450_000_000)
        }
    }

    private static func label(_ step: AtHomeStep) -> String {
        let (first, second) = AtHomePlanner.halves(step.target)
        return switch step.action {
        case "move": "\(first)へ移動"
        case "open": "\(first)を開ける"
        case "close": "\(first)を閉める"
        case "pick": "\(first)を取る"
        case "place": "\(first)に置く"
        case "give": "\(first)に渡す"
        case "guide": "\(first)を\(second)へ案内"
        case "follow": "\(first)について行く"
        case "fold": "\(first)をたたむ"
        case "ask": "\(first)に質問「\(step.text)」"
        default: "\(first)に「\(step.text)」"
        }
    }
}

struct RobotView: View {
    enum Arena: String, CaseIterable, Identifiable {
        case home = "いつもの家", atHome = "RoboCup@Home"
        var id: String { rawValue }
    }

    @ObservedObject var probe: AudioProbe
    @StateObject private var demo = RobotDemo()
    @StateObject private var atHome = AtHomeDemo()
    @AppStorage("robot.environment") private var environment = Arena.home
    @State private var reply = ""
    @FocusState private var isTyping: Bool

    var body: some View {
        List {
            Section {
                Picker("環境", selection: $environment) {
                    ForEach(Arena.allCases) { Text($0.rawValue).tag($0) }
                }
                .pickerStyle(.segmented)
                .disabled(demo.isRunning || atHome.isRunning)
            }
            switch environment {
            case .home: homeSections
            case .atHome: atHomeSections
            }
        }
        .navigationTitle("ロボット")
        .navigationBarTitleDisplayMode(.inline)
    }

    @ViewBuilder
    private var atHomeSections: some View {
        Section {
            LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible())], spacing: 8) {
                if let world = atHome.world { ForEach(world.rooms, id: \.self) { arenaCard($0, world) } }
            }
            .listRowInsets(EdgeInsets(top: 8, leading: 8, bottom: 8, trailing: 8))
        } footer: {
            Text("ロボット競技会RoboCup@Homeの2026年の競技から、行動計画と会話の部分を試します。つかむ・見分ける・移動する動作は、必ず成功するものとしています。")
        }

        Section("競技") {
            Picker("問題", selection: $atHome.taskID) {
                ForEach(atHome.kinds, id: \.self) { kind in
                    Section(kind) {
                        ForEach(atHome.tasks.filter { $0.kind == kind }) { Text("\($0.id + 1). \($0.request)").lineLimit(2).tag($0.id) }
                    }
                }
            }
            .pickerStyle(.navigationLink)
            .disabled(atHome.isRunning)
            TextField("依頼（英語）", text: $atHome.request, axis: .vertical)
                .focused($isTyping)
                .disabled(atHome.isRunning)
            runButton(isRunning: atHome.isRunning, stop: atHome.stop) {
                atHome.run { try await probe.robotBrain(maxTokens: AtHomePlanner.maxOutputTokens) }
            }
        }

        entrySection(atHome.entries, isThinking: atHome.isThinking)
    }

    @ViewBuilder
    private func runButton(isRunning: Bool, stop: @escaping () -> Void, run: @escaping () -> Void) -> some View {
        Button {
            isTyping = false
            if isRunning { stop() } else { run() }
        } label: {
            Label(isRunning ? "止める" : "動かす", systemImage: isRunning ? "stop.fill" : "play.fill").frame(maxWidth: .infinity)
        }
        .disabled(!isRunning && probe.loadedModelID == nil)
        if probe.loadedModelID == nil {
            Text("「モデル」タブでLLMをロードすると動かせます").font(.caption).foregroundStyle(.secondary)
        }
    }

    @ViewBuilder
    private func entrySection(_ entries: [RobotDemo.Entry], isThinking: Bool) -> some View {
        if !entries.isEmpty || isThinking {
            Section("考えと行動") {
                ForEach(entries) { entry in
                    Label { Text(entry.text).font(.subheadline) } icon: { icon(entry.kind) }
                }
                if isThinking {
                    HStack(spacing: 8) {
                        ProgressView()
                        Text("考えています…").font(.subheadline).foregroundStyle(.secondary)
                    }
                }
            }
        }
    }

    private func arenaCard(_ name: String, _ world: AtHomeWorld) -> some View {
        let places = (world.furniture.first { $0.room == name }?.places ?? []) + [name, "\(name) floor"]
        let isHere = world.room == name
        return VStack(alignment: .leading, spacing: 4) {
            Text(name).font(.subheadline.weight(.semibold))
            if isHere {
                Label(world.holding.map { "\($0) を持っている" } ?? "ロボット", systemImage: "figure.walk")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(Color.accentColor)
            }
            ForEach(world.people.pairs.filter { $0.value.room == name }, id: \.key) { key, person in
                let holds = world.things.pairs.filter { $0.value == key }.map(\.key)
                Label("\(key)（\(person.at ?? person.pose)）" + (holds.isEmpty ? "" : ": \(holds.joined(separator: "、"))"), systemImage: "person.fill").font(.caption)
            }
            ForEach(places, id: \.self) { place in
                let here = world.things.pairs.filter { $0.value == place }.map(\.key)
                if !here.isEmpty { Text("\(place): \(here.joined(separator: "、"))").font(.caption).foregroundStyle(.secondary) }
            }
            Spacer(minLength: 0)
        }
        .frame(maxWidth: .infinity, minHeight: 104, alignment: .topLeading)
        .padding(10)
        .background(isHere ? Color.accentColor.opacity(0.16) : Color(.secondarySystemFill), in: RoundedRectangle(cornerRadius: 10))
        .accessibilityElement(children: .combine)
    }

    @ViewBuilder
    private var homeSections: some View {
        Section {
            LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible())], spacing: 8) {
                ForEach(demo.rooms, id: \.self, content: roomCard)
            }
            .listRowInsets(EdgeInsets(top: 8, leading: 8, bottom: 8, trailing: 8))
        } footer: {
            Text("小さな家の中で、いまロード中のLLMがロボットの行動計画を立てます。失敗したら原因を考えて計画を立て直します。")
        }

        Section("頼みごと") {
            TextField("例: 冷蔵庫のお水をケンに渡して", text: $demo.request, axis: .vertical)
                .focused($isTyping)
                .disabled(demo.isRunning)
            Toggle("物と人の場所を教えておく", isOn: $demo.knowsLayout).disabled(demo.isRunning)
            Picker("想定外の出来事", selection: $demo.mishap) {
                ForEach(RobotDemo.Mishap.allCases) { Text($0.rawValue).tag($0) }
            }
            .disabled(demo.isRunning)
            runButton(isRunning: demo.isRunning, stop: demo.stop) { demo.run { try await probe.robotBrain() } }
        }

        if let question = demo.question {
            Section("ロボットからの質問") {
                Text(question)
                TextField("答え（空なら「分からない」）", text: $reply)
                Button("答える") {
                    demo.answer(reply)
                    reply = ""
                }
            }
        }

        entrySection(demo.entries, isThinking: demo.isThinking)
    }

    private func roomCard(_ name: String) -> some View {
        let isHere = demo.room == name
        let people = demo.people.filter { $0.value == name }.keys.sorted()
        let things = demo.things.filter { $0.place == name || (name == "キッチン" && $0.place == "冷蔵庫") }
        return VStack(alignment: .leading, spacing: 4) {
            Text(name).font(.subheadline.weight(.semibold))
            if isHere {
                Label(demo.holding.map { "\($0)を持っている" } ?? "ロボット", systemImage: "figure.walk")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(Color.accentColor)
            }
            ForEach(people, id: \.self) { person in
                let gifts = demo.things.filter { $0.place == person }.map(\.name)
                Label(person + (gifts.isEmpty ? "" : "（\(gifts.joined(separator: "、"))）"), systemImage: "person.fill").font(.caption)
            }
            if !things.isEmpty {
                Text(things.map { $0.place == "冷蔵庫" ? "\($0.name)（冷蔵庫）" : $0.name }.joined(separator: "、"))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer(minLength: 0)
        }
        .frame(maxWidth: .infinity, minHeight: 104, alignment: .topLeading)
        .padding(10)
        .background(isHere ? Color.accentColor.opacity(0.16) : Color(.secondarySystemFill), in: RoundedRectangle(cornerRadius: 10))
        .accessibilityElement(children: .combine)
    }

    @ViewBuilder
    private func icon(_ kind: RobotDemo.Entry.Kind) -> some View {
        switch kind {
        case .thought: Image(systemName: "brain").foregroundStyle(.purple)
        case .step: Image(systemName: "checkmark.circle").foregroundStyle(.green)
        case .failure: Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
        case .result: Image(systemName: "flag.checkered").foregroundStyle(.primary)
        }
    }
}
