import XCTest
@testable import Overlay

final class OverlayTests: XCTestCase {
    private let screens = [CGRect(x: -800, y: -100, width: 800, height: 600),
                           CGRect(x: 0, y: 0, width: 1200, height: 800)]

    func testAgentCrossDisplayPositionAndIdleDeadline() {
        var cursor = AgentCursor()
        cursor.move(to: nil, rect: CGRect(x: -180, y: -60, width: 80, height: 20),
                    kind: "press", visible: true, screens: screens, now: 1)
        XCTAssertEqual(cursor.target, CGPoint(x: -140, y: -50))
        XCTAssertEqual(cursor.style, .press)
        XCTAssertEqual(cursor.fadeAt, 2.2, accuracy: 0.001)
        cursor.move(to: CGPoint(x: 400, y: 200), rect: nil, kind: "click", visible: true, screens: screens, now: 2)
        XCTAssertEqual(cursor.target, CGPoint(x: 400, y: 200))
        XCTAssertGreaterThan(cursor.landing, 2)
        XCTAssertLessThanOrEqual(cursor.landing, 2.25)
        cursor.done(now: 2.5)
        XCTAssertEqual(cursor.fadeAt, 3.7, accuracy: 0.001)
    }

    func testAgentClipsTypingTargetAndHidesInvisibleSteps() {
        var cursor = AgentCursor()
        let field = CGRect(x: -1100, y: -200, width: 500, height: 400)
        cursor.move(to: nil, rect: field, kind: "typeText", visible: true, screens: screens, now: 0)
        XCTAssertEqual(cursor.target, CGPoint(x: -786, y: -86))
        XCTAssertEqual(cursor.style, .typing)
        cursor.move(to: .zero, rect: field, kind: "pressKey", visible: false, screens: screens, now: 1)
        XCTAssertNil(cursor.target)
        cursor.done(now: 2)
        XCTAssertEqual(cursor.fadeAt, 0)
        cursor.move(to: CGPoint(x: 10, y: -10), rect: nil, kind: "click", visible: true, screens: screens, now: 3)
        XCTAssertNil(cursor.target)
    }

    func testInnermostBoxWinsRegardlessOfOrder() {
        let p = CGPoint(x: -300, y: -50)
        let inner = CGRect(x: -304, y: -51, width: 8, height: 9)
        let outer = inner.insetBy(dx: -12, dy: -12)
        let adjacent = CGRect(x: -299, y: -50, width: 1, height: 1)
        for boxes in [[inner, outer, adjacent], [outer, adjacent, inner]] {
            XCTAssertEqual(snap(point: p, candidates: boxes, maxDistance: 10), inner)
        }
    }

    func testDistanceFromEdgesAndCorners() {
        let close = CGRect(x: 3, y: 4, width: 100, height: 100)
        let far = CGRect(x: -2, y: 6, width: 4, height: 1)
        XCTAssertEqual(snap(point: .zero, candidates: [far, close], maxDistance: 5), close)
        XCTAssertNil(snap(point: .zero, candidates: [close], maxDistance: 4.99))
        XCTAssertEqual(snap(point: CGPoint(x: 90, y: 3), candidates: [close], maxDistance: 1), close)
    }

    func testDegenerateCandidatesAndBoundary() {
        XCTAssertNil(snap(point: .zero, candidates: [.zero, .null, .infinite], maxDistance: 10))
        XCTAssertNil(snap(point: .zero, candidates: [], maxDistance: 1))
        let box = CGRect(x: -40, y: -40, width: 40, height: 40)
        XCTAssertEqual(snap(point: .zero, candidates: [box], maxDistance: 0), box)
    }

    func testEscapeTimeoutAndReset() {
        var escape = EscapePair()
        XCTAssertFalse(escape.register(at: 1))
        XCTAssertFalse(escape.register(at: 2))
        XCTAssertTrue(escape.register(at: 2.2))
        XCTAssertFalse(escape.register(at: 2.3))
    }
}
