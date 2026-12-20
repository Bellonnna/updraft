import AppKit
import Darwin
import Dispatch
import Foundation
import UpdraftCore

public struct MacTriggerWatcher: TriggerWatcher {
    public init() {}

    public func watch(_ c: TriggerCondition) -> AsyncStream<TriggerFired> {
        AsyncStream(bufferingPolicy: .bufferingNewest(1)) { stream in
            switch c {
            case .at(let date):
                guard date > Date() else {
                    stream.fire(c)
                    return
                }
                let timer = Task {
                    do {
                        try await Task.sleep(for: .seconds(max(0, date.timeIntervalSinceNow)))
                        stream.fire(c)
                    } catch {
                        stream.finish()
                    }
                }
                stream.onTermination = { _ in timer.cancel() }

            case .fileAppears(let path), .fileChanged(let path):
                guard !path.isEmpty, !path.utf8.contains(0) else {
                    stream.finish()
                    return
                }
                let url = URL(fileURLWithPath: (path as NSString).expandingTildeInPath)
                let initial = fileStatus(url)
                if case .fileAppears = c {
                    if initial != nil {
                        stream.fire(c)
                        return
                    }
                    guard errno == ENOENT else {
                        stream.finish()
                        return
                    }
                } else if initial == nil {
                    stream.finish()
                    return
                }
                FileObservation(url: url, initial: initial, condition: c, stream: stream).start()

            case .appLaunched(let id), .appQuit(let id):
                let name: Notification.Name
                if case .appLaunched = c {
                    name = NSWorkspace.didLaunchApplicationNotification
                } else {
                    name = NSWorkspace.didTerminateApplicationNotification
                }
                let notifications = NSWorkspace.shared.notificationCenter.notifications(named: name)
                let observer = Task {
                    for await notification in notifications {
                        let app = notification.userInfo?[NSWorkspace.applicationUserInfoKey]
                            as? NSRunningApplication
                        if app?.bundleIdentifier == id {
                            stream.fire(c)
                            return
                        }
                    }
                    stream.finish()
                }
                stream.onTermination = { _ in observer.cancel() }

            case .taskFinished:
                stream.finish() // TaskHub owns task completion events.
            }
        }
    }
}

private extension AsyncStream<TriggerFired>.Continuation {
    func fire(_ condition: TriggerCondition) {
        let detail: String = switch condition {
        case .at(let date): "已到 \(date.formatted(date: .numeric, time: .standard))"
        case .fileAppears(let path): "\(path) 已出现"
        case .fileChanged(let path): "\(path) 已修改"
        case .appLaunched(let bundleID): "\(bundleID) 已启动"
        case .appQuit(let bundleID): "\(bundleID) 已退出"
        case .taskFinished(let id): "任务 \(id) 已结束"
        }
        yield(TriggerFired(condition: condition, detail: detail))
        finish()
    }
}

private func fileStatus(_ url: URL) -> stat? {
    var status = stat()
    return fstatat(AT_FDCWD, url.path, &status, 0) == 0 ? status : nil
}

// All access to the two dispatch sources, including cancellation, runs on queue.
private final class FileObservation: @unchecked Sendable {
    private let queue = DispatchQueue(label: "Updraft.Triggers.file")
    private let url: URL
    private let initial: stat?
    private let condition: TriggerCondition
    private let stream: AsyncStream<TriggerFired>.Continuation
    private var parent: DispatchSourceFileSystemObject?
    private var target: DispatchSourceFileSystemObject?

    init(url: URL, initial: stat?, condition: TriggerCondition,
         stream: AsyncStream<TriggerFired>.Continuation) {
        self.url = url
        self.initial = initial
        self.condition = condition
        self.stream = stream
    }

    func start() {
        queue.sync {
            stream.onTermination = { [self] _ in queue.async { self.stop() } }
            parent = observe(url.deletingLastPathComponent(), isParent: true)
            guard parent != nil else {
                stop()
                return
            }
            // In-place writes only notify the target vnode. Atomic saves can replace it.
            if initial != nil {
                target = observe(url, isParent: false)
                if target == nil {
                    check()
                    stop()
                }
            }
        }
    }

    private func observe(_ item: URL, isParent: Bool) -> DispatchSourceFileSystemObject? {
        let fd = open(item.path, O_EVTONLY | O_CLOEXEC | (isParent ? O_DIRECTORY : 0))
        guard fd >= 0 else { return nil }
        let source = DispatchSource.makeFileSystemObjectSource(
            fileDescriptor: fd, eventMask: [.write, .extend, .delete, .rename, .revoke],
            queue: queue
        )
        source.setCancelHandler { close(fd) }
        // Recheck after kernel registration to cover writes between the first stat and activation.
        source.setRegistrationHandler { [weak self] in self?.check() }
        source.setEventHandler { [weak self] in
            guard let self else { return }
            let flags = (isParent ? parent : target)?.data ?? []
            check(written: !isParent && !flags.isDisjoint(with: [.write, .extend]))
            if isParent && !flags.isDisjoint(with: [.delete, .rename, .revoke]) {
                stop()
            }
        }
        source.activate()
        return source
    }

    private func check(written: Bool = false) {
        guard parent != nil else { return }
        guard let current = fileStatus(url) else {
            // A removal alone isn't a modification. Keep watching for a replacement.
            if errno != ENOENT { stop() }
            return
        }
        if let initial, !written,
           initial.st_dev == current.st_dev, initial.st_ino == current.st_ino,
           initial.st_size == current.st_size,
           initial.st_mtimespec.tv_sec == current.st_mtimespec.tv_sec,
           initial.st_mtimespec.tv_nsec == current.st_mtimespec.tv_nsec {
            return
        }
        stream.fire(condition)
        stop()
    }

    private func stop() {
        parent?.cancel()
        target?.cancel()
        parent = nil
        target = nil
        stream.finish()
    }
}
