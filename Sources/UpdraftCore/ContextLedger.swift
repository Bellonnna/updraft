import Foundation

/// The single local source of truth for conversational context. Each model gets a *view* of it:
/// the realtime model gets a short summary on (re)connect and can page older history on demand;
/// executors get goal + excerpt. Nothing here leaves the machine unless a view is sent.
public actor ContextLedger {
    public struct Turn: Sendable, Codable, Equatable {
        public let role: String      // "user" | "assistant"
        public let text: String
        public let at: Date
    }

    public struct Note: Sendable, Codable, Equatable {
        public var key: String
        public var text: String
        public var updatedAt: Date
    }

    private struct TaskLine { var goal: String; var state: TaskState; var at: Date }

    private var turns: [Turn] = []
    private var tasks: [TaskID: TaskLine] = [:]
    private var notes: [String: Note] = [:]
    private let maxTurns: Int
    private let notesURL: URL?

    /// Notes persist across sessions (0600) when `notesURL` is set; turns stay in memory only.
    public init(notesURL: URL? = nil, maxTurns: Int = 400) {
        self.notesURL = notesURL
        self.maxTurns = maxTurns
        if let notesURL, let data = try? Data(contentsOf: notesURL),
           let saved = try? JSONDecoder().decode([String: Note].self, from: data) {
            notes = saved
        }
    }

    // MARK: Recording

    public func record(role: String, text: String, at: Date = Date()) {
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty else { return }
        // Providers sometimes emit the same final transcript twice.
        if let last = turns.last, last.role == role, last.text == t { return }
        turns.append(Turn(role: role, text: t, at: at))
        if turns.count > maxTurns { turns.removeFirst(turns.count - maxTurns) }
    }

    public func recordTask(_ s: TaskSnapshot) {
        tasks[s.id] = TaskLine(goal: s.spec.goal, state: s.state, at: s.updatedAt)
    }

    // MARK: Notes (model-writable memory)

    public static let maxNoteChars = 2000
    public static let maxNotes = 50

    @discardableResult
    public func writeNote(key: String, text: String, append: Bool = false) throws -> Note {
        let k = String(key.trimmingCharacters(in: .whitespacesAndNewlines).prefix(64))
        guard !k.isEmpty else { throw LedgerError.badKey }
        var body = append ? ((notes[k]?.text ?? "") + "\n" + text) : text
        body = String(body.trimmingCharacters(in: .whitespacesAndNewlines).suffix(Self.maxNoteChars))
        if body.isEmpty { notes[k] = nil } else {
            guard notes[k] != nil || notes.count < Self.maxNotes else { throw LedgerError.tooManyNotes }
            notes[k] = Note(key: k, text: body, updatedAt: Date())
        }
        try persist()
        return notes[k] ?? Note(key: k, text: "", updatedAt: Date())
    }

    public func allNotes() -> [Note] { notes.values.sorted { $0.updatedAt > $1.updatedAt } }

    private func persist() throws {
        guard let notesURL else { return }
        let dir = notesURL.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        let tmp = dir.appendingPathComponent(".notes-\(UUID().uuidString).tmp")
        guard FileManager.default.createFile(atPath: tmp.path, contents: try JSONEncoder().encode(notes),
                                             attributes: [.posixPermissions: 0o600]) else {
            throw CocoaError(.fileWriteUnknown)
        }
        guard rename(tmp.path, notesURL.path) == 0 else {
            try? FileManager.default.removeItem(at: tmp)
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
    }

    // MARK: Views

    /// Short view injected when a realtime session (re)starts. Budgeted by characters, newest turns win.
    public func summary(maxChars: Int = 1500, includeTurns: Bool = true) -> String {
        var parts: [String] = []
        let ns = allNotes().prefix(8).map { "- \($0.key)：\(String($0.text.prefix(200)))" }
        if !ns.isEmpty { parts.append("【记住的事】\n" + ns.joined(separator: "\n")) }
        let active = tasks.filter { !$0.value.state.isTerminal }.sorted { $0.value.at > $1.value.at }.prefix(6)
        if !active.isEmpty {
            parts.append("【进行中的后台任务】\n" + active.map { "- \($0.key.raw)：\($0.value.goal)" }.joined(separator: "\n"))
        }
        var text = parts.joined(separator: "\n")
        guard includeTurns, !turns.isEmpty else { return String(text.prefix(maxChars)) }
        let fmt = DateFormatter(); fmt.dateFormat = "HH:mm"
        var picked: [String] = []
        var budget = maxChars - text.count - 16
        for t in turns.reversed() {
            let line = "[\(fmt.string(from: t.at))] \(t.role == "user" ? "用户" : "助手")：\(String(t.text.prefix(240)))"
            guard budget - line.count > 0 else { break }
            budget -= line.count + 1
            picked.append(line)
        }
        if !picked.isEmpty {
            text += (text.isEmpty ? "" : "\n") + "【最近的对话】\n" + picked.reversed().joined(separator: "\n")
        }
        return text
    }

    /// Older history for the `recall_history` tool: newest first, optional keyword filter, paged.
    public func history(query: String? = nil, page: Int = 0, pageSize: Int = 10) -> (items: [Turn], hasMore: Bool) {
        let q = query?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
        let matches = turns.reversed().filter { q.isEmpty || $0.text.lowercased().contains(q) }
        let start = max(0, page) * pageSize
        guard start < matches.count else { return ([], false) }
        let end = min(matches.count, start + pageSize)
        return (Array(matches[start..<end]), end < matches.count)
    }

    public var turnCount: Int { turns.count }

    public enum LedgerError: Error, CustomStringConvertible {
        case badKey, tooManyNotes
        public var description: String {
            switch self {
            case .badKey: "笔记 key 不能为空"
            case .tooManyNotes: "笔记数量已达上限（\(ContextLedger.maxNotes)），请先清理"
            }
        }
    }
}
