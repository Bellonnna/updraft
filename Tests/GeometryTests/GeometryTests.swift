import XCTest
import Geometry

final class GeometryTests: XCTestCase {
    private let main = CGRect(x: 0, y: 0, width: 1440, height: 900)
    private let left = CGRect(x: -1920, y: -180, width: 1920, height: 1080)
    private let below = CGRect(x: 0, y: 900, width: 1280, height: 800)

    func testGenerationTracksDisplayTransitionsNotPointerMotionWithinDisplay() throws {
        let fence = DisplayFrameFence()
        func layout(_ x: CGFloat, scale: CGFloat = 2) throws -> DisplayLayout {
            try DisplayLayout(primaryID: 2, screens: [(1, left, 1), (2, main, scale)],
                              pointer: CGPoint(x: x, y: 100), fence: fence)
        }
        let initial = try layout(50)
        XCTAssertEqual(try layout(0).generation, initial.generation)
        let moved = try layout(-1)
        XCTAssertEqual(moved.pointerDisplay.displayID, 1)
        XCTAssertEqual(moved.layoutVersion, initial.layoutVersion)
        XCTAssertEqual(moved.generation, initial.generation + 1)
        XCTAssertEqual(try layout(50).generation, initial.generation + 2)
        XCTAssertEqual(try layout(50, scale: 1).generation, initial.generation + 3)
        XCTAssertEqual(try layout(50).generation, initial.generation + 4)
    }

    func testMixedScalesAndNegativeOrigins() throws {
        let layout = try DisplayLayout(primaryID: 2, screens: [(1, left, 1), (2, main, 2), (3, below, 2)])
        XCTAssertEqual(layout.primary.displayID, 2)
        XCTAssertEqual(layout.quartzToAppKit(CGPoint(x: -400, y: -100)), CGPoint(x: -400, y: 1000))
        XCTAssertEqual(layout.quartzToAppKit(left), CGRect(x: -1920, y: 0, width: 1920, height: 1080))
        XCTAssertEqual(layout.quartzToAppKit(below), CGRect(x: 0, y: -800, width: 1280, height: 800))
        for d in layout.displays {
            let size = CGSize(width: d.frame.width * d.backingScale, height: d.frame.height * d.backingScale)
            let meta = try FrameMeta(pixelSize: size, quartzRegion: d.frame,
                                     displayID: d.displayID, layoutVersion: d.layoutVersion)
            let point = meta.pixelToQuartz(CGPoint(x: 100, y: 200))
            XCTAssertEqual(point.x, d.frame.minX + 100 / d.backingScale)
            XCTAssertEqual(point.y, d.frame.minY + 200 / d.backingScale)
            XCTAssertEqual(layout.appKitToQuartz(layout.quartzToAppKit(point)), point)
            XCTAssertEqual(layout.appKitToQuartz(layout.quartzToAppKit(d.frame)), d.frame)
        }
    }

    func testCroppedResizedFrame() throws {
        let meta = try FrameMeta(pixelSize: CGSize(width: 641, height: 360),
                                 quartzRegion: CGRect(x: -950, y: -40, width: 800, height: 450),
                                 displayID: 1, layoutVersion: 7)
        let center = CGPoint(x: 320.5, y: 180)
        XCTAssertEqual(meta.pixelToQuartz(center), CGPoint(x: -550, y: 185))
        XCTAssertEqual(meta.quartzToPixel(CGPoint(x: -550, y: 185)), center)
        XCTAssertThrowsError(try FrameMeta(pixelSize: .zero, quartzRegion: main, displayID: 1, layoutVersion: 7))
        XCTAssertThrowsError(try FrameMeta(pixelSize: main.size, quartzRegion: .null, displayID: 1, layoutVersion: 7))
    }

    func testVersionTracksGeometryAndScaleButNotListOrder() throws {
        let initial = try DisplayLayout(primaryID: 2, screens: [(2, main, 2), (1, left, 1)])
        let meta = try FrameMeta(pixelSize: left.size, quartzRegion: left,
                                 displayID: 1, layoutVersion: initial.layoutVersion)
        XCTAssertTrue(try DisplayLayout(primaryID: 2, screens: [(1, left, 1), (2, main, 2)]).isCurrent(meta))
        XCTAssertFalse(try DisplayLayout(primaryID: 2, screens: [(2, main, 1), (1, left, 1)]).isCurrent(meta))
        XCTAssertFalse(try DisplayLayout(primaryID: 2, screens: [(2, main, 2), (1, below, 1)]).isCurrent(meta))
        XCTAssertThrowsError(try DisplayLayout(primaryID: 2, screens: [(1, left, 1)]))
    }
}
