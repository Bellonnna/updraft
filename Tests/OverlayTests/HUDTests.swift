import AppKit
import DesignSystem
import XCTest
@testable import Overlay

final class HUDTests: XCTestCase {
    @MainActor
    func testStopOnlyUsesDangerWhileHovered() async {
        _ = NSApplication.shared
        let hud = HUDView()
        hud.update(.listening, count: 0)
        let stop = hud.button
        XCTAssertEqual(stop.contentTintColor?.cgColor, DS.Color.textSecondary.cgColor)
        XCTAssertNotEqual(stop.contentTintColor?.cgColor, DS.Color.danger.cgColor)
        stop.updateHover(true)
        XCTAssertEqual(stop.contentTintColor?.cgColor, DS.Color.danger.cgColor)
        stop.updateHover(false)
        XCTAssertEqual(stop.contentTintColor?.cgColor, DS.Color.textSecondary.cgColor)
    }

    func testMeterRateIndependentReleaseAndBreathing() {
        var meter = MeterEnvelope()
        meter.advance(to: 1, elapsed: DS.Motion.meterAttack)
        XCTAssertGreaterThan(meter.value, 0.9)
        var subdivided = MeterEnvelope()
        for _ in 0..<4 { subdivided.advance(to: 1, elapsed: DS.Motion.meterAttack / 4) }
        XCTAssertEqual(meter.value, subdivided.value, accuracy: 0.0001)
        meter.advance(to: 0, elapsed: DS.Motion.meterAttack)
        XCTAssertGreaterThan(meter.value, 0.5)
        let quiet = MeterEnvelope()
        XCTAssertEqual(quiet.height(index: 0, phase: .pi / 2, reduced: true), DS.Space.xs)
        XCTAssertGreaterThan(quiet.height(index: 0, phase: .pi / 2, reduced: false), DS.Space.xs)
        XCTAssertNotEqual(quiet.height(index: 0, phase: 0, reduced: false),
                          quiet.height(index: 1, phase: 0, reduced: false))
    }

    func testHoverEndsOnlyWhenPointerLeavesTheSettledPill() {
        let area = CGRect(x: 0, y: 0, width: 1000, height: 800)
        let anchor = CGPoint(x: 500, y: 790)
        var state = HUDState()
        let dot = HUDState.frame(size: state.size(contentWidth: 80), anchor: anchor, in: area)
        state.hovering = true
        let pill = HUDState.frame(size: state.size(contentWidth: 80), anchor: anchor, in: area)
        XCTAssertTrue(pill.contains(CGPoint(x: dot.midX, y: dot.midY)), "the pill must cover the dot it grew from")
        // A spurious exit mid-spring: the pointer is still on the dot, so hover stays.
        XCTAssertTrue(HUDState.pointerStillOver(CGPoint(x: dot.midX, y: dot.midY), settled: pill))
        XCTAssertTrue(HUDState.pointerStillOver(CGPoint(x: pill.minX + 2, y: pill.midY), settled: pill))
        XCTAssertFalse(HUDState.pointerStillOver(CGPoint(x: pill.maxX + 10, y: pill.midY), settled: pill))
        XCTAssertFalse(HUDState.pointerStillOver(CGPoint(x: pill.midX, y: pill.minY - 10), settled: pill))
    }

    func testStandbyHoverAndActiveTransitions() {
        var state = HUDState()
        XCTAssertTrue(state.collapsed)
        XCTAssertEqual(state.size(contentWidth: DS.HUD.maxWidth),
                       CGSize(width: DS.HUD.collapsed, height: DS.HUD.collapsed))
        state.hovering = true
        XCTAssertFalse(state.collapsed)
        state.status = .listening
        state.hovering = false
        XCTAssertFalse(state.collapsed)
        XCTAssertTrue(state.status.showsMeter)
        state.status = .thinking
        XCTAssertFalse(state.status.showsMeter)
        state.status = .speaking
        XCTAssertTrue(state.status.showsMeter)
        state.status = .standby
        XCTAssertTrue(state.collapsed)
    }

    func testExpandedWidthIsBoundedAndGridAligned() {
        let state = HUDState(status: .acting)
        XCTAssertEqual(state.title(detail: " 操作 TextEdit "), "操作 TextEdit")
        XCTAssertEqual(state.size(contentWidth: 0).width, DS.HUD.minWidth)
        XCTAssertEqual(state.size(contentWidth: DS.HUD.maxWidth * 2).width, DS.HUD.maxWidth)
        let measured = state.size(contentWidth: DS.HUD.minWidth + DS.Space.xxs)
        XCTAssertEqual(measured.width.truncatingRemainder(dividingBy: DS.Space.xs), 0)
        XCTAssertEqual(measured.height, DS.HUD.height)
    }

    func testOffscreenPositionClampsOnRestoredScreen() {
        let visible = CGRect(x: -800, y: -200, width: 800, height: 600)
        let size = CGSize(width: DS.HUD.maxWidth, height: DS.HUD.height)
        let target = HUDState.frame(size: size, anchor: CGPoint(x: 2000, y: 1800), in: visible)
        XCTAssertEqual(target.maxX, visible.maxX)
        XCTAssertEqual(target.maxY, visible.maxY)
        XCTAssertTrue(visible.contains(target))
    }
}
