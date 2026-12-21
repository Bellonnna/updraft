import Foundation
import IOKit.pwr_mgt
import UpdraftCore

/// Keeps the Mac from idle-sleeping while delegated work is actually running, so "do this while I'm away" gets done.
/// The display may still sleep (and lock): UI steps then pause by policy, background work goes on.
/// Not held for tasks waiting on the user (approval) or on an event, and never longer than `maxQuiet` without
/// any task news (a hung executor must not keep the Mac up all night).
@MainActor
final class PowerKeeper {
    static let maxQuiet: TimeInterval = 2 * 3600

    private var assertion: IOPMAssertionID = 0
    private var held = false
    private var lastNews = Date()
    private var loop: Task<Void, Never>?
    private var watchdog: Task<Void, Never>?

    init(hub: TaskHub) {
        loop = Task { [weak self] in
            await self?.evaluate(hub)   // tasks already running when we start
            for await _ in hub.events.subscribe() {
                self?.lastNews = Date()
                await self?.evaluate(hub)
            }
        }
        watchdog = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(60))
                guard let self else { return }
                if self.held, Date().timeIntervalSince(self.lastNews) > Self.maxQuiet { self.set(false) }
            }
        }
    }

    nonisolated static func needsMachine(_ s: TaskState) -> Bool {
        switch s {
        case .queued, .running: true
        case .waitingConfirmation, .waitingEvent, .succeeded, .failed, .cancelled: false
        }
    }

    private func evaluate(_ hub: TaskHub) async {
        let busy = await hub.list().contains { Self.needsMachine($0.state) }
        set(busy && Date().timeIntervalSince(lastNews) <= Self.maxQuiet)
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
        watchdog?.cancel()
        if held { IOPMAssertionRelease(assertion) }
    }
}
