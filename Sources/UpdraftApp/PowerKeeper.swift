import Foundation
import IOKit.pwr_mgt
import UpdraftCore

/// Keeps the Mac from idle-sleeping while delegated work is in progress, so "do this while I'm away" actually
/// gets done. The display may still sleep (and lock): UI steps then pause by policy, background work goes on.
/// Tasks waiting on an event (minutes to hours) don't hold it; the assertion is released as soon as work stops.
@MainActor
final class PowerKeeper {
    private var assertion: IOPMAssertionID = 0
    private var held = false
    private var loop: Task<Void, Never>?

    init(hub: TaskHub) {
        loop = Task { [weak self] in
            for await e in hub.events.subscribe() {
                guard case .taskChanged = e else { continue }
                let busy = await hub.list().contains { Self.needsMachine($0.state) }
                self?.set(busy)
            }
        }
    }

    nonisolated static func needsMachine(_ s: TaskState) -> Bool {
        switch s {
        case .queued, .running, .waitingConfirmation: true
        case .waitingEvent, .succeeded, .failed, .cancelled: false
        }
    }

    private func set(_ busy: Bool) {
        if busy, !held {
            held = IOPMAssertionCreateWithName(kIOPMAssertPreventUserIdleSystemSleep as CFString,
                                               IOPMAssertionLevel(kIOPMAssertionLevelOn),
                                               "Updraft 正在执行后台任务" as CFString, &assertion) == kIOReturnSuccess
        } else if !busy, held {
            IOPMAssertionRelease(assertion)
            held = false
        }
    }

    deinit {
        loop?.cancel()
        if held { IOPMAssertionRelease(assertion) }
    }
}
