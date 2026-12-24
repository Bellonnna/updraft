import AppKit
import DesignSystem
import QuartzCore

struct MeterEnvelope {
    private(set) var value: CGFloat = 0

    mutating func advance(to target: CGFloat, elapsed: TimeInterval) {
        let duration = target > value ? DS.Motion.meterAttack : DS.Motion.meterRelease
        // Time-based smoothing is independent of display refresh rate.
        value += (target - value) * (1 - exp(-3 * max(0, elapsed) / duration))
    }

    func height(index: Int, phase: Double, reduced: Bool) -> CGFloat {
        let wave = reduced ? 0 : (1 + sin(phase + Double(index) * 2 * .pi / 3)) / 2
        let breath = wave * (1 - value)
        let weight = [0.58, 0.90, 0.72][index] + wave * 0.10
        return DS.Space.xs + breath + (DS.HUD.barHeight - DS.Space.xs) * value * weight
    }
}

@MainActor
final class HUDIndicator: NSView {
    // A display link retains its target. Keep the HUD out of that ownership chain.
    @MainActor
    private final class Tick: NSObject {
        weak var indicator: HUDIndicator?
        @objc func frame(_ link: CADisplayLink) {
            guard let indicator else { link.invalidate(); return }
            indicator.advance(link)
        }
    }

    private var link: CADisplayLink?
    private var meter = MeterEnvelope()
    private var phase: Double = 0
    private var reduced = DS.Motion.reduced
    private var previousTick: CFTimeInterval?

    var status: HUDStatus = .standby {
        didSet {
            guard oldValue != status else { return }
            invalidateIntrinsicContentSize()
            needsDisplay = true
            if !status.showsMeter { meter = MeterEnvelope(); level = 0 }
            refreshMotion()
            if oldValue.showsMeter != status.showsMeter, window?.isVisible == true {
                let fade = CATransition()
                fade.type = .fade
                fade.duration = DS.Motion.standard
                layer?.add(fade, forKey: "indicatorFade")
                if !reduced {
                    let scale = CAKeyframeAnimation(keyPath: "transform.scale")
                    scale.values = [1, DS.HUD.dot / DS.HUD.barHeight, 1]
                    scale.duration = DS.Motion.standard
                    scale.calculationMode = .cubic
                    layer?.add(scale, forKey: "indicatorScale")
                }
            }
        }
    }

    var level: CGFloat = 0 {
        didSet {
            // No animation loop in an offscreen gallery or a hidden panel.
            if link == nil && status.showsMeter {
                meter.advance(to: level, elapsed: .infinity)
                needsDisplay = true
            }
        }
    }

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        NSWorkspace.shared.notificationCenter.addObserver(self, selector: #selector(refreshMotion),
            name: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification, object: nil)
    }

    required init?(coder: NSCoder) { fatalError("Programmatic HUD indicator") }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        stop()
        let center = NotificationCenter.default
        center.removeObserver(self, name: NSWindow.didChangeOcclusionStateNotification, object: nil)
        center.removeObserver(self, name: NSWindow.willCloseNotification, object: nil)
        if let window {
            center.addObserver(self, selector: #selector(refreshMotion),
                name: NSWindow.didChangeOcclusionStateNotification, object: window)
            center.addObserver(self, selector: #selector(stop), name: NSWindow.willCloseNotification, object: window)
        }
        refreshMotion()
    }

    @objc func stop() {
        link?.invalidate()
        link = nil
        previousTick = nil
        layer?.removeAnimation(forKey: "thinking")
    }

    @objc func refreshMotion() {
        reduced = DS.Motion.reduced
        if reduced { layer?.removeAnimation(forKey: "indicatorScale") }
        guard window?.isVisible == true else { stop(); return }
        if status.showsMeter {
            layer?.removeAnimation(forKey: "thinking")
            if link == nil {
                let tick = Tick()
                tick.indicator = self
                let driver = displayLink(target: tick, selector: #selector(Tick.frame(_:)))
                driver.add(to: .main, forMode: .common)
                link = driver
            }
        } else {
            stop()
            if status == .thinking && !reduced {
                let breath = CABasicAnimation(keyPath: "opacity")
                breath.fromValue = 1
                breath.toValue = DS.Motion.thinkingOpacity
                breath.autoreverses = true
                breath.duration = DS.Motion.thinkingPeriod / 2
                breath.repeatCount = .infinity
                breath.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
                layer?.add(breath, forKey: "thinking")
            }
        }
    }

    private func advance(_ link: CADisplayLink) {
        guard window?.isVisible == true, status.showsMeter else { stop(); return }
        let elapsed = link.targetTimestamp - (previousTick ?? link.timestamp)
        previousTick = link.targetTimestamp
        meter.advance(to: level, elapsed: elapsed)
        phase = link.targetTimestamp * 2 * .pi / DS.Motion.thinkingPeriod
        needsDisplay = true
    }

    override var intrinsicContentSize: NSSize {
        let width = status.showsMeter ? 3 * DS.HUD.barWidth + 2 * DS.Space.xxs : DS.HUD.dot
        return NSSize(width: width, height: DS.HUD.barHeight)
    }

    override func draw(_ dirtyRect: NSRect) {
        let color: NSColor = switch status {
        case .standby: DS.Color.Status.standby
        case .thinking: DS.Color.Status.thinking
        case .acting: DS.Color.Status.acting
        case .listening, .typing: DS.Color.Status.listening
        case .speaking: DS.Color.Status.speaking
        }
        color.setFill()
        if status.showsMeter {
            let width = DS.HUD.barWidth
            for i in 0..<3 {
                let height = meter.height(index: i, phase: phase, reduced: reduced)
                let rect = CGRect(x: CGFloat(i) * (width + DS.Space.xxs), y: bounds.midY - height / 2,
                                  width: width, height: height)
                NSBezierPath(roundedRect: rect, xRadius: width / 2, yRadius: width / 2).fill()
            }
        } else {
            let radius = DS.HUD.dot / 2
            NSBezierPath(ovalIn: CGRect(x: bounds.midX - radius, y: bounds.midY - radius,
                                       width: DS.HUD.dot, height: DS.HUD.dot)).fill()
        }
    }
}
