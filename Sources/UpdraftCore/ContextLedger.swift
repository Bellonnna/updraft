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

    /// Forget every long-term note (Settings → 关于你 → 清空). Turns of this session stay.
    @discardableResult
    public func clearNotes() throws -> Int {
        let n = notes.count
        notes = [:]
        try persist()
        return n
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

    // MARK: Actions

    /// One thing the assistant did on screen itself (quick_open / quick_act), kept in memory for "最近的操作".
    public struct Action: Sendable, Equatable {
        public var text: String
        public var ok: Bool
        public var at: Date
    }

    private var actions: [Action] = []
    static let maxActions = 100

    public func recordAction(_ text: String, ok: Bool, at: Date = Date()) {
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty else { return }
        actions.append(Action(text: String(t.prefix(200)), ok: ok, at: at))
        if actions.count > Self.maxActions { actions.removeFirst(actions.count - Self.maxActions) }
    }

    /// Newest first.
    public func recentActions(limit: Int = 20) -> [Action] { Array(actions.suffix(max(0, limit)).reversed()) }

    /// "最近的操作" board: oldest first, times in the local zone, failures marked.
    public static func actionsBoard(_ newestFirst: [Action], maxChars: Int = 1400, timeZone: TimeZone = .current) -> String {
        let f = DateFormatter()
        f.dateFormat = "HH:mm"
        f.timeZone = timeZone
        var lines: [String] = [], used = 0
        for a in newestFirst {
            let line = "- \(f.string(from: a.at)) " + (a.ok ? "" : "**没成功** ") + a.text
            guard used + line.count + 1 <= maxChars else { break }
            lines.append(line); used += line.count + 1
        }
        return lines.isEmpty ? "这次还没有替你操作过界面。" : lines.reversed().joined(separator: "\n")
    }

    /// The last exchanges as a text board ("最近的对话"), oldest first, newest kept when it must be cut.
    /// Typed questions lose their 【打字输入…】 tag; quoted selections are shortened to their first line.
    public static func historyBoard(_ newestFirst: [Turn], maxChars: Int = 1400) -> String {
        func clean(_ t: Turn) -> String {
            var text = t.text
            if let r = text.range(of: #"^【打字输入[^】]*】"#, options: .regularExpression) { text.removeSubrange(r) }
            if let q = text.range(of: "【问题】") {
                let head = text[..<q.lowerBound].split(separator: "\n").first.map(String.init) ?? ""
                text = String(text[q.upperBound...]) + "（附了选中的文字：\(head.replacingOccurrences(of: "【", with: "").replacingOccurrences(of: "】", with: ""))）"
            }
            text = text.replacingOccurrences(of: "\n", with: " ")
            if text.count > 240 { text = String(text.prefix(240)) + "…" }
            return (t.role == "user" ? "**你**：" : "**Updraft**：") + text
        }
        var lines: [String] = [], used = 0
        for t in newestFirst where t.role == "user" || t.role == "assistant" {
            let line = "- " + clean(t)
            guard used + line.count + 1 <= maxChars else { break }
            lines.append(line); used += line.count + 1
        }
        return lines.isEmpty ? "还没有对话。" : lines.reversed().joined(separator: "\n")
    }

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
