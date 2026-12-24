import XCTest
@testable import Interaction
import UpdraftCore

final class TextOverlay: OverlaySink, @unchecked Sendable {
    struct Board: Equatable { let id: String; let title: String?; let text: String; let x: Double?; let y: Double? }
    private let lock = NSLock()
    private var _shown: [Annotation] = [], _boards: [Board] = [], _removed: [String?] = [], _captions: [(String, Bool)] = []
    var shown: [Annotation] { lock.withLock { _shown } }
    var boards: [Board] { lock.withLock { _boards } }
    var removed: [String?] { lock.withLock { _removed } }
    var captions: [(String, Bool)] { lock.withLock { _captions } }
    func show(_ a: Annotation) async { lock.withLock { _shown.append(a) } }
    func clear() async {}
    func board(id: String, title: String?, text: String, anchor: (x: Double, y: Double)?, seconds: Double) async {
        lock.withLock { _boards.append(Board(id: id, title: title, text: text, x: anchor?.x, y: anchor?.y)) }
    }
    func removeBoards(id: String?) async { lock.withLock { _removed.append(id) } }
    func caption(_ text: String, final: Bool) async { lock.withLock { _captions.append((text, final)) } }
}

final class CountingAudio: AudioIO, @unchecked Sendable {
    private let lock = NSLock()
    private var _played = 0
    var played: Int { lock.withLock { _played } }
    func micStream() -> AsyncStream<Data> { AsyncStream { _ in } }
    func play(_ pcm: Data, sampleRate: Int) { lock.withLock { _played += 1 } }
    func flushPlayback() {}
}

final class OverlayTextTests: XCTestCase {
    func testTextBoardToolsAndShotCoordinates() async throws {
        let p = FakeProvider(), v = FakeVision(), o = TextOverlay()
        let ic = InteractionController(provider: p, hub: TaskHub(), overlay: o, vision: v)
        try await ic.wake(.hotkey)
        let r = await ic.handleTool(name: "overlay_text", argumentsJSON: #"{"title":"金价","text":"- 国内 1020 元/克"}"#)
        XCTAssertTrue(r.contains(#""id":"b1""#), r)
        _ = await ic.handleTool(name: "overlay_text", argumentsJSON: #"{"id":"b1","text":"- 国内 1020 元/克\n- 国际 4350","x":10,"y":20,"shot_id":"s1"}"#)
        XCTAssertEqual(o.boards.map(\.id), ["b1", "b1"])
        XCTAssertEqual(o.boards.last?.x, 110)   // shot pixels → screen points
        XCTAssertEqual(o.boards.last?.y, 220)
        let empty = await ic.handleTool(name: "overlay_text", argumentsJSON: #"{"text":"  "}"#)
        XCTAssertTrue(empty.contains("error"))

        _ = await ic.handleTool(name: "overlay_box", argumentsJSON: #"{"x":0,"y":0,"width":50,"height":30,"label":"这里","shot_id":"s1"}"#)
        _ = await ic.handleTool(name: "overlay_arrow", argumentsJSON: #"{"from_x":1,"from_y":2,"to_x":3,"to_y":4}"#)
        XCTAssertEqual(o.shown, [.box(x: 100, y: 200, width: 50, height: 30, label: "这里"),
                                 .arrow(fromX: 1, fromY: 2, toX: 3, toY: 4, label: nil)])

        _ = await ic.handleTool(name: "overlay_clear", argumentsJSON: #"{"board_id":"b1"}"#)
        _ = await ic.handleTool(name: "overlay_clear", argumentsJSON: "{}")
        XCTAssertEqual(o.removed, ["b1", nil])
        let tools = await ic.allTools.map(\.name)
        XCTAssertTrue(["overlay_text", "overlay_box", "overlay_arrow", "set_reply_style"].allSatisfy(tools.contains))
        await ic.stop()
    }

    func testCaptionsMergeIncrementsAndFullText() {
        XCTAssertEqual(InteractionController.mergeCaption("", "金价"), "金价")
        XCTAssertEqual(InteractionController.mergeCaption("金价", "我写在"), "金价我写在")
        XCTAssertEqual(InteractionController.mergeCaption("金价我", "金价我写在右上角"), "金价我写在右上角")
    }

    func testTextStyleShowsCaptionsAndPlaysNothing() async throws {
        let p = FakeProvider(), o = TextOverlay(), audio = CountingAudio()
        var s = InteractionController.Settings()
        s.replyStyle = .voice
        let ic = InteractionController(provider: p, hub: TaskHub(), overlay: o, audio: audio, settings: s)
        try await ic.wake(.hotkey)
        await ic.onProvider(.audioOut(Data([0, 0]), sampleRate: 24000))
        await ic.onProvider(.assistantTranscript(text: "好的", final: false))
        XCTAssertEqual(audio.played, 1)
        XCTAssertTrue(o.captions.isEmpty, "voice only: no captions")

        let r = await ic.handleTool(name: "set_reply_style", argumentsJSON: #"{"style":"text"}"#)
        XCTAssertTrue(r.contains(#""style":"text""#), r)
        await ic.onProvider(.audioOut(Data([0, 0]), sampleRate: 24000))
        await ic.onProvider(.assistantTranscript(text: "金价", final: false))
        await ic.onProvider(.assistantTranscript(text: "写好了", final: false))
        await ic.onProvider(.assistantTurnDone)
        XCTAssertEqual(audio.played, 1, "text only: nothing plays")
        XCTAssertEqual(o.captions.map(\.0), ["金价", "金价写好了", "金价写好了"])
        XCTAssertEqual(o.captions.last?.1, true)
        let bad = await ic.handleTool(name: "set_reply_style", argumentsJSON: #"{"style":"loud"}"#)
        XCTAssertTrue(bad.contains("error"))
        await ic.stop()
    }
}

final class ActivityLineTests: XCTestCase {
    func testActivityNamesWhatIsBeingTouched() {
        XCTAssertEqual(InteractionController.activity("quick_open", ["search": "今日金价"]), "搜索「今日金价」")
        XCTAssertEqual(InteractionController.activity("quick_open", ["url": "play2048.co/x"]), "打开 play2048.co")
        XCTAssertEqual(InteractionController.activity("quick_open", ["app": "Google Chrome"]), "打开 Google Chrome")
        XCTAssertEqual(InteractionController.activity("quick_act", ["app": "com.google.Chrome"]), "操作 Chrome")
        XCTAssertEqual(InteractionController.activity("quick_state", [:]), "查看 窗口")
    }
}
