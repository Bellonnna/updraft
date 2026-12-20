import Foundation
import Synchronization
import XCTest
@testable import UpdraftCore

private final class FakeWatcher: TriggerWatcher {
    private let sinks = Mutex<[UUID: AsyncStream<TriggerFired>.Continuation]>([:])
    var count: Int { sinks.withLock { $0.count } }

    func watch(_ c: TriggerCondition) -> AsyncStream<TriggerFired> {
        let key = UUID()
        return AsyncStream { sink in
            sink.onTermination = { [weak self] _ in self?.sinks.withLock { $0[key] = nil } }
            sinks.withLock { $0[key] = sink }
        }
    }

    func fire(_ condition: TriggerCondition) {
        let current = sinks.withLock { Array($0.values) }
        for sink in current {
            sink.yield(TriggerFired(condition: condition, detail: "文件已到"))
            sink.finish()
        }
    }
}

private final class MemoryStore: WaitingTaskStore {
    private let records = Mutex<[TaskID: WaitingTask]>([:])

    func load() -> [TaskID: WaitingTask] { records.withLock { $0 } }
    func save(_ tasks: [TaskID: WaitingTask]) { records.withLock { $0 = tasks } }
}

final class TriggerTests: XCTestCase {
    private let file = TriggerCondition.fileAppears(path: "~/Downloads/report.zip")

    func testScheduleDefersExecutorSelectionAndPreservesID() async {
        let watcher = FakeWatcher(), store = MemoryStore()
        let hub = TaskHub(watcher: watcher, store: store)
        let stream = hub.events.subscribe()
        let states = Mutex<[TaskState]>([])
        let reader = Task {
            for await event in stream {
                if case .taskChanged(let snap) = event {
                    states.withLock { $0.append(snap.state) }
                    if snap.state.isTerminal { return }
                }
            }
        }
        defer { reader.cancel() }
        let id = await hub.schedule(TaskSpec(goal: "解压", context: "资料"), when: file)
        let initial = await hub.snapshot(id)
        XCTAssertEqual(initial?.state, .waitingEvent(description: file.describe))
        XCTAssertEqual(store.load()[id]?.condition, file)
        XCTAssertEqual(watcher.count, 1)
        await hub.register(FakeExecutor(id: "late", script: [.done(summary: "ok")]))
        watcher.fire(file)
        let done = await waitFor { states.withLock { $0.last?.isTerminal == true } }
        XCTAssertTrue(done)
        XCTAssertEqual(states.withLock { $0 }, [.waitingEvent(description: file.describe), .queued,
                                               .running, .succeeded(summary: "ok")])
        let result = await hub.snapshot(id)
        XCTAssertEqual(result?.executorID, "late")
        XCTAssertEqual(result?.spec.context, "资料\n触发：文件已到")
        XCTAssertTrue(store.load().isEmpty)
    }

    func testCancelRemovesListenerAndRecord() async {
        let watcher = FakeWatcher(), store = MemoryStore()
        let hub = TaskHub(watcher: watcher, store: store)
        let id = await hub.schedule(TaskSpec(goal: "解压"), when: file)
        await hub.cancel(id)
        let removed = await waitFor { watcher.count == 0 }
        XCTAssertTrue(removed)
        watcher.fire(file)
        let result = await hub.snapshot(id)
        XCTAssertEqual(result?.state, .cancelled)
        XCTAssertTrue(store.load().isEmpty)
    }

    func testExpireStopsListening() async {
        let watcher = FakeWatcher(), store = MemoryStore()
        let hub = TaskHub(watcher: watcher, store: store)
        let id = await hub.schedule(TaskSpec(goal: "解压"), when: file, expiresAt: Date().addingTimeInterval(0.05))
        let expired = await waitFor { await hub.snapshot(id)?.state.isTerminal == true && watcher.count == 0 }
        XCTAssertTrue(expired)
        let result = await hub.snapshot(id)
        XCTAssertEqual(result?.state, .failed(message: "等待超时：\(file.describe)"))
        XCTAssertTrue(store.load().isEmpty)
    }

