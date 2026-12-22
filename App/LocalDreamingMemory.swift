import Combine
import Foundation

// MARK: - Data Models (Anthropic 4-Layer + nanobot Durability + OpenAI Time-Aware + OpenClaw Safety)

enum DreamMemoryCategory: String, Codable, CaseIterable, Sendable {
    case userProfile = "user_profile"
    case preference = "preference"
    case plan = "plan"
    case episode = "episode"
    case style = "style"

    var sectionTitleJA: String {
        switch self {
        case .userProfile: return "基本プロフィール"
        case .preference: return "好み・関心事"
        case .plan: return "予定・進行中の話題"
        case .episode: return "過去の出来事・文脈"
        case .style: return "好みの会話スタイル・制約"
        }
    }
}

enum DreamMemoryDurability: String, Codable, Sendable {
    case permanent
    case durable
    case ephemeral
}

enum DreamMemorySource: String, Codable, Sendable {
    case userStated = "user_stated"
    case inferred = "inferred"
}

enum DreamMemoryStatus: String, Codable, Sendable {
    case active
    case superseded
    case deleted
}

struct DreamMemoryNote: Codable, Identifiable, Equatable, Sendable {
    let id: String
    var category: DreamMemoryCategory
    var durability: DreamMemoryDurability
    var source: DreamMemorySource
    var content: String
    var observedAt: String
    var reviewAfter: String?
    var status: DreamMemoryStatus
    var supersedesId: String?
}

struct DreamTranscriptEntry: Codable, Sendable {
    let id: String
    let timestamp: TimeInterval
    let dateString: String
    let user: String
    let assistant: String
}

struct DreamingRunResult: Sendable {
    let added: Int
    let updated: Int
    let deleted: Int
    let processedTurns: Int
    let message: String
    let succeeded: Bool
}

// MARK: - LLM Reconcile Output Schema

private struct DreamingLLMOutput: Decodable {
    struct Operation: Decodable {
        let op: String
        let target_id: String?
        let category: String?
        let durability: String?
        let source: String?
        let content: String?
        let review_after: String?
    }
    let operations: [Operation]
}

// MARK: - Local Dreaming Manager

@MainActor
final class LocalDreamingMemoryManager: ObservableObject {
    static let shared = LocalDreamingMemoryManager()
    static let autoDreamingKey = "dreaming.autoEnabled"
    static let lastDreamedTimestampKey = "dreaming.lastDreamedTimestamp"
    static let lastDreamSummaryKey = "dreaming.lastSummary"

    @Published private(set) var notes: [DreamMemoryNote] = []
    @Published private(set) var pendingTranscriptCount: Int = 0
    @Published private(set) var isDreaming: Bool = false
    @Published private(set) var lastDreamStatus: String = ""
    @Published private(set) var backupCount: Int = 0
    @Published var isAutoDreamingEnabled: Bool {
        didSet {
            UserDefaults.standard.set(isAutoDreamingEnabled, forKey: Self.autoDreamingKey)
        }
    }

    private let fm = FileManager.default
    private let maxActiveNotes = 40
    private let maxRenderedChars = 1100

