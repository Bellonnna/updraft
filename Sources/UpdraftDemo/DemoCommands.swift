import ApplicationServices
import CUA
import Foundation
import UpdraftCore

@MainActor
enum DemoCommands {
    static func cuaBench(_ args: [String]) async {
        guard AXIsProcessTrusted() else {
            print("请在「系统设置 → 隐私与安全性 → 辅助功能」允许当前终端或 updraft-demo，重新启动后再运行 cua-bench。")
            return
        }
        print("首次运行可能需要在「隐私与安全性 → 自动化」允许控制 TextEdit。")
        let started = ContinuousClock.now
        let runs = args.firstIndex(of: "--runs").flatMap { index in
            args.dropFirst(index + 1).first.flatMap(Int.init)
        } ?? 20
        guard (1...100).contains(runs) else { print("--runs 应为 1 至 100"); return }
        let labels = ["写入并校验全文", "全选并读回选区"]
        var samples = [[StepTiming]](repeating: [], count: labels.count)
        defer {
            print(String(format: "总耗时 %.2f ms", milliseconds(started, .now)))
            for (label, timings) in zip(labels, samples) where !timings.isEmpty {
                printPercentiles(label, timings)
            }
        }
        let marker = "Updraft-\(UUID().uuidString)"
        var sample = marker
        var previous = marker
        let target = AppTarget.bundleID("com.apple.TextEdit")
        let engine = CUAEngine { descriptor in
            descriptor.appBundleID == "com.apple.TextEdit" && SafetyGate().check(descriptor) == .allow
        }
        do {
            let launch = ContinuousClock.now
            try textEdit("launch")
            log("启动 TextEdit", since: launch)
            let create = ContinuousClock.now
            let name = try textEdit("""
                set benchDoc to make new document with properties {text:"\(marker)"}
                return name of benchDoc
                """)
            guard !name.isEmpty else { throw CUAError.failure("无法识别新文档，已停止操作。") }
            defer { closeDocument(name: name, previous: previous, sample: sample) }
            try textEdit("activate")
            let dispatched = ContinuousClock.now
            try await waitForEditor(engine, target, marker)
            log("新建文档", since: create, dispatched: dispatched)

            let editor = UISelector(role: "AXTextArea", valueContains: marker)
            for run in 1...runs {
                try Task.checkCancellation()
                previous = sample
                sample = "\(marker) CUA readback \(run)"
                let report = await engine.act([
                    ActStep(.setValue(.selector(editor), sample), expect: .valueEquals(editor, sample)),
                    ActStep(.pressKey("cmd+a"), expect: .selectedTextEquals(editor, sample))
                ], in: target)
                print("第 \(run)/\(runs) 轮 \(CUAToolSchema.reportText(report, total: labels.count))")
                for index in 0..<report.completed { samples[index].append(report.timings[index]) }
                guard report.completed == labels.count else {
                    throw CUAError.failure(report.reason ?? "仅完成 \(report.completed)/2 步")
                }
            }

            let read = ContinuousClock.now
            let state = try await engine.state(of: target)
            log("读取状态树", since: read)
            guard state.elements.contains(where: { $0.role == "AXTextArea" && $0.value == sample }) else {
                throw CUAError.failure("当前窗口已变化，跳过输出。")
            }
            print(engine.describe(state))
        } catch {
            print("cua-bench 失败：\(error)")
        }
    }

    private static func printPercentiles(_ label: String, _ samples: [StepTiming]) {
        func summary(_ field: KeyPath<StepTiming, Double>) -> String {
            let sorted = samples.map { $0[keyPath: field] }.sorted()
            func rank(_ q: Double) -> Double { sorted[Int(ceil(q * Double(sorted.count))) - 1] }
            return String(format: "p50=%.2fms p95=%.2fms", rank(0.50), rank(0.95))
        }
        print("\(label) n=\(samples.count) dispatch \(summary(\.dispatchMs)) verify \(summary(\.verifyMs))")
    }

    private static func waitForEditor(_ engine: CUAEngine, _ target: AppTarget, _ marker: String) async throws {
        let deadline = ContinuousClock.now + .seconds(3)
        repeat {
            if let state = try? await engine.state(of: target),
               state.elements.contains(where: { $0.role == "AXTextArea" && $0.value == marker && $0.focused }) {
                return
            }
            try await Task.sleep(for: .milliseconds(40))
        } while ContinuousClock.now < deadline
        throw CUAError.failure("未找到已聚焦的基准文档编辑区。")
    }

    // Scope cleanup to this run even if the user switches windows or edits the document.
    private static func closeDocument(name: String, previous: String, sample: String) {
        let start = ContinuousClock.now
        defer { log("清理文档", since: start) }
        let escaped = name.replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
        do {
            let result = try textEdit("""
                considering case
                    repeat with candidate in documents
                        if name of candidate is "\(escaped)" then
                            set contentsNow to text of candidate as text
                            if contentsNow is "\(previous)" or contentsNow is "\(sample)" then
                                close candidate saving no
                                return "closed"
                            end if
                        end if
                    end repeat
                end considering
                return "changed"
                """)
            if result != "closed" { print("文档已变化或关闭，未自动丢弃。") }
        } catch {
            print("清理「\(name)」失败：\(error)")
        }
    }

    @discardableResult
    private static func textEdit(_ body: String) throws -> String {
        let source = "tell application id \"com.apple.TextEdit\"\n\(body)\nend tell"
        guard let script = NSAppleScript(source: source) else { throw CUAError.failure("无法创建 AppleScript") }
        var error: NSDictionary?
        let result = script.executeAndReturnError(&error)
        if let error { throw CUAError.failure("TextEdit AppleScript 执行失败：\(error)") }
        return result.stringValue ?? ""
    }

    private static func milliseconds(_ start: ContinuousClock.Instant, _ end: ContinuousClock.Instant) -> Double {
        let c = start.duration(to: end).components
        return Double(c.seconds) * 1e3 + Double(c.attoseconds) / 1e15
    }

    // Synchronous calls include their reply in dispatchMs, with no further wait.
    private static func log(_ name: String, since start: ContinuousClock.Instant,
                            dispatched: ContinuousClock.Instant? = nil) {
        let end = ContinuousClock.now
        log(name, milliseconds(start, dispatched ?? end), milliseconds(dispatched ?? end, end))
    }

    private static func log(_ name: String, _ dispatch: Double, _ effect: Double) {
        print(name, String(format: "dispatchMs=%.2f effectMs=%.2f", dispatch, effect))
    }
}
