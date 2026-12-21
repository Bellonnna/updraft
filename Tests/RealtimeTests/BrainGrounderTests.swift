import Foundation
import XCTest
@testable import Realtime
import UpdraftCore

private final class FakeGrounderBrain: ChatBrain, @unchecked Sendable {
    let id = "fake-grounder"
    private let lock = NSLock()
    private var _starts = 0
    private var _closes = 0
    private var _cancels = 0
    private var _sent: [(text: String, imageJPEG: Data?)] = []
    private var _scripts: [[BrainEvent]]
    private var _hang: Bool
    private var open: AsyncStream<BrainEvent>.Continuation?

    var starts: Int { lock.withLock { _starts } }
    var closes: Int { lock.withLock { _closes } }
    var cancels: Int { lock.withLock { _cancels } }
    var sent: [(text: String, imageJPEG: Data?)] { lock.withLock { _sent } }

    init(replies: [String] = [], scripts: [[BrainEvent]] = [], hang: Bool = false) {
        if !scripts.isEmpty {
            self._scripts = scripts
        } else {
            self._scripts = replies.map { [.textDelta($0), .turnDone] }
        }
        self._hang = hang
    }

    func start(instructions: String, tools: [ToolSpec]) async throws {
        lock.withLock { _starts += 1 }
    }

    func send(text: String, imageJPEG: Data?) async throws -> AsyncStream<BrainEvent> {
        let (stream, cont) = AsyncStream<BrainEvent>.makeStream()
        let (events, shouldHang) = lock.withLock { () -> ([BrainEvent], Bool) in
            _sent.append((text, imageJPEG))
            open = cont
            let next = _scripts.isEmpty ? [] : _scripts.removeFirst()
            return (next, _hang)
        }
        for event in events { cont.yield(event) }
        if !shouldHang { cont.finish() }
        return stream
    }

    func submitToolResult(callID: String, outputJSON: String) async {}

    func cancelTurn() async {
        lock.withLock {
            _cancels += 1
            open?.finish()
            open = nil
        }
    }

    func close() async {
        lock.withLock {
            _closes += 1
            open?.finish()
            open = nil
        }
    }
}

private final class BrainFactory: @unchecked Sendable {
    private let lock = NSLock()
    private var queue: [FakeGrounderBrain]
    private var _created: [FakeGrounderBrain] = []
    var created: [FakeGrounderBrain] { lock.withLock { _created } }

    init(_ brains: [FakeGrounderBrain]) {
        self.queue = brains
    }

    func next() -> any ChatBrain {
        lock.withLock {
            let brain = queue.isEmpty ? FakeGrounderBrain() : queue.removeFirst()
            _created.append(brain)
            return brain
        }
    }
}

final class BrainGrounderTests: XCTestCase {
    func testParseSkipsSpokenPreamble() {
        XCTAssertEqual(BrainGrounder.parse("好的。POINT 12 34", width: 100, height: 100), .point(GroundedPoint(x: 12, y: 34)))
        XCTAssertEqual(BrainGrounder.parse("我看一下。NONE 没有这个按钮", width: 100, height: 100), .notFound("没有这个按钮"))
    }

    func testParseVariants() {
        XCTAssertEqual(BrainGrounder.parse("POINT 12 34", width: 100, height: 100), .point(GroundedPoint(x: 12, y: 34)))
        XCTAssertEqual(BrainGrounder.parse("POINT: (12, 34)", width: 100, height: 100), .point(GroundedPoint(x: 12, y: 34)))
        XCTAssertEqual(BrainGrounder.parse("12,34", width: 100, height: 100), .point(GroundedPoint(x: 12, y: 34)))
        XCTAssertEqual(BrainGrounder.parse("POINT：（12.5，34.25）。", width: 100, height: 100), .point(GroundedPoint(x: 12.5, y: 34.25)))
        XCTAssertEqual(BrainGrounder.parse("  12， 34 .  ", width: 100, height: 100), .point(GroundedPoint(x: 12, y: 34)))
        XCTAssertEqual(BrainGrounder.parse("POINT 0 0", width: 100, height: 100), .point(GroundedPoint(x: 0, y: 0)))
        XCTAssertEqual(BrainGrounder.parse("POINT 99.5 99.5", width: 100, height: 100), .point(GroundedPoint(x: 99.5, y: 99.5)))

        XCTAssertEqual(BrainGrounder.parse("NONE 找不到蓝色提交按钮", width: 100, height: 100), .notFound("找不到蓝色提交按钮"))
        XCTAssertEqual(BrainGrounder.parse("NONE：被弹窗挡住了", width: 100, height: 100), .notFound("被弹窗挡住了"))
        XCTAssertEqual(BrainGrounder.parse("NONE", width: 100, height: 100), .notFound("未找到目标"))

        XCTAssertEqual(BrainGrounder.parse("POINT -1 10", width: 100, height: 100), .notFound("坐标超出截图范围"))
        XCTAssertEqual(BrainGrounder.parse("POINT 100 50", width: 100, height: 100), .notFound("坐标超出截图范围"))
        XCTAssertEqual(BrainGrounder.parse("POINT 50 100", width: 100, height: 100), .notFound("坐标超出截图范围"))
        XCTAssertEqual(BrainGrounder.parse("POINT 250 300", width: 100, height: 100), .notFound("坐标超出截图范围"))

        XCTAssertNil(BrainGrounder.parse("", width: 100, height: 100))
        XCTAssertNil(BrainGrounder.parse("   ", width: 100, height: 100))
        XCTAssertNil(BrainGrounder.parse("按钮大概在屏幕左上角", width: 100, height: 100))
        XCTAssertNil(BrainGrounder.parse("POINT 12", width: 100, height: 100))
        XCTAssertNil(BrainGrounder.parse("POINT 12 34 56", width: 100, height: 100))
        XCTAssertNil(BrainGrounder.parse("POINT abc def", width: 100, height: 100))
    }

