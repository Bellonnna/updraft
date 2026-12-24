import AppKit
import DesignSystem
import XCTest
@testable import Overlay

@MainActor
final class ApprovalTests: XCTestCase {
    func testApprovalColorsInBothAppearances() async throws {
        _ = NSApplication.shared
        for name in [NSAppearance.Name.aqua, .darkAqua] {
            let appearance = try XCTUnwrap(NSAppearance(named: name))
            appearance.performAsCurrentDrawingAppearance {
                let allow = ApprovalButton(allow: true, high: false)
                let high = ApprovalButton(allow: true, high: true)
                let deny = ApprovalButton(allow: false, high: false)
                for button in [allow, high, deny] { button.appearance = appearance }
                XCTAssertEqual(allow.layer?.backgroundColor, DS.Color.ink.cgColor)
                let titleColor = allow.attributedTitle.attribute(.foregroundColor, at: 0, effectiveRange: nil) as? NSColor
                XCTAssertEqual(titleColor?.cgColor, DS.Color.onInk.cgColor)
                XCTAssertEqual(high.layer?.backgroundColor, DS.Color.danger.cgColor)
                XCTAssertEqual(deny.layer?.backgroundColor, DS.Color.secondaryFill.cgColor)
                deny.updateHover(true)
                XCTAssertEqual(deny.layer?.backgroundColor, DS.Color.secondaryFillHover.cgColor)
                allow.updateHover(true)
                XCTAssertEqual(allow.layer?.backgroundColor, DS.Color.hovered(DS.Color.ink).cgColor)
            }
        }
    }

    func testOnlyPhysicalMouseCanPress() {
        let own = Int64(getpid())
        for input in [ApprovalGate.Input.accessibility, .keyboard, .mouse(pid: nil),
                      .mouse(pid: own), .mouse(pid: own + 1)] {
            XCTAssertFalse(ApprovalGate.accepts(input, ownPID: own))
        }
        XCTAssertTrue(ApprovalGate.accepts(.mouse(pid: 0), ownPID: own))
        XCTAssertFalse(ApprovalGate.accepts(.mouse(pid: 0), ownPID: 0))
    }

    func testBothEndsMustBePhysicalAndHoldMustComplete() {
        var gate = ApprovalGate()
        let physical = ApprovalGate.Input.mouse(pid: 0)
        let fake = ApprovalGate.Input.mouse(pid: 123)
        let began: TimeInterval = 10
        let held = began + DS.Approval.hold
        gate.down(fake, inside: true, now: began)
        XCTAssertFalse(gate.up(physical, inside: true, now: held, hold: false))
        gate.down(physical, inside: true, now: began)
        XCTAssertFalse(gate.up(fake, inside: true, now: held, hold: true))
        XCTAssertFalse(gate.up(physical, inside: true, now: held, hold: true))
        gate.down(physical, inside: true, now: began)
        XCTAssertFalse(gate.up(physical, inside: false, now: held, hold: true))
        gate.down(physical, inside: true, now: began)
        XCTAssertFalse(gate.up(physical, inside: true, now: held.nextDown, hold: true))
        gate.down(physical, inside: true, now: began)
        XCTAssertTrue(gate.up(physical, inside: true, now: held, hold: true))
        gate.down(physical, inside: true, now: began)
        XCTAssertTrue(gate.up(physical, inside: true, now: began, hold: false))
    }

    func testButtonsRejectAccessibilityAndProgrammaticActions() async {
        _ = NSApplication.shared
        for allowed in [true, false] {
            let button = ApprovalButton(allow: allowed, high: true)
            var pressed = false
            button.clicked = { pressed = true }
            XCTAssertFalse(button.accessibilityPerformPress())
            button.performClick(nil)
            XCTAssertFalse(button.acceptsFirstResponder)
            XCTAssertFalse(pressed)
        }
    }

    private func make(_ title: String, timeout: TimeInterval = 2) -> ApprovalRequest {
        ApprovalRequest(title: title, detail: "", source: "Codex", timeout: timeout)
    }

    private func wait(_ queue: ApprovalQueue, count: Int) async {
        let until = ContinuousClock.now + .seconds(1)
        while queue.count != count && ContinuousClock.now < until { await Task.yield() }
        XCTAssertEqual(queue.count, count)
    }

    func testTimeoutDeniesAndAdvancesFIFO() async {
        let queue = ApprovalQueue()
        let first = Task { await queue.request(make("first", timeout: 0.1)) }
        await wait(queue, count: 1)
        let second = Task { await queue.request(make("second")) }
        await wait(queue, count: 2)
        let third = Task { await queue.request(make("third")) }
        await wait(queue, count: 3)
        XCTAssertEqual(queue.current?.title, "first")
        let expired = await first.value
        XCTAssertFalse(expired)
        XCTAssertEqual(queue.current?.title, "second")
        second.cancel()
        let cancelled = await second.value
        XCTAssertFalse(cancelled)
        XCTAssertEqual(queue.current?.title, "third")
        queue.close()
        let closed = await third.value
        XCTAssertFalse(closed)
        XCTAssertNil(queue.current)
    }

    func testQueuedDeadlineCannotOutliveTimeout() async {
        let queue = ApprovalQueue()
        let first = Task { await queue.request(make("first")) }
        await wait(queue, count: 1)
        let expired = await queue.request(make("expired", timeout: 0.02))
        XCTAssertFalse(expired)
        XCTAssertEqual(queue.current?.title, "first")
        XCTAssertEqual(queue.count, 1)
        queue.close()
        let denied = await first.value
        XCTAssertFalse(denied)
    }

    func testAlwaysIsReturnedOnlyFromTheDisplayedCard() async {
        _ = NSApplication.shared
        let queue = ApprovalQueue()
        var shown: ApprovalCard?
        queue.present = { shown = $0 }
        let r = ApprovalRequest(title: "Chrome", detail: "Allow ChatGPT to use Chrome?", source: "Codex",
                                timeout: 2, offersAlways: true)
        let pending = Task { await queue.decide(r) }
        await wait(queue, count: 1)
        XCTAssertNotNil(shown)
        shown?.answer?(.always)
        let decision = await pending.value
        XCTAssertEqual(decision, .always)

        let denied = Task { await queue.decide(r) }
        await wait(queue, count: 1)
        queue.close()
        let closed = await denied.value
        XCTAssertEqual(closed, .deny)
    }
}
