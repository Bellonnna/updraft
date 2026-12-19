import Foundation
import UpdraftCore

// updraft-demo <subcommand>
//   cua-bench   — CUA latency benchmark (implemented in CUABench.swift by Codex)
let args = CommandLine.arguments.dropFirst()
switch args.first {
case "cua-bench":
    await DemoCommands.cuaBench(Array(args.dropFirst()))
case "exec-smoke":
    await ExecSmoke.run(Array(args.dropFirst()))
    exit(0)
default:
    print("usage: updraft-demo cua-bench [options]")
}
