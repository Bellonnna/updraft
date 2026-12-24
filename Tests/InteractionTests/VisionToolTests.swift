import XCTest
@testable import Interaction
import UpdraftCore

final class FakeVision: VisionSource, @unchecked Sendable {
    private let lock = NSLock()
    private var _looks: [LookTarget] = []
    var looks: [LookTarget] { lock.withLock { _looks } }
    var stale = false
    var signature: [UInt8]?
    let changes: AsyncStream<Void>
    let fire: AsyncStream<Void>.Continuation
    init() { (changes, fire) = AsyncStream.makeStream(of: Void.self) }

    func look(_ target: LookTarget) async throws -> LookShot {
        lock.withLock { _looks.append(target) }
        let f = EncodedFrame(jpeg: Data([1, 2, 3]), capturedAt: Date(), displayID: 1, pixelWidth: 640, pixelHeight: 400,
                             pointsPerPixel: 1)
        return LookShot(id: "s\(looks.count)", frame: f, note: "\(target.rawValue) 区域", signature: lock.withLock { signature })
    }
    func toGlobal(shotID: String, x: Double, y: Double) async throws -> (x: Double, y: Double) {
        if stale { throw CancellationError() }
        return (x + 100, y + 200)
    }
    func watch(_ target: LookTarget, threshold: Double) -> AsyncStream<Void> { changes }
    var appLooks: [String] = []
    func lookApp(_ app: String) async throws -> LookShot {
        lock.withLock { appLooks.append(app) }
        let f = EncodedFrame(jpeg: Data([4]), capturedAt: Date(), displayID: 1, pixelWidth: 800, pixelHeight: 600,
                             pointsPerPixel: 1)
        return LookShot(id: "w1", frame: f, note: "\(app) 的窗口")
    }
}

final class RecordingOverlay: OverlaySink, @unchecked Sendable {
    private let lock = NSLock()
    private var _shown: [Annotation] = []
    var shown: [Annotation] { lock.withLock { _shown } }
    func show(_ a: Annotation) async { lock.withLock { _shown.append(a) } }
    func clear() async {}
}

final class VisionToolTests: XCTestCase {
    func testDeixisDetection() {
        XCTAssertTrue(InteractionController.isDeictic("帮我看看这个报错"))
        XCTAssertTrue(InteractionController.isDeictic("Can you fix this?"))
        XCTAssertFalse(InteractionController.isDeictic("今天天气怎么样"))
        XCTAssertFalse(InteractionController.isDeictic("thistle is a plant"))
    }