    func testLocateRoundTripAndBrainReuse() async throws {
        let brain = FakeGrounderBrain(scripts: [
            [.textDelta("POINT "), .textDelta("120 85"), .turnDone],
            [.textDelta("POINT: (400, 300)"), .turnDone],
        ])
        let factory = BrainFactory([brain])
        let grounder = BrainGrounder(makeBrain: { factory.next() })
        let jpeg1 = Data([0xFF, 0xD8, 0x01, 0x02])
        let jpeg2 = Data([0xFF, 0xD8, 0x03, 0x04])

        let first = try await grounder.locate(imageJPEG: jpeg1, pixelWidth: 800, pixelHeight: 600, target: "蓝色 Submit 按钮")
        XCTAssertEqual(first, .point(GroundedPoint(x: 120, y: 85)))
        XCTAssertEqual(brain.sent.count, 1)
        XCTAssertEqual(brain.sent[0].imageJPEG, jpeg1)
        XCTAssertTrue(brain.sent[0].text.contains("新截图，和之前的无关"))
        XCTAssertTrue(brain.sent[0].text.contains("800×600"))
        XCTAssertTrue(brain.sent[0].text.contains("蓝色 Submit 按钮"))

        let second = try await grounder.locate(imageJPEG: jpeg2, pixelWidth: 800, pixelHeight: 600, target: "2048 棋盘左上角格子")
        XCTAssertEqual(second, .point(GroundedPoint(x: 400, y: 300)))
        XCTAssertEqual(factory.created.count, 1)
        XCTAssertEqual(brain.starts, 1)
        XCTAssertEqual(brain.sent.count, 2)
        XCTAssertEqual(brain.closes, 0)
    }

    func testBrainIsRecycledSoScreenshotsDoNotPileUp() async throws {
        let first = FakeGrounderBrain(replies: Array(repeating: "POINT 10 10", count: 6))
        let second = FakeGrounderBrain(replies: ["POINT 20 20"])
        let factory = BrainFactory([first, second])
        let grounder = BrainGrounder(makeBrain: { factory.next() }, timeout: .seconds(5))
        for _ in 0..<6 {
            let r = try await grounder.locate(imageJPEG: Data([1]), pixelWidth: 100, pixelHeight: 100, target: "x")
            XCTAssertEqual(r, .point(GroundedPoint(x: 10, y: 10)))
        }
        XCTAssertEqual(factory.created.count, 1)
        let r = try await grounder.locate(imageJPEG: Data([1]), pixelWidth: 100, pixelHeight: 100, target: "x")
        XCTAssertEqual(r, .point(GroundedPoint(x: 20, y: 20)))
        XCTAssertEqual(factory.created.count, 2)
        XCTAssertEqual(first.closes, 1)
    }

    func testUnparseableReplyReturnsNotFound() async throws {
        let brain = FakeGrounderBrain(replies: ["我不太确定在哪里"])
        let grounder = BrainGrounder(makeBrain: { brain })
        let answer = try await grounder.locate(imageJPEG: Data([1, 2]), pixelWidth: 400, pixelHeight: 300, target: "设置按钮")
        XCTAssertEqual(answer, .notFound("模型没有给出坐标"))
        XCTAssertEqual(brain.closes, 0)
    }

    func testBrainErrorThrowsAndCreatesFreshBrainNextTime() async throws {
        let broken = FakeGrounderBrain(scripts: [[.error("quota exceeded"), .turnDone]])
        let healthy = FakeGrounderBrain(replies: ["POINT 50 60"])
        let factory = BrainFactory([broken, healthy])
        let grounder = BrainGrounder(makeBrain: { factory.next() })

        do {
            _ = try await grounder.locate(imageJPEG: Data([1]), pixelWidth: 200, pixelHeight: 200, target: "确定")
            XCTFail("Expected BrainGrounderError.brainError")
        } catch let error as BrainGrounderError {
            XCTAssertEqual(error, .brainError("quota exceeded"))
        }
        XCTAssertEqual(broken.closes, 1)

        let retry = try await grounder.locate(imageJPEG: Data([2]), pixelWidth: 200, pixelHeight: 200, target: "确定")
        XCTAssertEqual(retry, .point(GroundedPoint(x: 50, y: 60)))
        XCTAssertEqual(factory.created.count, 2)
        XCTAssertEqual(healthy.starts, 1)
    }

    func testTimeoutCancelsTurnAndThrows() async throws {
        let hanging = FakeGrounderBrain(scripts: [[.textDelta("POINT ")]], hang: true)
        let grounder = BrainGrounder(makeBrain: { hanging }, timeout: .milliseconds(200))

        do {
            _ = try await grounder.locate(imageJPEG: Data([9]), pixelWidth: 300, pixelHeight: 300, target: "开始游戏")
            XCTFail("Expected BrainGrounderError.timeout")
        } catch let error as BrainGrounderError {
            XCTAssertEqual(error, .timeout(.milliseconds(200)))
        }
        XCTAssertGreaterThanOrEqual(hanging.cancels, 1)
        XCTAssertEqual(hanging.closes, 1)
    }
}
