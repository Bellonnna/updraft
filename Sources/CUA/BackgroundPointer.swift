import AppKit
import UpdraftCore

public struct CUAOptions: Sendable {
    /// Experimental, PID-directed coordinate clicks. No effect on AX actions, drags or scrolling.
    public var backgroundPointerClicks: Bool
    /// Optional read-only validity check for the input lease granted at preflight.
    /// May run between drag segments. Never ask for approval or acquire a new lease here.
    public var pointerLeaseValid: (@Sendable () async -> Bool)?
    public init(backgroundPointerClicks: Bool = false,
                pointerLeaseValid: (@Sendable () async -> Bool)? = nil) {
        self.backgroundPointerClicks = backgroundPointerClicks
        self.pointerLeaseValid = pointerLeaseValid
    }
}

/// A backend must explicitly support window routing. Never relax hit testing on ordinary dispatch.
protocol BackgroundClickBackend: AXBackend {
    func prepareBackgroundClick(at point: CGPoint, in state: AppState) async throws -> BackgroundClick
    func dispatchBackgroundClick(_ action: CUAAction, target: BackgroundClick) async throws
}

/// Pin the app generation, focused AX window, WindowServer geometry and hit across preflight.
struct BackgroundClick: Sendable, Equatable {
    let pid: pid_t
    let launch: Date
    let bundleID: String
    let number: CGWindowID
    let bounds: CGRect
    let point: CGPoint
    let hit: UIElementInfo?
    let label: String

    init(state: AppState, point: CGPoint, launch: Date, owner: pid_t, bounds: CGRect,
         hit: UIElementInfo?, locked: Bool) throws {
        if locked { throw CUAError.failure(SessionState.lockedMessage) }
        try AppSummary(pid: state.pid, bundleID: state.bundleID, name: state.name).requireExternalTarget()
        guard state.pid == owner, let bundle = state.bundleID, !bundle.isEmpty,
              !SafetyGate().deniedApps.contains(bundle) else {
            throw CUAError.failure("拒绝后台点击自身或无法确认归属的窗口")
        }
        guard let window = state.windowNumber, window != 0,
              let frame = state.windowFrame, !frame.isEmpty, !bounds.isInfinite,
              point.x.isFinite, point.y.isFinite, bounds.contains(point), frame.contains(point),
              abs(frame.minX - bounds.minX) <= 1, abs(frame.minY - bounds.minY) <= 1,
              abs(frame.width - bounds.width) <= 1, abs(frame.height - bounds.height) <= 1 else {
            throw CUAError.failure("后台点击需要有效的窗口号和一致的窗口坐标，请刷新状态")
        }
        self.pid = owner
        self.bundleID = bundle
        self.launch = launch
        self.number = window
        self.bounds = bounds
        self.point = point
        self.hit = hit
        // Preserve the same risk-word checks even if a canvas returns only its container.
        let nearby = state.elements.filter { $0.frame.contains(point) }.map(\.label)
        label = ([hit?.label ?? ""] + nearby).filter { !$0.isEmpty }.joined(separator: " ")
    }

    static func live(state: AppState, point: CGPoint, hit: UIElementInfo?) throws -> BackgroundClick {
        // A foreground transition after preflight changes user-input lease requirements.
        guard let app = NSRunningApplication(processIdentifier: state.pid), !app.isTerminated, !app.isActive,
              app.bundleIdentifier == state.bundleID, let date = app.launchDate,
              let number = state.windowNumber, number != 0,
              let rows = CGWindowListCopyWindowInfo(.optionIncludingWindow, number) as? [[String: Any]],
              let row = rows.first, row[kCGWindowNumber as String] as? CGWindowID == number,
              row[kCGWindowLayer as String] as? Int == 0,
              let owner = row[kCGWindowOwnerPID as String] as? pid_t,
              let rect = row[kCGWindowBounds as String] as? [String: Any],
              let bounds = CGRect(dictionaryRepresentation: rect as CFDictionary)
        else { throw CUAError.failure("无法核实后台窗口的归属和位置") }
        return try BackgroundClick(state: state, point: point, launch: date, owner: owner,
                                   bounds: bounds, hit: hit, locked: SessionState.screenLocked)
    }
}

