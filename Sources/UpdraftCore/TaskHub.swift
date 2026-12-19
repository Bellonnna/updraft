import Foundation

public enum TaskHubError: Error, Equatable {
    case noExecutorAvailable(String)
    case unknownTask(TaskID)
    case notAwaitingConfirmation(TaskID)
}

/// Multi-subscriber fan-out for hub events.
public final class EventBroadcaster<Element: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var continuations: [UUID: AsyncStream<Element>.Continuation] = [:]
    public init() {}

    public func subscribe() -> AsyncStream<Element> {
        AsyncStream { cont in
            let key = UUID()
            lock.withLock { continuations[key] = cont }
            cont.onTermination = { [weak self] _ in
                guard let self else { return }
                _ = self.lock.withLock { self.continuations.removeValue(forKey: key) }
            }
        }
    }

    public func yield(_ e: Element) {
        let conts = lock.withLock { Array(continuations.values) }
        for c in conts { c.yield(e) }
    }
}

/// Task & state manager: the only bridge between the interaction layer and executors.
public actor TaskHub {
    private var executors: [String: any Executor] = [:]
    private var executorOrder: [String] = []
    private var tasks: [TaskID: TaskSnapshot] = [:]
    private var runners: [TaskID: Task<Void, Never>] = [:]
    private var confirmations: [TaskID: CheckedContinuation<Bool, Never>] = [:]
    public nonisolated let events = EventBroadcaster<HubEvent>()

    public init() {}

    // MARK: Executors

    public func register(_ executor: any Executor) {
        if executors[executor.id] == nil { executorOrder.append(executor.id) }
        executors[executor.id] = executor
    }

    /// Picks the hinted executor if available, else the first available one whose caps fit.
    func chooseExecutor(for spec: TaskSpec) async -> (any Executor)? {
        if let hint = spec.executorHint, let e = executors[hint], await e.isAvailable() { return e }
        for id in executorOrder {
            guard let e = executors[id] else { continue }
            if spec.needsGUI && !e.capabilities.contains(.gui) { continue }
            if await e.isAvailable() { return e }
        }
        return nil
    }

    // MARK: Lifecycle

    @discardableResult
    public func delegate(_ spec: TaskSpec) async throws -> TaskID {
        guard let executor = await chooseExecutor(for: spec) else {
            throw TaskHubError.noExecutorAvailable(spec.executorHint ?? "any")
        }
        let id = TaskID()
        let now = Date()
        let snap = TaskSnapshot(id: id, spec: spec, executorID: executor.id, state: .queued,
                                lastProgress: nil, createdAt: now, updatedAt: now)
        tasks[id] = snap
        events.yield(.taskChanged(snap))
        runners[id] = Task { [weak self] in
            await self?.run(id, executor: executor, spec: spec)
        }
        return id
    }

    private func run(_ id: TaskID, executor: any Executor, spec: TaskSpec) async {
        update(id) { $0.state = .running }
        do {
            for try await ev in executor.start(id, spec) {
                if Task.isCancelled { break }
                switch ev {
                case .started:
                    break
                case .progress(let text):
                    update(id) { $0.lastProgress = text }
                    events.yield(.progress(id, text))
                case .needsConfirmation(let prompt):
                    update(id) { $0.state = .waitingConfirmation(prompt: prompt) }
                    events.yield(.needsConfirmation(id, prompt: prompt))
                    let ok = await withCheckedContinuation { cont in confirmations[id] = cont }
                    if !ok {
                        await executor.cancel(id)
                        update(id) { $0.state = .cancelled }
                        return
                    }
                    try await executor.steer(id, "用户已确认，继续执行。")
                    update(id) { $0.state = .running }
                case .artifact(let name, let path):
                    events.yield(.progress(id, "产物：\(name) → \(path)"))
                case .done(let summary):
                    update(id) { $0.state = .succeeded(summary: summary) }
                    runners[id] = nil
                    return
                }
            }
            if Task.isCancelled || tasks[id]?.state == .cancelled {
                update(id) { $0.state = .cancelled }
            } else if !(tasks[id]?.state.isTerminal ?? true) {
                update(id) { $0.state = .succeeded(summary: tasks[id]?.lastProgress ?? "完成") }
            }
        } catch {
            if !(tasks[id]?.state.isTerminal ?? false) {
                update(id) { $0.state = .failed(message: String(describing: error)) }
            }
        }
        runners[id] = nil
    }

    public func steer(_ id: TaskID, _ message: String) async throws {
        guard let snap = tasks[id], let e = executors[snap.executorID] else { throw TaskHubError.unknownTask(id) }
        try await e.steer(id, message)
    }

    public func cancel(_ id: TaskID) async {
        guard let snap = tasks[id], !snap.state.isTerminal else { return }
        if let cont = confirmations.removeValue(forKey: id) { cont.resume(returning: false) }
        if let e = executors[snap.executorID] { await e.cancel(id) }
        runners[id]?.cancel()
        update(id) { $0.state = .cancelled }
    }

    public func cancelAll() async {
        for id in tasks.keys { await cancel(id) }
    }

    public func confirm(_ id: TaskID, approved: Bool) throws {
        guard let cont = confirmations.removeValue(forKey: id) else { throw TaskHubError.notAwaitingConfirmation(id) }
        cont.resume(returning: approved)
    }

    // MARK: Queries

    public func snapshot(_ id: TaskID) -> TaskSnapshot? { tasks[id] }

    public func list(includeFinished: Bool = false) -> [TaskSnapshot] {
        tasks.values.filter { includeFinished || !$0.state.isTerminal }.sorted { $0.createdAt < $1.createdAt }
    }

    // MARK: Helpers

    private func update(_ id: TaskID, _ mutate: (inout TaskSnapshot) -> Void) {
        guard var s = tasks[id] else { return }
        // Terminal states are sticky.
        if s.state.isTerminal { return }
        mutate(&s)
        s.updatedAt = Date()
        tasks[id] = s
        events.yield(.taskChanged(s))
    }
}