    private var baseDirectory: URL {
        let docs = fm.urls(for: .documentDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSTemporaryDirectory())
        let dir = docs.appendingPathComponent("LocalDreaming", isDirectory: true)
        try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private var transcriptsURL: URL { baseDirectory.appendingPathComponent("transcripts.jsonl") }
    private var notesURL: URL { baseDirectory.appendingPathComponent("memory_notes.json") }
    private var dreamLogURL: URL { baseDirectory.appendingPathComponent("dream_log.md") }
    private var backupsDirURL: URL {
        let dir = baseDirectory.appendingPathComponent("backups", isDirectory: true)
        try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private init() {
        let defaults = UserDefaults.standard
        if defaults.object(forKey: Self.autoDreamingKey) == nil {
            defaults.set(true, forKey: Self.autoDreamingKey)
        }
        self.isAutoDreamingEnabled = defaults.bool(forKey: Self.autoDreamingKey)
        self.lastDreamStatus = defaults.string(forKey: Self.lastDreamSummaryKey) ?? "未実行"
        loadNotesFromDisk()
        refreshCounts()
    }

    var activeNotes: [DreamMemoryNote] {
        notes.filter { $0.status == .active }
    }

    /// Returns the most recent persisted conversation turns across all sessions (survives conversation reset).
    func recentTranscripts(limit: Int = 50) -> [DreamTranscriptEntry] {
        guard let text = try? String(contentsOf: transcriptsURL, encoding: .utf8) else { return [] }
        let decoder = JSONDecoder()
        var all: [DreamTranscriptEntry] = []
        for line in text.split(separator: "\n") {
            guard let data = line.data(using: .utf8),
                  let entry = try? decoder.decode(DreamTranscriptEntry.self, from: data) else { continue }
            all.append(entry)
        }
        return Array(all.suffix(max(1, min(200, limit))))
    }

    // MARK: - Layer 1: Append-Only Transcripts (Separate from Summaries)

    func recordTurn(user: String, assistant: String) {
        let trimmedUser = user.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedAssistant = assistant.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedUser.isEmpty || !trimmedAssistant.isEmpty else { return }

        let now = Date()
        let entry = DreamTranscriptEntry(
            id: "t_\(Int(now.timeIntervalSince1970))_\(UUID().uuidString.prefix(6))",
            timestamp: now.timeIntervalSince1970,
            dateString: Self.dateFormatter.string(from: now),
            user: String(trimmedUser.prefix(600)),
            assistant: String(trimmedAssistant.prefix(600))
        )
        guard let lineData = try? JSONEncoder().encode(entry),
              let line = String(data: lineData, encoding: .utf8) else { return }

        let payload = Data((line + "\n").utf8)
        if fm.fileExists(atPath: transcriptsURL.path),
           let handle = try? FileHandle(forWritingTo: transcriptsURL) {
            defer { try? handle.close() }
            _ = try? handle.seekToEnd()
            try? handle.write(contentsOf: payload)
        } else {
            try? payload.write(to: transcriptsURL, options: .atomic)
        }
        refreshCounts()
    }

    // MARK: - Layer 2 & 3: Dreaming Pipeline (Extract -> Classify -> Reconcile -> Validate -> Backup -> Commit)

    func runDreaming(
        using languageModel: LocalLanguageModel,
        reason: String,
        minPendingTurns: Int = 1
    ) async -> DreamingRunResult {
        guard !isDreaming else {
            return DreamingRunResult(added: 0, updated: 0, deleted: 0, processedTurns: 0, message: "Dreaming 実行中です", succeeded: false)
        }
        guard await languageModel.isSessionLoaded() else {
            return DreamingRunResult(added: 0, updated: 0, deleted: 0, processedTurns: 0, message: "LLMモデルが未ロードです", succeeded: false)
        }

        let pending = loadPendingTranscripts(limit: 18)
        guard pending.count >= minPendingTurns else {
            return DreamingRunResult(added: 0, updated: 0, deleted: 0, processedTurns: 0, message: "未整理の会話ログがありません", succeeded: true)
        }

        isDreaming = true
        lastDreamStatus = "記憶を整理中（Dreaming: \(pending.count)ターン）..."
        defer { isDreaming = false }

        let today = Self.dateFormatter.string(from: Date())
        let prompt = buildDreamingPrompt(today: today, activeNotes: activeNotes, transcripts: pending)
        let system = """
        あなたはAIエージェントの長期記憶管理システム（Dreamingエンジン）です。
        必ず指定されたJSONオブジェクトのみを出力し、前置き・解説・コードブロック以外の余分なテキストは出力しないでください。
        """

        do {
            let rawOutput = try await languageModel.generateAuxiliaryText(
                prompt: prompt,
                system: system,
                maxTokens: 768
            )
            guard let parsed = parseLLMOutput(rawOutput) else {
                let msg = "Dreaming: 出力JSONの解析に失敗したため既存記憶を保護しました"
                updateLastStatus(msg)
                return DreamingRunResult(added: 0, updated: 0, deleted: 0, processedTurns: pending.count, message: msg, succeeded: false)
            }

            let applyResult = validateAndCommit(
                operations: parsed.operations,
                today: today,
                processedTurns: pending.count,
                latestTimestamp: pending.last?.timestamp ?? Date().timeIntervalSince1970,
                reason: reason
            )
            updateLastStatus(applyResult.message)
            return applyResult
        } catch {
            let msg = "Dreaming失敗: \(error.localizedDescription)"
            updateLastStatus(msg)
            return DreamingRunResult(added: 0, updated: 0, deleted: 0, processedTurns: 0, message: msg, succeeded: false)
        }
    }

    // MARK: - User Inspection, Edit, Delete, Rollback

    func deleteNote(id: String) {
        saveBackupSnapshot()
        if let idx = notes.firstIndex(where: { $0.id == id }) {
            notes[idx].status = .deleted
            persistNotesAndSyncInjectedContext()
            updateLastStatus("記憶を削除しました")
        }
    }

    func updateNoteContent(id: String, newContent: String) {
        let trimmed = newContent.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        saveBackupSnapshot()
        if let idx = notes.firstIndex(where: { $0.id == id }) {
            notes[idx].content = trimmed
            notes[idx].source = .userStated
            persistNotesAndSyncInjectedContext()
            updateLastStatus("記憶を手動更新しました")
        }
    }

    func restoreLatestBackup() -> Bool {
        let files = listBackupFilesSortedNewestFirst()
        guard let latest = files.first,
              let data = try? Data(contentsOf: latest),
              let restored = try? JSONDecoder().decode([DreamMemoryNote].self, from: data) else {
            return false
        }
        notes = restored
        persistNotesAndSyncInjectedContext()
        try? fm.removeItem(at: latest)
        refreshCounts()
        updateLastStatus("直前のバックアップから記憶を復元しました")
        return true
    }

    func renderInjectedMarkdown() -> String {
        let active = activeNotes
        guard !active.isEmpty else { return "" }

        var sections: [String] = []
        for cat in DreamMemoryCategory.allCases {
            let items = active.filter { $0.category == cat }
            guard !items.isEmpty else { continue }
            var lines = ["## \(cat.sectionTitleJA)"]
            for note in items {
                let tag = note.source == .inferred ? "（推測）" : ""
                let dateMeta = note.reviewAfter.map { " [予定:\($0)]" } ?? ""
                lines.append("- \(note.content)\(tag)\(dateMeta)")
            }
            sections.append(lines.joined(separator: "\n"))
        }

        let joined = sections.joined(separator: "\n")
        if joined.count <= maxRenderedChars {
            return joined
        }
        return String(joined.prefix(maxRenderedChars)) + "\n..."
    }

    // MARK: - Prompt Construction

    private func buildDreamingPrompt(
        today: String,
        activeNotes: [DreamMemoryNote],
        transcripts: [DreamTranscriptEntry]
    ) -> String {
        let existingBlock: String
        if activeNotes.isEmpty {
            existingBlock = "（現在登録されている記憶はありません）"
        } else {
            existingBlock = activeNotes.map { n in
                let rev = n.reviewAfter.map { ", review_after=\($0)" } ?? ""
                return "- id=\(n.id) [\(n.category.rawValue)|\(n.durability.rawValue)|\(n.source.rawValue)|observed=\(n.observedAt)\(rev)]: \(n.content)"
            }.joined(separator: "\n")
        }

        let transcriptBlock = transcripts.map { t in
            "[\(t.dateString)] User: \(t.user)\nAssistant: \(t.assistant)"
        }.joined(separator: "\n---\n")

        return """
        今日の日付: \(today)

        【現在の長期記憶（Memory Notes）】
        \(existingBlock)

        【未整理の新しい会話ログ（Transcripts）】
        \(transcriptBlock)

        【タスク】
        会話ログから「今後の会話でユーザーに適応するために覚えておくべき事実・好み・予定・呼び方・制約」だけを抽出し、現在の長期記憶に対する差分操作（ADD / UPDATE / DELETE）をJSONで出力してください。

        【厳守ルール】
        1. 一過性の雑談・挨拶・その場限りの質問は絶対に保存しない（変更不要なら {"operations":[]} を返す）。
        2. User の発言と Assistant の発言の主語を絶対に混同しない。ユーザー個人の属性・好み・予定（user_profile/preference/plan/style）は User 自身の発言を根拠にする。AI とのやり取りで生まれた共有エピソードや約束（episode）を記録する場合は「AIが〜を提案し、一緒に〜する話になった」のように主語を明記する。
        3. ユーザーが明言した事実には source="user_stated"、文脈からの推測には source="inferred" を付ける。推測を確定事実として書かない。
        4. 予定（category="plan"）は今日の日付(\(today))を過ぎただけで勝手に「完了した」と断定しない。本人が実行報告した場合のみ UPDATE する。
        5. 既存の記憶と重複する場合は ADD しない。訂正・最新化が必要な場合は既存 id を target_id に指定して UPDATE する。
        6. 矛盾して完全に不要になった古い記憶は target_id を指定して DELETE する。
        7. content は簡潔な日本語の1文（60文字以内）にする。

        【出力JSON形式（この形式のみ出力）】
        {
          "operations": [
            {
              "op": "ADD" | "UPDATE" | "DELETE",
              "target_id": "既存id（UPDATE/DELETE時のみ）",
              "category": "user_profile" | "preference" | "plan" | "episode" | "style",
              "durability": "permanent" | "durable" | "ephemeral",
              "source": "user_stated" | "inferred",
              "content": "記憶する簡潔な1文",
              "review_after": "YYYY-MM-DD または null"
            }
          ]
        }
        """
    }

    // MARK: - Parsing, Validation, Backup & Commit

    private func parseLLMOutput(_ raw: String) -> DreamingLLMOutput? {
        var cleaned = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if let start = cleaned.firstIndex(of: "{"), let end = cleaned.lastIndex(of: "}") , start <= end {
            cleaned = String(cleaned[start...end])
        }
        guard let data = cleaned.data(using: .utf8) else { return nil }
        return try? JSONDecoder().decode(DreamingLLMOutput.self, from: data)
    }

    private func validateAndCommit(
        operations: [DreamingLLMOutput.Operation],
        today: String,
        processedTurns: Int,
        latestTimestamp: TimeInterval,
        reason: String
    ) -> DreamingRunResult {
        let previousActiveCount = activeNotes.count
        let requestedDeletes = operations.filter { $0.op.uppercased() == "DELETE" }.count

        // Safety gate (OpenClaw-inspired): reject suspicious mass deletion (>50% when >=4 notes exist).
        if previousActiveCount >= 4 && requestedDeletes * 2 > previousActiveCount {
            UserDefaults.standard.set(latestTimestamp, forKey: Self.lastDreamedTimestampKey)
            refreshCounts()
            return DreamingRunResult(
                added: 0,
                updated: 0,
                deleted: 0,
                processedTurns: processedTurns,
                message: "安全ガード: 大量削除(\(requestedDeletes)/\(previousActiveCount)件)を検知したため変更を保留しました",
                succeeded: false
            )
        }

        if operations.isEmpty {
            UserDefaults.standard.set(latestTimestamp, forKey: Self.lastDreamedTimestampKey)
            refreshCounts()
            return DreamingRunResult(
                added: 0,
                updated: 0,
                deleted: 0,
                processedTurns: processedTurns,
                message: "整理完了（\(processedTurns)ターン確認・更新なし）",
                succeeded: true
            )
        }

        saveBackupSnapshot()

        var added = 0
        var updated = 0
        var deleted = 0
        var logLines: [String] = ["## \(today) (\(reason), \(processedTurns)ターン)"]

        for op in operations {
            let kind = op.op.uppercased()
            switch kind {
            case "ADD":
                guard let content = op.content?.trimmingCharacters(in: .whitespacesAndNewlines),
                      !content.isEmpty, content.count <= 140 else { continue }
                // Prevent exact or near-exact duplicate addition
                if activeNotes.contains(where: { $0.content == content }) { continue }
                let note = DreamMemoryNote(
                    id: nextNoteID(),
                    category: DreamMemoryCategory(rawValue: op.category ?? "") ?? .episode,
                    durability: DreamMemoryDurability(rawValue: op.durability ?? "") ?? .durable,
                    source: DreamMemorySource(rawValue: op.source ?? "") ?? .userStated,
                    content: content,
                    observedAt: today,
                    reviewAfter: normalizedDateOrNil(op.review_after),
                    status: .active,
                    supersedesId: nil
                )
                notes.append(note)
                added += 1
                logLines.append("- [ADD] \(note.id): \(note.content)")

            case "UPDATE":
                guard let targetId = op.target_id,
                      let idx = notes.firstIndex(where: { $0.id == targetId && $0.status == .active }),
                      let content = op.content?.trimmingCharacters(in: .whitespacesAndNewlines),
                      !content.isEmpty, content.count <= 140 else { continue }
                let oldContent = notes[idx].content
                notes[idx].status = .superseded
                let newNote = DreamMemoryNote(
                    id: nextNoteID(),
                    category: DreamMemoryCategory(rawValue: op.category ?? "") ?? notes[idx].category,
                    durability: DreamMemoryDurability(rawValue: op.durability ?? "") ?? notes[idx].durability,
                    source: DreamMemorySource(rawValue: op.source ?? "") ?? notes[idx].source,
                    content: content,
                    observedAt: today,
                    reviewAfter: normalizedDateOrNil(op.review_after) ?? notes[idx].reviewAfter,
                    status: .active,
                    supersedesId: targetId
                )
                notes.append(newNote)
                updated += 1
                logLines.append("- [UPDATE] \(targetId) -> \(newNote.id): 「\(oldContent)」→「\(content)」")

            case "DELETE":
                guard let targetId = op.target_id,
                      let idx = notes.firstIndex(where: { $0.id == targetId && $0.status == .active }) else { continue }
                let oldContent = notes[idx].content
                notes[idx].status = .deleted
                deleted += 1
                logLines.append("- [DELETE] \(targetId): \(oldContent)")

            default:
                continue
            }
        }

        // Enforce active note cap by retiring oldest ephemeral notes first.
        let overflow = activeNotes.count - maxActiveNotes
        if overflow > 0 {
            let candidates = notes.indices.filter { notes[$0].status == .active }
                .sorted { a, b in
                    let rankA = notes[a].durability == .ephemeral ? 0 : (notes[a].durability == .durable ? 1 : 2)
                    let rankB = notes[b].durability == .ephemeral ? 0 : (notes[b].durability == .durable ? 1 : 2)
                    if rankA != rankB { return rankA < rankB }
                    return notes[a].observedAt < notes[b].observedAt
                }
            for idx in candidates.prefix(overflow) {
                notes[idx].status = .superseded
            }
        }

        UserDefaults.standard.set(latestTimestamp, forKey: Self.lastDreamedTimestampKey)
        persistNotesAndSyncInjectedContext()
        appendDreamLog(logLines.joined(separator: "\n") + "\n\n")
        refreshCounts()

        let msg = "Dreaming完了: +\(added)追加 / \(updated)更新 / -\(deleted)削除（\(processedTurns)ターン処理）"
        return DreamingRunResult(added: added, updated: updated, deleted: deleted, processedTurns: processedTurns, message: msg, succeeded: true)
    }

    // MARK: - Persistence Helpers

    private func loadNotesFromDisk() {
        guard let data = try? Data(contentsOf: notesURL),
              let decoded = try? JSONDecoder().decode([DreamMemoryNote].self, from: data) else {
            notes = []
            return
        }
        notes = decoded
    }

    private func persistNotesAndSyncInjectedContext() {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        if let data = try? encoder.encode(notes) {
            try? data.write(to: notesURL, options: .atomic)
        }
        let rendered = renderInjectedMarkdown()
        if !rendered.isEmpty || !notes.isEmpty {
            UserDefaults.standard.set(rendered, forKey: "character.longTermMemory")
        }
    }

    private func loadPendingTranscripts(limit: Int) -> [DreamTranscriptEntry] {
        guard let text = try? String(contentsOf: transcriptsURL, encoding: .utf8) else { return [] }
        let lastTS = UserDefaults.standard.double(forKey: Self.lastDreamedTimestampKey)
        let decoder = JSONDecoder()
        var pending: [DreamTranscriptEntry] = []
        for line in text.split(separator: "\n") {
            guard let data = line.data(using: .utf8),
                  let entry = try? decoder.decode(DreamTranscriptEntry.self, from: data) else { continue }
            if entry.timestamp > lastTS {
                pending.append(entry)
            }
        }
        if pending.count > limit {
            return Array(pending.suffix(limit))
        }
        return pending
    }

    private func saveBackupSnapshot() {
        guard !notes.isEmpty,
              let data = try? JSONEncoder().encode(notes) else { return }
        let ts = Int(Date().timeIntervalSince1970)
        let file = backupsDirURL.appendingPathComponent("memory_notes_\(ts).json")
        try? data.write(to: file, options: .atomic)

        // Keep latest 10 backups
        let all = listBackupFilesSortedNewestFirst()
        if all.count > 10 {
            for old in all.dropFirst(10) {
                try? fm.removeItem(at: old)
            }
        }
        refreshCounts()
    }

    private func listBackupFilesSortedNewestFirst() -> [URL] {
        let items = (try? fm.contentsOfDirectory(at: backupsDirURL, includingPropertiesForKeys: [.contentModificationDateKey])) ?? []
        return items.filter { $0.pathExtension == "json" }.sorted { $0.lastPathComponent > $1.lastPathComponent }
    }

    private func appendDreamLog(_ text: String) {
        let data = Data(text.utf8)
        if fm.fileExists(atPath: dreamLogURL.path),
           let handle = try? FileHandle(forWritingTo: dreamLogURL) {
            defer { try? handle.close() }
            _ = try? handle.seekToEnd()
            try? handle.write(contentsOf: data)
        } else {
            try? data.write(to: dreamLogURL, options: .atomic)
        }
    }

    private func refreshCounts() {
        pendingTranscriptCount = loadPendingTranscripts(limit: 500).count
        backupCount = listBackupFilesSortedNewestFirst().count
    }

    private func updateLastStatus(_ msg: String) {
        lastDreamStatus = msg
        UserDefaults.standard.set(msg, forKey: Self.lastDreamSummaryKey)
    }

    private func nextNoteID() -> String {
        let maxNum = notes.compactMap { note -> Int? in
            guard note.id.hasPrefix("m_") else { return nil }
            return Int(note.id.dropFirst(2))
        }.max() ?? 0
        return String(format: "m_%03d", maxNum + 1)
    }

    private func normalizedDateOrNil(_ raw: String?) -> String? {
        guard let s = raw?.trimmingCharacters(in: .whitespacesAndNewlines),
              !s.isEmpty, s.lowercased() != "null", s.count == 10 else { return nil }
        return s
    }

    private static let dateFormatter: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd"
        return f
    }()
}
