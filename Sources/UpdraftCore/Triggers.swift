import Foundation

public enum TriggerCondition: Sendable, Codable, Equatable {
    case at(Date)
    case fileAppears(path: String)
    case fileChanged(path: String)
    case appLaunched(bundleID: String)
    case appQuit(bundleID: String)
    case taskFinished(TaskID)

    public var describe: String {
        switch self {
        case .at(let date): "等到 \(date.formatted(date: .numeric, time: .standard))"
        case .fileAppears(let path): "等 \(path) 出现"
        case .fileChanged(let path): "等 \(path) 被修改"
        case .appLaunched(let bundleID): "等 \(bundleID) 启动"
        case .appQuit(let bundleID): "等 \(bundleID) 退出"
        case .taskFinished(let id): "等任务 \(id) 结束"
        }
    }
}

public struct TriggerFired: Sendable {
    public let condition: TriggerCondition
    public let detail: String
    public let at: Date

    public init(condition: TriggerCondition, detail: String, at: Date = Date()) {
        self.condition = condition
        self.detail = detail
        self.at = at
    }
}

public protocol TriggerWatcher: Sendable {
    /// Yield once and finish. An empty stream signals that monitoring was unavailable.
    func watch(_ c: TriggerCondition) -> AsyncStream<TriggerFired>
}

public struct WaitingTask: Sendable, Codable {
    public let spec: TaskSpec
    public let condition: TriggerCondition
    public let expiresAt: Date?

    public init(spec: TaskSpec, condition: TriggerCondition, expiresAt: Date? = nil) {
        self.spec = spec
        self.condition = condition
        self.expiresAt = expiresAt
    }
}

/// TaskHub serializes whole-snapshot updates so older saves never overtake newer ones.
public protocol WaitingTaskStore: Sendable {
    func load() throws -> [TaskID: WaitingTask]
    func save(_ tasks: [TaskID: WaitingTask]) throws
}

public struct JSONWaitingTaskStore: WaitingTaskStore {
    private let url: URL
    public init(url: URL) { self.url = url }

    public func load() throws -> [TaskID: WaitingTask] {
        let data: Data
        do { data = try Data(contentsOf: url) }
        catch CocoaError.fileReadNoSuchFile { return [:] }
        let records = try JSONDecoder().decode([String: WaitingTask].self, from: data)
        return Dictionary(uniqueKeysWithValues: records.map { (TaskID($0.key), $0.value) })
    }

    public func save(_ tasks: [TaskID: WaitingTask]) throws {
        let records = Dictionary(uniqueKeysWithValues: tasks.map { ($0.key.raw, $0.value) })
        let data = try JSONEncoder().encode(records)
        let parent = url.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        // The context may include private text. Set permissions before publishing the file.
        let temp = parent.appendingPathComponent(".\(UUID().uuidString).tmp")
        guard FileManager.default.createFile(atPath: temp.path, contents: data,
                                             attributes: [.posixPermissions: 0o600]) else {
            throw CocoaError(.fileWriteUnknown)
        }
        guard rename(temp.path, url.path) == 0 else {
            let error = POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            try? FileManager.default.removeItem(at: temp)
            throw error
        }
    }
}