    func testLookToolAttachesFrameAndRateLimits() async throws {
        let p = FakeProvider(), v = FakeVision()
        let ic = InteractionController(provider: p, hub: TaskHub(), vision: v)
        try await ic.wake(.hotkey)
        let r1 = await ic.handleTool(name: "look_screen", argumentsJSON: #"{"target":"focus"}"#)
        XCTAssertTrue(r1.contains("attached") && r1.contains("s1"))
        let r2 = await ic.handleTool(name: "look_screen", argumentsJSON: #"{"target":"screen"}"#)
        XCTAssertTrue(r2.contains("skipped"))
        XCTAssertEqual(v.looks, [.focus])
        let tools = await ic.allTools.map(\.name)
        XCTAssertTrue(tools.contains("look_screen") && tools.contains("watch_screen"))
        await ic.stop()
    }

    func testLookScreenWithAppCapturesThatWindow() async throws {
        let p = FakeProvider(), v = FakeVision()
        let ic = InteractionController(provider: p, hub: TaskHub(), vision: v)
        try await ic.wake(.hotkey)
        let r = await ic.handleTool(name: "look_screen", argumentsJSON: #"{"target":"focus","app":"TextEdit"}"#)
        XCTAssertTrue(r.contains("w1") && r.contains("TextEdit 的窗口"), r)
        XCTAssertEqual(v.appLooks, ["TextEdit"])
        XCTAssertEqual(v.looks, [])
        await ic.stop()
    }

    func testDeicticTranscriptAutoLooksAtPointer() async throws {
        let p = FakeProvider(), v = FakeVision()
        let ic = InteractionController(provider: p, hub: TaskHub(), vision: v)
        try await ic.wake(.hotkey)
        await ic.onProvider(.userTranscript(text: "这个按钮是干嘛的", final: true))
        XCTAssertEqual(v.looks, [.pointer])
        XCTAssertTrue(p.log.contains { $0.contains("已附上鼠标附近的截图") })
        await ic.onProvider(.userTranscript(text: "这个呢", final: false))   // partials never trigger
        XCTAssertEqual(v.looks, [.pointer])
        await ic.stop()
    }

    func testOverlayMapsShotCoordinatesAndRejectsStale() async throws {
        let p = FakeProvider(), v = FakeVision(), o = RecordingOverlay()
        let ic = InteractionController(provider: p, hub: TaskHub(), overlay: o, vision: v)
        try await ic.wake(.hotkey)
        _ = await ic.handleTool(name: "overlay_point", argumentsJSON: #"{"x":10,"y":20,"shot_id":"s1"}"#)
        guard case .point(let x, let y, _)? = o.shown.first else { return XCTFail("no point") }
        XCTAssertEqual(x, 110); XCTAssertEqual(y, 220)
        v.stale = true
        let r = await ic.handleTool(name: "overlay_circle", argumentsJSON: #"{"x":1,"y":2,"shot_id":"s1"}"#)
        XCTAssertTrue(r.contains("截图坐标已失效"))
        XCTAssertEqual(o.shown.count, 1)
        await ic.stop()
    }

    func testWatchFiresNoticeAndCanBeCancelled() async throws {
        let p = FakeProvider(), v = FakeVision()
        let ic = InteractionController(provider: p, hub: TaskHub(), vision: v)
        try await ic.wake(.hotkey)
        let r = await ic.handleTool(name: "watch_screen", argumentsJSON: #"{"target":"focus","note":"进度条走完就提醒"}"#)
        XCTAssertTrue(r.contains("watching"))
        v.fire.yield(())
        try await Task.sleep(nanoseconds: 200_000_000)
        XCTAssertTrue(p.log.contains { $0.contains("触发") && $0.contains("进度条走完就提醒") })
        let all = await ic.handleTool(name: "watch_screen", argumentsJSON: #"{"target":"all"}"#)
        XCTAssertTrue(all.contains("不支持 all"))
        _ = await ic.handleTool(name: "watch_screen", argumentsJSON: #"{"target":"screen"}"#)
        let c = await ic.handleTool(name: "cancel_watch", argumentsJSON: #"{"watch_id":"all"}"#)
        XCTAssertTrue(c.contains("\"count\":1"))
        await ic.stop()
    }

    func testNoVisionToolsWithoutSource() async {
        let ic = InteractionController(provider: FakeProvider(), hub: TaskHub())
        let tools = await ic.allTools.map(\.name)
        XCTAssertFalse(tools.contains("look_screen"))
    }
}

final class TurnFrameChangeTests: XCTestCase {
    func testSmallFlickerIsNotAChange() {
        let a = [UInt8](repeating: 100, count: 1024)
        var b = a
        for i in 0..<5 { b[i] = 200 }          // a blinking caret / clock: a few cells
        XCTAssertFalse(InteractionController.visiblyChanged(a, b))
        for i in 0..<40 { b[i] = 200 }         // a new panel / scrolled page
        XCTAssertTrue(InteractionController.visiblyChanged(a, b))
    }

    func testMismatchedSignaturesCountAsChanged() {
        XCTAssertTrue(InteractionController.visiblyChanged([1, 2], [1, 2, 3]))
    }
}

final class ScriptedGrounder: ScreenGrounder, @unchecked Sendable {
    private let lock = NSLock()
    private var _calls: [(w: Int, h: Int, target: String)] = []
    var calls: [(w: Int, h: Int, target: String)] { lock.withLock { _calls } }
    let answer: GroundingAnswer
    init(_ answer: GroundingAnswer) { self.answer = answer }
    func locate(imageJPEG: Data, pixelWidth: Int, pixelHeight: Int, target: String) async throws -> GroundingAnswer {
        lock.withLock { _calls.append((pixelWidth, pixelHeight, target)) }
        return answer
    }
}

final class LocateToolTests: XCTestCase {
    func testOfferedOnlyWithGrounderAndVision() async {
        let withBoth = InteractionController(provider: FakeProvider(), hub: TaskHub(), vision: FakeVision(),
                                             grounder: ScriptedGrounder(.notFound("x")))
        let noGrounder = InteractionController(provider: FakeProvider(), hub: TaskHub(), vision: FakeVision())
        let noVision = InteractionController(provider: FakeProvider(), hub: TaskHub(), grounder: ScriptedGrounder(.notFound("x")))
        let a = await withBoth.allTools.map(\.name), b = await noGrounder.allTools.map(\.name), c = await noVision.allTools.map(\.name)
        XCTAssertTrue(a.contains("locate_on_screen"))
        XCTAssertFalse(b.contains("locate_on_screen"))
        XCTAssertFalse(c.contains("locate_on_screen"))
    }

    func testFoundPointIsMappedToScreenAndPointedAt() async throws {
        let p = FakeProvider(), v = FakeVision(), o = RecordingOverlay()
        let g = ScriptedGrounder(.point(GroundedPoint(x: 30, y: 40)))
        let ic = InteractionController(provider: p, hub: TaskHub(), overlay: o, vision: v, grounder: g)
        try await ic.wake(.hotkey)
        let r = await ic.handleTool(name: "locate_on_screen", argumentsJSON: #"{"target":"红色关闭按钮","app":"Preview"}"#)
        let o1 = try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(r.utf8)) as? [String: Any])
        XCTAssertEqual(o1["status"] as? String, "found")
        XCTAssertEqual(o1["screen_x"] as? Double, 130)
        XCTAssertEqual(o1["screen_y"] as? Double, 240)
        XCTAssertEqual(o1["shot_id"] as? String, "w1")
        XCTAssertEqual(v.appLooks, ["Preview"])
        XCTAssertEqual(g.calls.first?.w, 800)
        XCTAssertEqual(g.calls.first?.target, "红色关闭按钮")
        XCTAssertEqual(o.shown.count, 1)
        if case .point(let x, let y, _) = o.shown.first { XCTAssertEqual(x, 130); XCTAssertEqual(y, 240) }
        else { XCTFail("expected a pointer annotation") }

        // Without an app it looks at the screen under the mouse; show=false leaves the overlay alone.
        _ = await ic.handleTool(name: "locate_on_screen", argumentsJSON: #"{"target":"x","show":false}"#)
        XCTAssertEqual(v.looks, [.screen])
        XCTAssertEqual(o.shown.count, 1)
    }

    func testNotFoundAndStaleLayout() async throws {
        let v = FakeVision()
        let missing = InteractionController(provider: FakeProvider(), hub: TaskHub(), vision: v,
                                            grounder: ScriptedGrounder(.notFound("没看到")))
        let r1 = await missing.handleTool(name: "locate_on_screen", argumentsJSON: #"{"target":"x"}"#)
        XCTAssertTrue(r1.contains("not_found") && r1.contains("没看到"))

        v.stale = true
        let found = InteractionController(provider: FakeProvider(), hub: TaskHub(), vision: v,
                                          grounder: ScriptedGrounder(.point(GroundedPoint(x: 1, y: 1))))
        let r2 = await found.handleTool(name: "locate_on_screen", argumentsJSON: #"{"target":"x"}"#)
        XCTAssertTrue(r2.contains("error") && r2.contains("失效"))
        let r3 = await found.handleTool(name: "locate_on_screen", argumentsJSON: #"{"target":"  "}"#)
        XCTAssertTrue(r3.contains("缺少 target"))
    }
}

final class CoveredVision: VisionSource, @unchecked Sendable {
    let base = FakeVision()
    let owner: WindowOwner?
    init(owner: WindowOwner?) { self.owner = owner }
    func look(_ target: LookTarget) async throws -> LookShot { try await base.look(target) }
    func toGlobal(shotID: String, x: Double, y: Double) async throws -> (x: Double, y: Double) { (x, y) }
    func watch(_ target: LookTarget, threshold: Double) -> AsyncStream<Void> { base.watch(target, threshold: threshold) }
    func lookApp(_ app: String) async throws -> LookShot { try await base.lookApp(app) }
    func windowOwner(atX x: Double, y: Double) async -> WindowOwner? { owner }
}

final class LocateOcclusionTests: XCTestCase {
    func testCoveredTargetGetsNoClickableCoordinates() async throws {
        let o = RecordingOverlay()
        let ic = InteractionController(provider: FakeProvider(), hub: TaskHub(), overlay: o,
                                       vision: CoveredVision(owner: WindowOwner(name: "Safari", bundleID: "com.apple.Safari")),
                                       grounder: ScriptedGrounder(.point(GroundedPoint(x: 5, y: 5))))
        let r = await ic.handleTool(name: "locate_on_screen", argumentsJSON: #"{"target":"按钮","app":"Preview"}"#)
        XCTAssertTrue(r.contains("covered") && r.contains("Safari"))
        XCTAssertFalse(r.contains("screen_x"))
        XCTAssertTrue(o.shown.isEmpty)
    }

    func testOwnAppOnTopIsFine() async throws {
        let ic = InteractionController(provider: FakeProvider(), hub: TaskHub(),
                                       vision: CoveredVision(owner: WindowOwner(name: "预览", bundleID: "com.apple.Preview")),
                                       grounder: ScriptedGrounder(.point(GroundedPoint(x: 5, y: 5))))
        let r = await ic.handleTool(name: "locate_on_screen", argumentsJSON: #"{"target":"按钮","app":"com.apple.Preview"}"#)
        XCTAssertTrue(r.contains("\"found\"") && r.contains("screen_x"))
    }
}
