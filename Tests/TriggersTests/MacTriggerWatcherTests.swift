import Foundation
import Triggers
import UpdraftCore
import XCTest

@MainActor
final class MacTriggerWatcherTests: XCTestCase {
    private let watcher = MacTriggerWatcher()
    private struct TimedOut: Error {}

    // Collect through finish so a second event or a stream left open also fails the test.
    private func collect(_ stream: AsyncStream<TriggerFired>, timeout: Duration = .seconds(2))
        async throws -> [TriggerFired] {
        try await withThrowingTaskGroup(of: [TriggerFired].self) { group in
            group.addTask {
                var events = [TriggerFired]()
                for await event in stream { events.append(event) }
                return events
            }
            group.addTask {
                try await Task.sleep(for: timeout)
                throw TimedOut()
            }
            defer { group.cancelAll() }
            return try await group.next()!
        }
    }

    private func withTemporaryPath(_ body: (URL) async throws -> Void) async throws {
        let directory = URL.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        try await body(directory.appending(path: "target"))
    }

    func testScheduledTimeFiresOnceWithin200Milliseconds() async throws {
        let date = Date().addingTimeInterval(0.05)
        let events = try await collect(watcher.watch(.at(date)), timeout: .milliseconds(200))
        XCTAssertEqual(events.map(\.condition), [.at(date)])
        XCTAssertGreaterThanOrEqual(try XCTUnwrap(events.first).at, date)
    }

    func testPastTimeFiresImmediately() async throws {
        let condition = TriggerCondition.at(.distantPast)
        let events = try await collect(watcher.watch(condition), timeout: .milliseconds(200))
        XCTAssertEqual(events.map(\.condition), [condition])
    }

    func testAppearanceDuringRegistrationAndAlreadyPresent() async throws {
        try await withTemporaryPath { url in
            let condition = TriggerCondition.fileAppears(path: url.path)
            let stream = watcher.watch(condition)
            try Data([1]).write(to: url)
            let created = try await collect(stream)
            XCTAssertEqual(created.map(\.condition), [condition])
            let existing = try await collect(watcher.watch(condition))
            XCTAssertEqual(existing.map(\.condition), [condition])
        }
    }

    func testChangedByInPlaceWrite() async throws {
        try await withTemporaryPath { url in
            try Data([1]).write(to: url)
            let condition = TriggerCondition.fileChanged(path: url.path)
            let stream = watcher.watch(condition)
            // Let registration finish before writing, and exercise unrelated parent events.
            try Data([3]).write(to: url.deletingLastPathComponent().appending(path: "sibling"))
            try await Task.sleep(for: .milliseconds(50))
            let handle = try FileHandle(forWritingTo: url)
            defer { try? handle.close() }
            let beforeWrite = Date()
            try handle.write(contentsOf: Data([2]))
            let events = try await collect(stream)
            XCTAssertEqual(events.map(\.condition), [condition])
            XCTAssertGreaterThanOrEqual(try XCTUnwrap(events.first).at, beforeWrite)
        }
    }

    func testChangedByAtomicReplacement() async throws {
        try await withTemporaryPath { url in
            try Data([1]).write(to: url)
            let condition = TriggerCondition.fileChanged(path: url.path)
            let stream = watcher.watch(condition)
            try Data([2]).write(to: url, options: .atomic)
            let events = try await collect(stream)
            XCTAssertEqual(events.map(\.condition), [condition])
        }
    }

    func testDirectoryChangedByAddingChild() async throws {
        try await withTemporaryPath { url in
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
            let condition = TriggerCondition.fileChanged(path: url.path)
            let stream = watcher.watch(condition)
            try Data([1]).write(to: url.appending(path: "child"))
            let events = try await collect(stream)
            XCTAssertEqual(events.map(\.condition), [condition])
        }
    }

    func testMissingChangeTargetAndMissingParentFinishWithoutEvents() async throws {
        try await withTemporaryPath { url in
            let changed = try await collect(watcher.watch(.fileChanged(path: url.path)))
            let appears = try await collect(watcher.watch(.fileAppears(path: url.appending(path: "child").path)))
            XCTAssertTrue(changed.isEmpty)
            XCTAssertTrue(appears.isEmpty)
        }
    }
}
