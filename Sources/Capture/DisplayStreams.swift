import Foundation
import Geometry

/// Keep the privacy filter and stream lifetime independent for each display.
/// Pointer motion changes only frame rates. A geometry change replaces streams
/// so that an idle, newly positioned display supplies a fresh first frame.
actor DisplayStreams {
    private struct Session: Sendable {
        let id = UUID()
        let pin: UInt32?
        let excluding: Set<String>
        let select: @Sendable (UInt32?, UInt64?) -> Void
        let idle: @Sendable (UInt32?, Date, UInt64) -> Void
        let deliver: @Sendable (RawFrame) -> Void
    }

    private struct Entry {
        let source: any ScreenSource
        var fps: Int
    }

    private let layout: (@Sendable () throws -> DisplayLayout)?
    private let factory: @Sendable (UInt32?) -> any ScreenSource
    private var session: Session?
    private var entries: [UInt32?: Entry] = [:]
    private var version: UInt64?
    private var selected: UInt32?
    private var fps = 2
    private var polling: Task<Void, Never>?
    private var pending: Task<Void, Error>?

    init(layout: (@Sendable () throws -> DisplayLayout)?,
         factory: @escaping @Sendable (UInt32?) -> any ScreenSource) {
        self.layout = layout
        self.factory = factory
    }

    func start(displayID: UInt32?, fps: Int, excluding: Set<String>,
               select: @escaping @Sendable (UInt32?, UInt64?) -> Void,
               idle: @escaping @Sendable (UInt32?, Date, UInt64) -> Void,
               deliver: @escaping @Sendable (RawFrame) -> Void) async throws {
        guard session == nil else { throw ScreenError.alreadyRunning }
        let active = Session(pin: displayID, excluding: excluding, select: select, idle: idle, deliver: deliver)
        session = active
        self.fps = fps
        do {
            try await refresh(active)
            try Task.checkCancellation()
            guard session?.id == active.id else { throw CancellationError() }
            guard layout != nil else { return }
            polling = Task { [weak self] in
                while !Task.isCancelled {
                    do { try await Task.sleep(for: .milliseconds(250)) } catch { return }
                    guard let self else { return }
                    // A display can be visible in CG before SCK enumerates it.
                    // Retry failed additions and rate changes on the next poll.
                    try? await self.refresh(active)
                }
            }
        } catch {
            if session?.id == active.id { await stop() }
            throw error
        }
    }

    func setFPS(_ fps: Int) async throws {
        guard let session else { throw ScreenError.notRunning }
        self.fps = fps
        try await refresh(session)
    }

    // Serialize reconfigurations across suspension points in SCStream calls.
    private func refresh(_ active: Session) async throws {
        let previous = pending
        let work = Task {
            _ = await previous?.result
            try await reconcile(active)
        }
        pending = work
        try await work.value
    }

    private func reconcile(_ active: Session) async throws {
        guard session?.id == active.id else { throw CancellationError() }
        let current = try layout?()
        let target = active.pin ?? current?.pointerDisplay.displayID
        let nextVersion = current?.layoutVersion
        let targets: [UInt32?]
        if let current, active.pin == nil {
            targets = [target] + current.displays.map { Optional($0.displayID) }.filter { $0 != target }
        } else {
            targets = [target]
        }
        if version != nextVersion || selected != target {
            active.select(target, nextVersion)
            selected = target
        }
        if version != nextVersion {
            version = nextVersion
            let old = entries
            entries.removeAll()
            for entry in old.values { await entry.source.stop() }
        }
        for display in targets {
            guard session?.id == active.id else { throw CancellationError() }
            let desired = display == target ? fps : 1
            if let entry = entries[display] {
                guard entry.fps != desired else { continue }
                try await entry.source.setFPS(desired)
                guard session?.id == active.id else { throw CancellationError() }
                entries[display]?.fps = desired
            } else {
                let source = factory(display)
                do {
                    try await source.start(displayID: display, fps: desired, excluding: active.excluding,
                                           idle: { date, version in active.idle(display, date, version) }) { raw in
                        guard nextVersion == nil || raw.meta.layoutVersion == nextVersion else { return }
                        active.deliver(raw)
                    }
                    guard session?.id == active.id else { throw CancellationError() }
                    entries[display] = Entry(source: source, fps: desired)
                } catch {
                    await source.stop()
                    throw error
                }
            }
        }
    }

    func stop() async {
        polling?.cancel()
        polling = nil
        session = nil
        let work = pending
        pending = nil
        work?.cancel()
        selected = nil
        version = nil
        let old = entries
        entries.removeAll()
        for entry in old.values { await entry.source.stop() }
        _ = await work?.result
    }

    deinit { polling?.cancel() }
}
