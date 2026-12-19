import XCTest
@testable import Overlay

final class OverlayTests: XCTestCase {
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
