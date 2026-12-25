import AppKit
import CUA
import Overlay
import UpdraftCore

/// `--consent-selftest`: the spoken-consent path end to end, without a model.
/// A scratch TextEdit file (created here, opened in the background) gets one harmless sensitive step (⌘Delete,
/// which asks first): the run must stop and park it; "不要" must leave the text alone; "可以" must run it.
/// `--keys-selftest`: ⌘Space, type 计算器 into Spotlight (no Return), then Esc. Log: consent-selftest.log.
@MainActor
enum ConsentSelfTest {
    static func run(overlay: OverlayController, leases: InputLeaseManager, keys: Bool) async {
        let log = AppLog(name: "consent-selftest", truncate: true)
        let ledger = ContextLedger()
        let confirmUI = OverlayConfirmationUI(controller: overlay)
        let deskSlot = Slot<ConsentDesk>()
        let told = Slot<[String]>()
        told.set([])
        let quick = CUAQuickActions(leases: leases) { parked in await MainActor.run { deskSlot.get()?.park(parked) } }
        let desk = ConsentDesk(confirmUI: confirmUI, overlay: overlay, quick: quick, ledger: ledger,
                               log: { log.write($0) }, tell: { text in told.set((told.get() ?? []) + [text]) })
        deskSlot.set(desk)
        func act(_ json: String) async -> String { await quick.perform(name: "quick_act", argumentsJSON: json) }
        func waitTold(_ n: Int) async {
            for _ in 0..<60 where (told.get() ?? []).count < n { try? await Task.sleep(for: .milliseconds(100)) }
        }

        if keys {
            let r1 = await quick.perform(name: "quick_keys", argumentsJSON: #"{"keys":"cmd+space","text":"计算器"}"#)
            log.write("quick_keys ⌘Space + 计算器 → \(r1)")
            try? await Task.sleep(for: .milliseconds(500))
            let f = SystemKeys.focus()
            log.write("焦点：\(f?.appName ?? "无") \(f?.bundleID ?? "") role=\(f?.role ?? "") 内容=\(SystemKeys.focusedValue() ?? "（读不到）")")
            try? await Task.sleep(for: .milliseconds(400))
            let r2 = await quick.perform(name: "quick_keys", argumentsJSON: #"{"keys":"esc"}"#)
            log.write("quick_keys esc → \(r2)")
            return
        }

        // A separate TextEdit process of our own (the user's TextEdit, if open, is never touched), addressed by pid.
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("updraft-consent-\(UUID().uuidString.prefix(6)).txt")
        try? "第一行\n".write(to: file, atomically: true, encoding: .utf8)
        let config = NSWorkspace.OpenConfiguration()
        config.activates = false
        config.createsNewApplicationInstance = true
        guard let edit = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.apple.TextEdit"),
              let app = try? await NSWorkspace.shared.open([file], withApplicationAt: edit, configuration: config) else {
            log.write("打不开 TextEdit"); return
        }
        defer {
            app.forceTerminate()   // our own launch, our own scratch file
            try? FileManager.default.removeItem(at: file)
        }
        try? await Task.sleep(for: .seconds(2))
        let pid = app.processIdentifier
        log.write("自己开的 TextEdit pid=\(pid)")
        let steps = #"[{"type":"type_text","value":"要删掉的字"},{"type":"press_key","value":"cmd+delete"}]"#
        let json = #"{"app":"\#(pid)","return_state":false,"steps":\#(steps)}"#

        // 1. Refusal by voice.
        let r1 = await act(json)
        log.write("第一次 quick_act → \(r1)")
        desk.hear("可以帮我看看这个")   // a sentence, not an answer: must change nothing
        desk.hear("不要")
        await waitTold(1)
        log.write("说「不要」后告诉模型：\(told.get()?.last ?? "（没有）")")

        // 2. Agreement by voice.
        let r2 = await act(#"{"app":"\#(pid)","return_state":false,"steps":[{"type":"press_key","value":"cmd+delete"}]}"#)
        log.write("第二次 quick_act → \(r2)")
        try? await Task.sleep(for: .milliseconds(600))
        desk.hear("可以，删吧")
        await waitTold(2)
        log.write("说「可以，删吧」后告诉模型：\(told.get()?.last ?? "（没有）")")
        let state = await quick.perform(name: "quick_state", argumentsJSON: #"{"app":"\#(pid)","max_elements":40}"#)
        let line = state.components(separatedBy: "\\n").first { $0.contains("要删掉") || $0.contains("第一行") } ?? "（没找到文本行）"
        log.write("TextEdit 里的文本：\(line)")
        log.write("操作记录：\n" + ContextLedger.actionsBoard(await ledger.recentActions()))
    }
}
