import XCTest
@testable import Interaction
import UpdraftCore

/// A microphone the test speaks into, and a speaker that counts.
final class PushAudio: AudioIO, @unchecked Sendable {
    private let lock = NSLock()
    private var _played = 0
    private var conts: [AsyncStream<Data>.Continuation] = []
    var played: Int { lock.withLock { _played } }
    func micStream() -> AsyncStream<Data> {
        let (stream, cont) = AsyncStream.makeStream(of: Data.self)
        lock.withLock { conts.append(cont) }
        return stream
    }
    func speak(_ bytes: Int) { for c in lock.withLock({ conts }) { c.yield(Data(count: bytes)) } }
    func play(_ pcm: Data, sampleRate: Int) { lock.withLock { _played += 1 } }
    func flushPlayback() {}
}

final class StateHUD: HUDSink, @unchecked Sendable {
    private let lock = NSLock()
    private var _states: [HUDState] = []
    var states: [HUDState] { lock.withLock { _states } }
    func setState(_ s: HUDState) async { lock.withLock { _states.append(s) } }
    func toast(_ text: String) async {}
    func showTasks(_ tasks: [TaskSnapshot]) async {}
}

/// Typing instead of talking: the room (a meeting) is never sent, the answer is on screen unless the user asked
/// for voice, and the hotkey turns the session back into a spoken one.
final class TypedInputTests: XCTestCase {
    private func settle() async { try? await Task.sleep(for: .milliseconds(80)) }

    func testTypedSessionSendsTheTextButNeverTheMicrophone() async throws {
        let p = FakeProvider(), audio = PushAudio(), hud = StateHUD()
        let ic = InteractionController(provider: p, hub: TaskHub(), hud: hud, context: FakeContext(), audio: audio)
        try await ic.sendTyped("  金价多少  ")
        let typing = await ic.typing, style = await ic.style
        XCTAssertTrue(typing)
        XCTAssertEqual(style, .text, "typed answers are on screen by default")
        XCTAssertTrue(p.log.contains("context:"), "the pre-roll transcript is the room, not the user: \(p.log)")
        XCTAssertFalse(p.log.contains("audio:32"), "no pre-roll audio either")
        XCTAssertEqual(p.log.last, "text:【打字输入，回答会显示成文字，不会出声】金价多少")
        XCTAssertTrue(hud.states.contains(.typing))
        audio.speak(64)
        await settle()
        XCTAssertFalse(p.log.contains("audio:64"), "the microphone stays off the wire while typing")
        await ic.onProvider(.audioOut(Data([0, 0]), sampleRate: 24000))
        XCTAssertEqual(audio.played, 0, "text only: nothing plays")
        await ic.onProvider(.assistantTurnDone)
        XCTAssertEqual(hud.states.last, .typing)

        try await ic.wake(.hotkey)   // "I can talk now"
        let after = await ic.typing, voiceStyle = await ic.style
        XCTAssertFalse(after)
        XCTAssertEqual(voiceStyle, .captions)
        XCTAssertEqual(hud.states.last, .listening)
        audio.speak(48)
        await settle()
        XCTAssertTrue(p.log.contains("audio:48"))
        await ic.stop()
    }

    func testTypedWithVoiceSpeaksAndStandbyEndsTheTypedSession() async throws {
        let p = FakeProvider(), audio = PushAudio()
        let ic = InteractionController(provider: p, hub: TaskHub(), audio: audio)
        try await ic.sendTyped("念给我听", replyStyle: .captions)
        XCTAssertEqual(p.log.last, "text:【打字输入，回答会念出来，同时显示文字】念给我听")
        await ic.onProvider(.audioOut(Data([0, 0]), sampleRate: 24000))
        XCTAssertEqual(audio.played, 1)
        await ic.goStandby()
        let typing = await ic.typing
        XCTAssertFalse(typing)
        try await ic.sendTyped("   ")
        XCTAssertEqual(p.log.filter { $0.hasPrefix("text:") }.count, 1, "blank messages are ignored")
        await ic.stop()
    }

    func testModelStyleSwitchWhileTypingIsNotRemembered() async throws {
        let p = FakeProvider()
        let ic = InteractionController(provider: p, hub: TaskHub())
        let remembered = Remembered()
        await ic.setOnReplyStyle { remembered.add($0) }
        try await ic.sendTyped("可以说话了")
        _ = await ic.handleTool(name: "set_reply_style", argumentsJSON: #"{"style":"captions"}"#)
        let style = await ic.style, voice = await ic.replyStyle
        XCTAssertEqual(style, .captions)
        XCTAssertEqual(voice, .captions, "the spoken-session style is untouched (default)")
        XCTAssertTrue(remembered.values.isEmpty, "only the typing box's switch is remembered for typed sessions")
        await ic.stop()
    }

    func testRepeatingTheCurrentStyleSaysNothing() async throws {
        let hud = RecordingHUD()
        let ic = InteractionController(provider: FakeProvider(), hub: TaskHub(), hud: hud)
        try await ic.sendTyped("你好")   // typed: already text only
        _ = await ic.handleTool(name: "set_reply_style", argumentsJSON: #"{"style":"text"}"#)
        XCTAssertTrue(hud.toasts.isEmpty, "a no-op switch shows no toast: \(hud.toasts)")
        _ = await ic.handleTool(name: "set_reply_style", argumentsJSON: #"{"style":"captions"}"#)
        XCTAssertEqual(hud.toasts, ["回答方式：说话＋字幕"])
        await ic.stop()
    }

    func testMutedGateDropsEverything() {
        let g = MicGate(), p = FakeProvider()
        g.mute(true)
        XCTAssertFalse(g.pass(Data(count: 1)))
        g.hold()
        XCTAssertFalse(g.pass(Data(count: 2)))
        g.release(to: p)
        XCTAssertTrue(p.log.isEmpty, "nothing was buffered for later either")
        g.mute(false)
        XCTAssertTrue(g.pass(Data(count: 3)))
    }

    final class Remembered: @unchecked Sendable {
        private let lock = NSLock()
        private var _values: [ReplyStyle] = []
        var values: [ReplyStyle] { lock.withLock { _values } }
        func add(_ s: ReplyStyle) { lock.withLock { _values.append(s) } }
    }
}
