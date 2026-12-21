import CoreGraphics
import Foundation
import ScreenCaptureKit

/// Hardware measurements for the per-act progress sampler. Run inside Updraft.app (screen-recording permission):
/// `open -g -W -n build/Updraft.app --args --exec updraft-demo progress-bench [windowID]`. Captures stay in memory.
public enum CUADiagnostics {
    public static func measureProgressCapture(windowID requested: UInt32? = nil, iterations: Int = 50) async -> String {
        var out: [String] = []
        func stats(_ name: String, _ samples: [Double]) {
            let s = samples.sorted()
            guard !s.isEmpty else { out.append("\(name): no samples"); return }
            func p(_ q: Double) -> Double { s[max(0, Int(ceil(Double(s.count) * q)) - 1)] }
            out.append(String(format: "%@ n=%d p50=%.3fms p95=%.3fms max=%.3fms", name, s.count, p(0.5), p(0.95), s.last!))
        }
        guard CGPreflightScreenCaptureAccess() else { return "no screen-recording permission" }
        guard let content = try? await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: true),
              let window = content.windows.first(where: { w in
                  w.windowLayer == 0 && w.owningApplication?.processID != getpid()
                      && (requested.map { w.windowID == $0 } ?? (w.frame.width >= 200 && w.frame.height >= 200))
              }), let pid = window.owningApplication?.processID else { return "no suitable on-screen window" }
        out.append("window \(window.windowID) of \(window.owningApplication?.applicationName ?? "?") \(Int(window.frame.width))x\(Int(window.frame.height))")
        var checks = [Double]()
        for _ in 0..<iterations {
            let start = ContinuousClock.now
            guard WindowSnapshots.ownerPID(window.windowID) == pid else { return "window disappeared or changed owner" }
            checks.append(start.duration(to: .now).millisecondsDouble)
        }
        stats("CGWindow owner check", checks)
        var cold: [Double] = [], warm: [Double] = []
        var misses = 0
        for i in 0...iterations {
            let t = ContinuousClock.now
            let image: CGImage?
            do { image = try await WindowSnapshots.progressImage(pid: pid, windowID: window.windowID) }
            catch let error as WindowSnapshots.ThumbnailError {
                return (out + [error.description]).joined(separator: "\n")
            }
            catch { image = nil }
            let ms = t.duration(to: .now).millisecondsDouble
            if image == nil { misses += 1 }
            if i == 0 { cold.append(ms) } else { warm.append(ms) }
        }
        stats("SCK cold", cold)
        stats("SCK cached (misses \(misses))", warm)
        let sampler = WindowSampler(source: WindowSnapshots.progressImage)
        var pairs: [Double] = []
        var complete = 0
        for _ in 0..<iterations {
            let t = ContinuousClock.now
            let pending = sampler.start(pid: pid, window: window.windowID)
            let settle = AXSettle()
            settle.arm()
            if await sampler.finish(pending, pid: pid, window: window.windowID, settle: settle) != nil { complete += 1 }
            pairs.append(t.duration(to: .now).millisecondsDouble)
        }
        stats("act overhead, before/after pairs complete \(complete)/\(iterations)", pairs)
        return out.joined(separator: "\n")
    }
}