// Routing concept and private field numbers from Peekaboo (MIT),
// WindowRoutedPointerDriver and BackgroundInputDriver. Private ABI is best-effort.
struct WindowPointerPoster {
    typealias Post = (pid_t, CGEvent) -> Void
    let setLocal: ((CGEvent, CGPoint) -> Void)?
    let skyLight: Post?
    let publicPost: Post

    private enum SPI {
        typealias SetPoint = @convention(c) (CGEvent, CGPoint) -> Void
        typealias SendEvent = @convention(c) (pid_t, CGEvent) -> Void
        static let post: SendEvent? = {
            guard let lib = dlopen("/System/Library/PrivateFrameworks/SkyLight.framework/SkyLight",
                                   RTLD_LOCAL | RTLD_LAZY),
                  let address = dlsym(lib, "SLEventPostToPid") else { return nil }
            // Keep the library loaded for the lifetime of this cached function pointer.
            return unsafeBitCast(address, to: SendEvent.self)
        }()
        static let location: SetPoint? = {
            guard let address = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "CGEventSetWindowLocation")
            else { return nil }
            return unsafeBitCast(address, to: SetPoint.self)
        }()
    }

    static var live: Self {
        let send: Post? = SPI.post.map { post in { pid, event in post(pid, event) } }
        let set: ((CGEvent, CGPoint) -> Void)? = SPI.location.map { stamp in
            { event, local in stamp(event, local) }
        }
        return Self(setLocal: set, skyLight: send, publicPost: { pid, event in event.postToPid(pid) })
    }

    func click(_ action: CUAAction, target: BackgroundClick, validate: () throws -> Void) throws {
        guard case .click(let point, let button, let count) = action, point == target.point,
              (1...3).contains(count) else { throw CUAError.failure("无效的后台点击参数") }
        // There is no safe public replacement for local coordinates. Never switch to a global click.
        guard let setLocal else { throw CUAError.failure("系统不支持窗口内定位，请使用元素 index/selector") }
        let post = skyLight ?? publicPost
        let local = CGPoint(x: point.x - target.bounds.minX, y: point.y - target.bounds.minY)
        let types: (CGMouseButton, CGEventType, CGEventType) = switch button {
        case .left: (.left, .leftMouseDown, .leftMouseUp)
        case .right: (.right, .rightMouseDown, .rightMouseUp)
        case .middle: (.center, .otherMouseDown, .otherMouseUp)
        }
        let group = Int64(bitPattern: DispatchTime.now().uptimeNanoseconds)
        func event(_ type: CGEventType, _ ordinal: Int) throws -> CGEvent {
            let event = try InputEvents.mouse(type, point, types.0, ordinal)
            event.flags = []
            setLocal(event, local)
            event.setIntegerValueField(.eventTargetUnixProcessID, value: Int64(target.pid))
            for key: UInt32 in [51, 58, 91, 92] {
                guard let field = CGEventField(rawValue: key) else {
                    throw CUAError.failure("当前系统不支持窗口路由字段")
                }
                event.setIntegerValueField(field, value: key == 58 ? group : Int64(target.number))
            }
            return event
        }
        // Build the entire gesture first so neither AX round trips nor event
        // creation can delay the next click or leave a partially built gesture.
        let pairs = try (1...count).map { ordinal in
            (try event(types.1, ordinal), try event(types.2, ordinal))
        }
        try validate()
        for (down, up) in pairs {
            try InputEvents.clickPair(down: { post(target.pid, down) }, up: { post(target.pid, up) })
        }
    }
}
