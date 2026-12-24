import Foundation
import UpdraftCore
import Executors

/// `updraft-demo exec-smoke [codex|claude] "<goal>"` — runs one real task through TaskHub and prints events.
enum ExecSmoke {
    static func run(_ args: [String]) async {
        let which = args.first ?? "codex"
        let goal = args.dropFirst().first ?? "只回复两个字：收到。不要调用任何工具。"
        let hub = TaskHub()
        let cwd = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
        if which == "claude" {
            await hub.register(ClaudeCodeExecutor(config: .init(cwd: cwd, permissionMode: "plan")))
        } else {
            var cfg = CodexAppServerExecutor.Config(cwd: cwd, sandbox: "read-only", approvalPolicy: "on-request")
            cfg.extraConfig = ["model_reasoning_effort": "low"]
            await hub.register(CodexAppServerExecutor(config: cfg))
        }
        let start = Date()
        let events = hub.events.subscribe()
        do {
            let id = try await hub.delegate(TaskSpec(goal: goal))
            for await e in events {
                let t = String(format: "%6.2fs", Date().timeIntervalSince(start))
                switch e {
                case .progress(_, let p): print(t, "progress:", p)
                case .needsConfirmation(let tid, let p, _):
                    print(t, "needsConfirmation:", p, "→ auto-reject in smoke test")
                    try? await hub.confirm(tid, approved: false)
                case .taskChanged(let s):
                    print(t, "state:", s.state)
                    if s.id == id, s.state.isTerminal { return }
                }
            }
        } catch {
            print("delegate failed:", error)
        }
    }
}