    func testTaskChainAndAlreadyTerminalParent() async {
        let watcher = FakeWatcher()
        let hub = TaskHub(watcher: watcher)
        await hub.register(FakeExecutor(id: "fake", script: [.done(summary: "ok")]))
        let first = await hub.schedule(TaskSpec(goal: "下载"), when: file)
        let second = await hub.schedule(TaskSpec(goal: "解压"), when: .taskFinished(first))
        let third = await hub.schedule(TaskSpec(goal: "打开"), when: .taskFinished(second))
        XCTAssertEqual(watcher.count, 1)
        watcher.fire(file)
        let done = await waitFor { await hub.snapshot(third)?.state == .succeeded(summary: "ok") }
        XCTAssertTrue(done)
        let late = await hub.schedule(TaskSpec(goal: "归档"), when: .taskFinished(first))
        let lateDone = await waitFor { await hub.snapshot(late)?.state == .succeeded(summary: "ok") }
        XCTAssertTrue(lateDone)
        XCTAssertEqual(watcher.count, 0)
    }

    func testCancelAllDoesNotStartDependent() async {
        let store = MemoryStore()
        let hub = TaskHub(watcher: FakeWatcher(), store: store)
        await hub.register(FakeExecutor(id: "fake", script: [.done(summary: "ok")]))
        let first = await hub.schedule(TaskSpec(goal: "下载"), when: file)
        let child = await hub.schedule(TaskSpec(goal: "打开"), when: .taskFinished(first))
        await hub.cancelAll()
        let outcome = await hub.snapshot(child)
        XCTAssertEqual(outcome?.state, .cancelled)
        XCTAssertTrue(store.load().isEmpty)
    }

    func testRestoreArmsOnceAndExecutesPastTimeWithoutLosingOtherRecords() async throws {
        let watcher = FakeWatcher(), store = MemoryStore()
        let date = TaskID(), path = TaskID(), expired = TaskID()
        store.save([
            date: WaitingTask(spec: TaskSpec(goal: "过时"), condition: .at(.distantPast)),
            path: WaitingTask(spec: TaskSpec(goal: "打开"), condition: file),
            expired: WaitingTask(spec: TaskSpec(goal: "超期"), condition: .at(.distantPast), expiresAt: .distantPast)
        ])
        let hub = TaskHub(watcher: watcher, store: store)
        await hub.register(FakeExecutor(id: "fake", script: [.done(summary: "ok")]))
        try await hub.restoreWaiting()
        try await hub.restoreWaiting()
        let done = await waitFor { await hub.snapshot(date)?.state == .succeeded(summary: "ok") }
        XCTAssertTrue(done)
        let timeout = await hub.snapshot(expired)
        guard case .failed = timeout?.state else { return XCTFail("Expired wait executed") }
        XCTAssertEqual(watcher.count, 1)
        XCTAssertEqual(Array(store.load().keys), [path])
        watcher.fire(file)
        let restored = await waitFor { await hub.snapshot(path)?.state == .succeeded(summary: "ok") }
        XCTAssertTrue(restored)
        XCTAssertTrue(store.load().isEmpty)
    }

    func testJSONStoreRoundTrip() throws {
        let folder = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let store = JSONWaitingTaskStore(url: folder.appendingPathComponent("waiting.json"))
        XCTAssertTrue(try store.load().isEmpty)
        let id = TaskID()
        let deadline = Date(timeIntervalSince1970: 2_000_000_000)
        let record = WaitingTask(spec: TaskSpec(goal: "打开", context: "资料", needsGUI: true),
                                 condition: .appLaunched(bundleID: "com.apple.TextEdit"), expiresAt: deadline)
        try store.save([id: record])
        let restored = try XCTUnwrap(store.load()[id])
        XCTAssertEqual(restored.condition, record.condition)
        XCTAssertEqual(restored.expiresAt, deadline)
        XCTAssertEqual(restored.spec.context, "资料")
        XCTAssertTrue(restored.spec.needsGUI)
        try store.save([:])
        XCTAssertTrue(try store.load().isEmpty)
    }
}
