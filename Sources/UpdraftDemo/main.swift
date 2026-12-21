import AppKit
import ScreenCaptureKit
import Foundation
import UpdraftCore
import CUA
import Triggers

// updraft-demo <subcommand>
//   cua-bench   — CUA latency benchmark (implemented in CUABench.swift by Codex)
let args = CommandLine.arguments.dropFirst()
switch args.first {
case "rt-smoke": await RealtimeSmoke.run()
case "cua-bench":
    await DemoCommands.cuaBench(Array(args.dropFirst()))
case "notice-demo":
    await NoticeDemo.run(Array(args.dropFirst()))
    exit(0)
case "overlay":
    await OverlayDemo.run(Array(args.dropFirst()))
    exit(0)
case "preroll":
    await PreRollDemo.run(Array(args.dropFirst()))
    exit(0)
case "cascade-smoke":
    await CascadeSmoke.run(Array(args.dropFirst()))
    exit(0)
case "ax-attr-timer":
    AXAttrTimer.run(Array(args.dropFirst()))
    exit(0)
case "literal-typing-check":
    _ = await MainActor.run { NSApplication.shared }
    await LiteralTypingCheck.run()
    exit(0)
case "presence":
    // presence [seconds]: print presence signals once a second (to check what Updraft would think of the user).
    let monitor = PresenceMonitor()
    let n = Int(args.dropFirst().first ?? "1") ?? 1
    for i in 0..<max(1, n) {
        let s = monitor.sample()
        print("idle=\(Int(s.idleSeconds))s locked=\(s.screenLocked) front=\(s.frontBundleID ?? "-") fullscreen=\(s.frontIsFullscreen) micOthers=\(s.micInUseByOthers) → \(Presence.classify(s, conversationActive: false, lastConversation: nil))")
        if i + 1 < n { try? await Task.sleep(for: .seconds(1)) }
    }
    exit(0)
case "win-shot":
    // win-shot <windowID> <png path>: per-window capture (works for Stage Manager strip windows).
    _ = await MainActor.run { NSApplication.shared }
    let rest = Array(args.dropFirst())
    guard rest.count == 2, let wid = UInt32(rest[0]) else { print("usage: win-shot <windowID> <png>"); exit(2) }
    do {
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
        guard let w = content.windows.first(where: { $0.windowID == wid }) else { print("window not found"); exit(1) }
        let cfg = SCStreamConfiguration()
        cfg.width = Int(w.frame.width * 2); cfg.height = Int(w.frame.height * 2)
        let cg: CGImage = try await SCScreenshotManager.captureImage(contentFilter: SCContentFilter(desktopIndependentWindow: w), configuration: cfg)
        let rep = NSBitmapImageRep(cgImage: cg)
        try rep.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: rest[1]))
        print("saved \(cg.width)x\(cg.height) frame=\(w.frame) onScreen=\(w.isOnScreen)")
    } catch { print("capture failed: \(error)") }
    exit(0)
case "ax-link":
    AXLinkPress.run(Array(args.dropFirst()))
    exit(0)
case "ax-probe":
    _ = await MainActor.run { NSApplication.shared }
    await AXProbe.run(Array(args.dropFirst()))
    exit(0)
case "progress-bench":
    _ = await MainActor.run { NSApplication.shared }   // ScreenCaptureKit needs a WindowServer connection
    print(await CUADiagnostics.measureProgressCapture(windowID: args.dropFirst().first.flatMap(UInt32.init)))
    exit(0)
case "ground":
    await GroundSmoke.run(Array(args.dropFirst()))
    exit(0)
case "exec-smoke":
    await ExecSmoke.run(Array(args.dropFirst()))
    exit(0)
default:
    print("usage: updraft-demo cua-bench | overlay | preroll | cascade-smoke [model] | exec-smoke [codex|claude] [goal] | ground <jpg> <W> <H> \"<target>\" [model]")
}
