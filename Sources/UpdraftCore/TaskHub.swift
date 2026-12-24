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
    private var confirmations: [TaskID: CheckedContinuation<ConfirmDecision, Never>] = [:]
    private let watcher: (any TriggerWatcher)?
    private let store: (any WaitingTaskStore)?
    private var restored = false
    private var waiting: [TaskID: WaitingTask] = [:]
    private var listeners: [TaskID: Task<Void, Never>] = [:]
    private var deadlines: [TaskID: Task<Void, Never>] = [:]
    public nonisolated let events = EventBroadcaster<HubEvent>()

    public init(watcher: (any TriggerWatcher)? = nil, store: (any WaitingTaskStore)? = nil) {
        self.watcher = watcher
        self.store = store
    }

    deinit {
        listeners.values.forEach { $0.cancel() }
        deadlines.values.forEach { $0.cancel() }
    }

    // MARK: Executors

    public func register(_ executor: any Executor) {
        if executors[executor.id] == nil { executorOrder.append(executor.id) }
        executors[executor.id] = executor
    }

    /// Moves `id` to the front of the fallback order (the user's default executor).
    public func prefer(_ id: String) {
        guard executors[id] != nil else { return }
        executorOrder.removeAll { $0 == id }
        executorOrder.insert(id, at: 0)
    }

    /// Warm up the executor a task without a hint would go to (the user's default), at most once per 30 s.
    public func prewarmDefault() {
        if let last = lastPrewarm, Date().timeIntervalSince(last) < 30 { return }
        lastPrewarm = Date()
        let order = executorOrder, all = executors
        Task {
            for id in order {
                guard let e = all[id] else { continue }
                if await e.isAvailable() { await e.prewarm(); return }
            }
        }
    }
    private var lastPrewarm: Date?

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

    // MARK: Event waits

    @discardableResult
    public func schedule(_ spec: TaskSpec, when condition: TriggerCondition, expiresAt: Date? = nil) async -> TaskID {
        let id = TaskID()
        let record = WaitingTask(spec: spec, condition: condition, expiresAt: expiresAt)
        do {
            // A first save must not overwrite records that have not been restored yet.
            try restoreWaiting()
            install(id, record)
            try store?.save(waiting)
        } catch {
            if tasks[id] == nil { install(id, record) }
            waiting[id] = nil
            update(id) { $0.state = .failed(message: "无法保存等待任务：\(error)") }
            return id
        }
        arm(id)
        return id
    }

    /// Register executors before restoring. Repeated calls do not duplicate watches.
    public func restoreWaiting() throws {
        guard !restored else { return }
        let saved = try store?.load() ?? [:]
        restored = true
        // Install all records before the first immediate trigger can persist a smaller set.
        for (id, record) in saved where tasks[id] == nil { install(id, record) }
        for id in saved.keys { arm(id) }
    }

    private func install(_ id: TaskID, _ record: WaitingTask) {
        let now = Date()
        waiting[id] = record
        let snapshot = TaskSnapshot(id: id, spec: record.spec, executorID: "",
                                    state: .waitingEvent(description: record.condition.describe),
                                    lastProgress: nil, createdAt: now, updatedAt: now)
        tasks[id] = snapshot
        events.yield(.taskChanged(snapshot))
    }

    private func arm(_ id: TaskID) {
        guard let record = waiting[id] else { return }
        if let deadline = record.expiresAt {
            if deadline <= Date() { expire(id); return }
            deadlines[id] = Task { [weak self] in
                while deadline > Date() {
                    do { try await Task.sleep(for: .seconds(max(0, deadline.timeIntervalSinceNow))) }
                    catch { return }
                }
                await self?.expire(id)
            }
        }
        switch record.condition {
        case .taskFinished(let parent):
            if tasks[parent]?.state.isTerminal == true { fire(id, detail: "任务 \(parent) 已结束") }
        case .at(let date) where date <= Date():
            fire(id, detail: "已到 \(date.formatted(date: .numeric, time: .standard))")
        default:
            guard let watcher else { failWait(id, message: "未配置事件监听器"); return }
            let stream = watcher.watch(record.condition)
            listeners[id] = Task { [weak self] in
                for await event in stream where event.condition == record.condition {
                    guard !Task.isCancelled else { return }
                    await self?.fire(id, detail: event.detail)
                    return
                }
                if !Task.isCancelled { await self?.failWait(id, message: "无法监听：\(record.condition.describe)") }
            }
        }
    }

    /// All competing paths claim the wait here, before any actor suspension.
    private func removeWait(_ id: TaskID) {
        waiting[id] = nil
        listeners.removeValue(forKey: id)?.cancel()
        deadlines.removeValue(forKey: id)?.cancel()
    }

    private func expire(_ id: TaskID) {
        guard let record = waiting[id] else { return }
        failWait(id, message: "等待超时：\(record.condition.describe)")
    }

    private func failWait(_ id: TaskID, message: String) {
        guard waiting[id] != nil else { return }
        removeWait(id)
        persistRemoval(id)
        update(id) { $0.state = .failed(message: message) }
    }

    private func persistRemoval(_ id: TaskID) {
        do { try store?.save(waiting) }
        catch { events.yield(.progress(id, "无法移除持久化等待记录：\(error)")) }
    }

    private func fire(_ id: TaskID, detail: String) {
        guard let record = waiting[id] else { return }
        if let deadline = record.expiresAt, deadline <= Date() { expire(id); return }
        removeWait(id)
        // Never start an executor while the wait is still eligible for replay on restart.
        do { try store?.save(waiting) }
        catch {
            update(id) { $0.state = .failed(message: "无法移除持久化等待记录：\(error)") }
            return
        }
        var spec = record.spec
        if !spec.context.isEmpty && !spec.context.hasSuffix("\n") { spec.context += "\n" }
        spec.context += "触发：\(detail)"
        update(id) { $0.spec = spec; $0.state = .queued }
        enqueue(id, spec: spec, executor: nil)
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
        enqueue(id, spec: spec, executor: executor)
        return id
    }

    private func enqueue(_ id: TaskID, spec: TaskSpec, executor: (any Executor)?) {
        runners[id] = Task { [weak self] in
            await self?.run(id, executor: executor, spec: spec)
        }
    }

    private func run(_ id: TaskID, executor selected: (any Executor)?, spec: TaskSpec) async {
        defer { runners[id] = nil }
        guard !Task.isCancelled, tasks[id]?.state == .queued else { return }
        var chosen = selected
        if chosen == nil { chosen = await chooseExecutor(for: spec) }
        guard !Task.isCancelled, tasks[id]?.state == .queued else { return }
        guard let executor = chosen else {
            update(id) { $0.state = .failed(message: "没有可用的执行器：\(spec.executorHint ?? "any")") }
            return
        }
        update(id) { $0.executorID = executor.id; $0.state = .running }
        do {
            for try await ev in executor.start(id, spec) {
                if Task.isCancelled { break }
                switch ev {
                case .started:
                    break
                case .progress(let text):
                    update(id) { $0.lastProgress = text }
                    events.yield(.progress(id, text))
                case .needsConfirmation(let prompt, let allowAlways):
                    update(id) { $0.state = .waitingConfirmation(prompt: prompt) }
                    events.yield(.needsConfirmation(id, prompt: prompt, allowAlways: allowAlways))
                    var decision = await withCheckedContinuation { cont in confirmations[id] = cont }
                    if decision == .always, !allowAlways { decision = .once }
                    try await executor.resolveConfirmation(id, decision: decision)
                    if decision == .deny {
                        update(id) { $0.state = .cancelled }
                        return
                    }
                    update(id) { $0.state = .running }
                case .artifact(let name, let path):
                    events.yield(.progress(id, "产物：\(name) → \(path)"))
                case .done(let summary):
                    update(id) { $0.state = .succeeded(summary: summary) }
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
    }

    public func steer(_ id: TaskID, _ message: String) async throws {
        guard let snap = tasks[id], let e = executors[snap.executorID] else { throw TaskHubError.unknownTask(id) }
        try await e.steer(id, message)
    }

    private func cancelLocally(_ id: TaskID) -> (any Executor)? {
        guard let snap = tasks[id], !snap.state.isTerminal else { return nil }
        if waiting[id] != nil {
            removeWait(id)
            persistRemoval(id)
        }
        runners[id]?.cancel()
        if let cont = confirmations.removeValue(forKey: id) { cont.resume(returning: .deny) }
        update(id) { $0.state = .cancelled }
        switch snap.state {
        case .running, .waitingConfirmation: return executors[snap.executorID]
        default: return nil
        }
    }

    public func cancel(_ id: TaskID) async {
        if let executor = cancelLocally(id) { await executor.cancel(id) }
    }

    public func cancelAll() async {
        // Disarm dependents before cancelling parents can satisfy taskFinished.
        let pending = Array(waiting.keys)
        for id in pending { removeWait(id) }
        if let first = pending.first { persistRemoval(first) }
        for id in pending { update(id) { $0.state = .cancelled } }
        var running: [(TaskID, any Executor)] = []
        for id in Array(tasks.keys) {
            if let executor = cancelLocally(id) { running.append((id, executor)) }
        }
        for (id, executor) in running { await executor.cancel(id) }
    }

    public func confirm(_ id: TaskID, approved: Bool) throws {
        try confirm(id, decision: approved ? .once : .deny)
    }

    public func confirm(_ id: TaskID, decision: ConfirmDecision) throws {
        guard let cont = confirmations.removeValue(forKey: id) else { throw TaskHubError.notAwaitingConfirmation(id) }
        cont.resume(returning: decision)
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
        if s.state.isTerminal {
            for (child, record) in waiting where record.condition == .taskFinished(id) {
                fire(child, detail: "任务 \(id) 已结束")
            }
        }
    }
}
