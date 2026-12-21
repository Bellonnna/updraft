import Foundation

/// A slider's range and value come from the live AX handle, never tool arguments.
struct SliderState: Sendable, Equatable {
    let value: Double
    let minimum: Double?
    let maximum: Double?
    let frame: CGRect

    func check(_ wanted: Double) throws {
        guard value.isFinite, wanted.isFinite,
              minimum.map({ $0.isFinite && wanted >= $0 }) ?? true,
              maximum.map({ $0.isFinite && wanted <= $0 }) ?? true
        else { throw CUAError.failure("滑块目标值无效或超出范围") }
    }

    func drag(to wanted: Double) throws -> CUAAction {
        try check(wanted)
        guard let minimum, let maximum, maximum > minimum, (maximum - minimum).isFinite,
              (minimum...maximum).contains(value), !frame.isEmpty, !frame.isInfinite,
              frame.width > frame.height, frame.width > 2 else {
            throw CUAError.failure("无法确认水平滑块的范围或轨道位置")
        }
        func point(_ v: Double) -> CGPoint {
            let fraction = (v - minimum) / (maximum - minimum)
            let x = frame.minX + frame.width * fraction
            return CGPoint(x: min(frame.maxX - 1, max(frame.minX + 1, x)), y: frame.midY)
        }
        return .drag(from: point(value), to: point(wanted))
    }

    func matches(_ wanted: Double, afterDrag: Bool) -> Bool {
        // A media slider has a finite knob width and may snap to nearby frames.
        let tolerance = afterDrag ? ((maximum ?? 0) - (minimum ?? 0)) * 0.02 : 0
        return abs(value - wanted) <= max(1e-6, tolerance)
    }
}

protocol SliderBackend: Sendable {
    func slider(_ ref: ElementRef, pid: pid_t) async throws -> SliderState
}

extension SliderBackend {
    /// Only a stable, unchanged value permits a second attempt via the pointer.
    func readBack(_ ref: ElementRef, pid: pid_t, before: SliderState, wanted: Double,
                  afterDrag: Bool) async throws -> Bool {
        let deadline = ContinuousClock.now + .milliseconds(200)
        var changed = false
        while true {
            try Task.checkCancellation()
            let current = try await slider(ref, pid: pid)
            guard current.minimum == before.minimum, current.maximum == before.maximum else { throw CUAError.stale }
            if current.value != before.value { changed = true }
            if current.matches(wanted, afterDrag: afterDrag), current.value != before.value || before.value == wanted {
                return true
            }
            guard ContinuousClock.now < deadline else {
                if changed || afterDrag {
                    throw CUAError.failure("滑块未到达目标值，当前值为 \(current.value)")
                }
                return false
            }
            try await Task.sleep(for: .milliseconds(25))
        }
    }
}
