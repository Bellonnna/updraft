import Synchronization
import XCTest
import UpdraftCore
@testable import CUA

private final class FakeDesktop: Sendable {
    struct State {
        var presence = Presence.away
        var front: pid_t? = 11
        var point: CGPoint? = CGPoint(x: 42, y: 31)
        var activations: [pid_t] = []
        var warps: [CGPoint] = []
        var announced: [ClosedRange<Date>] = []
        var rejectTarget = false
        var cancelWhileSwitching = false
        var userInput = false
    }

    let state = Mutex(State())
    var value: State { state.withLock { $0 } }

    func gate() -> ScreenBorrow {
        ScreenBorrow(presence: { self.value.presence }, frontmost: { self.value.front },
                     cursor: { self.value.point }, activate: { pid in
            self.state.withLock {
                $0.activations.append(pid)
                if pid == 22, $0.cancelWhileSwitching {
                    withUnsafeCurrentTask { $0?.cancel() }
                    return true
                }
                $0.front = pid
                return pid != 22 || !$0.rejectTarget
            }
        }, warp: { point in
            self.state.withLock {
                $0.warps.append(point)
                $0.point = point
            }
        }, announce: { start, end in
            self.state.withLock { $0.announced.append(start...end) }
        }, userTookOver: { _ in self.value.userInput })
    }
}

final class ScreenBorrowTests: XCTestCase {
    func testNonBorrowingDecisionsNeverTakeTheScreen() async throws {
        let desktop = FakeDesktop()
        for presence in [Presence.busy(fullscreen: true), .busy(fullscreen: false), .locked, .inCall, .engaged, .away] {
            desktop.state.withLock { $0.presence = presence }
            for need in StepNeed.allCases {
                let expected = ActPolicy.decide(need, presence)
                guard expected != .goThenRestore else { continue }
                let gate = desktop.gate()
                let decision = try await gate.enter(need, pid: 22)
                XCTAssertEqual(decision, expected)
                await gate.finish()
            }
        }
        XCTAssertTrue(desktop.value.activations.isEmpty)
        XCTAssertTrue(desktop.value.warps.isEmpty)
        XCTAssertTrue(desktop.value.announced.isEmpty)
    }

    func testOneActivationAndRestoreForSeveralSteps() async throws {
        let desktop = FakeDesktop()
        let gate = desktop.gate()
        let original = desktop.value
        for need in [StepNeed.foreground, .pointer, .pointer] {
            let decision = try await gate.enter(need, pid: 22)
            XCTAssertEqual(decision, .goThenRestore)
            XCTAssertEqual(desktop.value.activations, [22])
            desktop.state.withLock { $0.point = .zero }
        }
        await gate.finish()
        await gate.finish()
        XCTAssertEqual(desktop.value.activations, [22, 11])
        XCTAssertEqual(desktop.value.warps, [original.point!])
        XCTAssertEqual(desktop.value.announced.count, 4) // three steps and cursor restore
    }

    func testPresenceIsResampledDuringBorrow() async throws {
        let desktop = FakeDesktop()
        let gate = desktop.gate()
        _ = try await gate.enter(.pointer, pid: 22)
        desktop.state.withLock { $0.presence = .inCall }
        let next = try await gate.enter(.pointer, pid: 22)
        XCTAssertEqual(next, ActPolicy.decide(.pointer, .inCall))
        await gate.finish()
        XCTAssertEqual(desktop.value.activations, [22, 11])
        XCTAssertEqual(desktop.value.announced.count, 2)
    }

    func testCancellationRestoresCursorWithTargetAlreadyFront() async throws {
        let desktop = FakeDesktop()
        let original = desktop.value
        let gate = desktop.gate()
        try await Task {
            _ = try await gate.enter(.pointer, pid: 11)
            desktop.state.withLock { $0.point = .zero }
            withUnsafeCurrentTask { $0?.cancel() }
            await gate.finish()
        }.value
        XCTAssertTrue(desktop.value.activations.isEmpty)
        XCTAssertEqual(desktop.value.point, original.point)
        XCTAssertEqual(desktop.value.announced.count, 2)
    }

    func testUserTakeoverKeepsTheirNewAppAndCursor() async throws {
        let desktop = FakeDesktop()
        let gate = desktop.gate()
        _ = try await gate.enter(.pointer, pid: 22)
        desktop.state.withLock {
            $0.userInput = true
            $0.front = 33
            $0.point = .zero
        }
        let decision = try await gate.enter(.pointer, pid: 22)
        XCTAssertEqual(decision, ActPolicy.decide(.pointer, .busy(fullscreen: false)))
        await gate.finish()
        XCTAssertEqual(desktop.value.activations, [22])
        XCTAssertTrue(desktop.value.warps.isEmpty)
    }

    func testFailedActivationStillRestoresOriginalApp() async {
        let desktop = FakeDesktop()
        desktop.state.withLock { $0.rejectTarget = true }
        let gate = desktop.gate()
        do {
            _ = try await gate.enter(.foreground, pid: 22)
            XCTFail("Expected failed activation")
        } catch {
            XCTAssertTrue(String(describing: error).contains("前台"))
        }
        await gate.finish()
        XCTAssertEqual(desktop.value.activations, [22, 11])
        XCTAssertTrue(desktop.value.warps.isEmpty)
    }

    func testCancellationWhileActivationStillPendingRequestsRestoration() async {
        let desktop = FakeDesktop()
        desktop.state.withLock { $0.cancelWhileSwitching = true }
        let gate = desktop.gate()
        await Task {
            do {
                _ = try await gate.enter(.foreground, pid: 22)
                XCTFail("Expected cancellation")
            } catch {
                XCTAssertTrue(error is CancellationError)
            }
            await gate.finish()
        }.value
        XCTAssertEqual(desktop.value.activations, [22, 11])
    }
}
