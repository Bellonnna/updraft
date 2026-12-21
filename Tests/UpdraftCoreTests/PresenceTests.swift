import XCTest
@testable import UpdraftCore

final class PresenceTests: XCTestCase {
    let now = Date(timeIntervalSince1970: 1_000_000)

    func classify(_ s: PresenceSignals, active: Bool = false, talkedAgo: TimeInterval? = nil, frontThen: String? = nil) -> Presence {
        Presence.classify(s, conversationActive: active, lastConversation: talkedAgo.map { now.addingTimeInterval(-$0) },
                          frontAtConversation: frontThen, now: now)
    }

    func testDelegatingAndStayingPutIsStillTogether() {
        let xcode = PresenceSignals(idleSeconds: 3, frontBundleID: "com.apple.dt.Xcode")
        XCTAssertEqual(classify(xcode, talkedAgo: 200, frontThen: "com.apple.dt.Xcode"), .engaged)
        // Switched app, went full screen, walked away, or too long ago: no longer watching us.
        XCTAssertEqual(classify(xcode, talkedAgo: 200, frontThen: "com.apple.Safari"), .busy(fullscreen: false))
        var fs = xcode; fs.frontIsFullscreen = true
        XCTAssertEqual(classify(fs, talkedAgo: 200, frontThen: "com.apple.dt.Xcode"), .busy(fullscreen: true))
        var idle = xcode; idle.idleSeconds = 400
        XCTAssertEqual(classify(idle, talkedAgo: 200, frontThen: "com.apple.dt.Xcode"), .away)
        XCTAssertEqual(classify(xcode, talkedAgo: 700, frontThen: "com.apple.dt.Xcode"), .busy(fullscreen: false))
    }

    func testWatchingIsNotAway() {
        XCTAssertEqual(classify(.init(idleSeconds: 900, frontIsFullscreen: true)), .busy(fullscreen: true))
        XCTAssertEqual(classify(.init(idleSeconds: 900, frontKeepsDisplayAwake: true)), .busy(fullscreen: false))
        XCTAssertEqual(classify(.init(idleSeconds: 900)), .away)
    }

    func testClassify() {
        XCTAssertEqual(classify(.init(idleSeconds: 2)), .busy(fullscreen: false))
        XCTAssertEqual(classify(.init(idleSeconds: 2, frontIsFullscreen: true)), .busy(fullscreen: true))
        XCTAssertEqual(classify(.init(idleSeconds: 299)), .busy(fullscreen: false))
        XCTAssertEqual(classify(.init(idleSeconds: 300)), .away)
        XCTAssertEqual(classify(.init(idleSeconds: 2), active: true), .engaged)
        XCTAssertEqual(classify(.init(idleSeconds: 2), talkedAgo: 30), .engaged)
        XCTAssertEqual(classify(.init(idleSeconds: 2), talkedAgo: 61), .busy(fullscreen: false))
        // Engaged wins over idleness: the user may be listening without touching anything.
        XCTAssertEqual(classify(.init(idleSeconds: 900), active: true), .engaged)
        // Lock and calls outrank everything.
        XCTAssertEqual(classify(.init(idleSeconds: 2, screenLocked: true), active: true), .locked)
        XCTAssertEqual(classify(.init(idleSeconds: 2, micInUseByOthers: true), active: true), .inCall)
        XCTAssertEqual(classify(.init(idleSeconds: 900, screenLocked: true, micInUseByOthers: true)), .locked)
        XCTAssertTrue(Presence.away.isAbsent); XCTAssertTrue(Presence.locked.isAbsent)
        XCTAssertFalse(Presence.busy(fullscreen: true).isAbsent)
    }

    /// The whole rules table, so a change to one cell is a deliberate test change.
    func testActPolicyTable() {
        let presences: [Presence] = [.engaged, .busy(fullscreen: false), .busy(fullscreen: true), .away, .locked, .inCall]
        func tag(_ d: ActDecision) -> String {
            switch d { case .go: "go"; case .goThenRestore: "restore"; case .waitForUser: "wait"; case .pause: "pause" }
        }
        let table: [StepNeed: [String]] = [
            .background: ["go", "go", "go", "go", "pause", "go"],
            .foreground: ["go", "wait", "wait", "restore", "pause", "pause"],
            .pointer: ["go", "wait", "wait", "restore", "pause", "pause"],
        ]
        for need in StepNeed.allCases {
            XCTAssertEqual(presences.map { tag(ActPolicy.decide(need, $0)) }, table[need], "\(need)")
        }
        XCTAssertTrue(ActPolicy.decide(.pointer, .away).allowsNow)
        XCTAssertFalse(ActPolicy.decide(.pointer, .inCall).allowsNow)
        if case .waitForUser(let r) = ActPolicy.decide(.pointer, .busy(fullscreen: false)) { XCTAssertTrue(r.contains("鼠标")) }
        else { XCTFail() }
    }

    func testNoticeFollowsPresence() {
        func d(_ p: NoticePriority, _ mode: InteractionMode, _ presence: Presence?) -> NoticeDecision {
            NoticePolicy.decide(p, .init(mode: mode, recentlyActive: true, presence: presence))
        }
        // Talking with us: voice, whatever else is going on.
        XCTAssertEqual(d(.normal, .active, .inCall), .speakNow)
        XCTAssertEqual(d(.normal, .active, .busy(fullscreen: true)), .speakNow)
        // Delegated and gone off to do something else: one quiet sentence on screen.
        XCTAssertEqual(d(.normal, .standby, .busy(fullscreen: true)), .banner)
        XCTAssertEqual(d(.urgent, .standby, .busy(fullscreen: false)), .banner)
        XCTAssertEqual(d(.normal, .standby, .inCall), .silentBanner)
        XCTAssertEqual(d(.urgent, .standby, .away), .holdForReturn)
        XCTAssertEqual(d(.normal, .standby, .locked), .holdForReturn)
        XCTAssertEqual(d(.normal, .standby, .engaged), .wakeAndSpeak)
        // Unknown presence keeps the old behaviour; ambient never interrupts.
        XCTAssertEqual(d(.normal, .standby, nil), .wakeAndSpeak)
        XCTAssertEqual(d(.ambient, .standby, .busy(fullscreen: false)), .hudOnly)
        XCTAssertEqual(d(.urgent, .off, .busy(fullscreen: false)), .hudOnly)
    }
}
