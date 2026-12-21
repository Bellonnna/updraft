import AppKit
import Foundation
import UpdraftCore
import CUA

// updraft-demo <subcommand>
//   cua-bench   — CUA latency benchmark (implemented in CUABench.swift by Codex)
let args = CommandLine.arguments.dropFirst()
switch args.first {
case "rt-smoke": await RealtimeSmoke.run()
case "cua-bench":
    await DemoCommands.cuaBench(Array(args.dropFirst()))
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
