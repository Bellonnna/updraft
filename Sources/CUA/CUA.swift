import Foundation
import CoreGraphics
import UpdraftCore

public enum AppTarget: Codable, Sendable {
    case bundleID(String), pid(pid_t), name(String)
}

public struct AppSummary: Codable, Sendable {
    public let pid: pid_t
    public let bundleID: String?
    public let name: String
    public let isActive: Bool?
    public init(pid: pid_t, bundleID: String?, name: String, isActive: Bool? = nil) {
        self.pid = pid
        self.bundleID = bundleID
        self.name = name
        self.isActive = isActive
    }

    /// A relay and the approval UI can live in separate processes.
    func requireExternalTarget() throws {
        let bundle = bundleID?.lowercased() ?? ""
        guard pid > 0, pid != getpid(),
              bundle.isEmpty || bundle != Bundle.main.bundleIdentifier?.lowercased(),
              bundle != "dev.updraft", !bundle.hasPrefix("dev.updraft."),
              !["updraft", "updraft-cua-mcp", "updraft-demo"].contains(name.lowercased())
        else { throw CUAError.failure("禁止向 Updraft 自身或无效进程派发操作") }
    }
}

public struct UISelector: Codable, Sendable {
    public var role, titleContains, identifier, valueContains, descriptionContains: String?
    public var focused: Bool?

    public init(role: String? = nil, titleContains: String? = nil, identifier: String? = nil,
                valueContains: String? = nil, descriptionContains: String? = nil, focused: Bool? = nil) {
        self.role = role
        self.titleContains = titleContains
        self.identifier = identifier
        self.valueContains = valueContains
        self.descriptionContains = descriptionContains
        self.focused = focused
    }

    func matches(_ e: UIElementInfo) -> Bool {
        func contains(_ source: String?, _ part: String?) -> Bool {
            guard let part else { return true }
            return source?.localizedCaseInsensitiveContains(part) == true
        }
        return (role == nil || role == e.role) && (identifier == nil || identifier == e.identifier)
            && (titleContains == nil || contains(Outline.displayLabel(e), titleContains))
            && contains(e.value, valueContains)
            && contains(e.desc, descriptionContains)
            && (focused == nil || focused == e.focused)
    }
}

public struct ElementRef: Hashable, Codable, Sendable {
    public let index: Int
    public let stateVersion: UInt64
    public init(index: Int, stateVersion: UInt64) {
        self.index = index
        self.stateVersion = stateVersion
    }
}

public enum ElementTarget: Codable, Sendable {
    case ref(ElementRef), selector(UISelector)
}

public struct UIElementInfo: Codable, Sendable, Equatable {
    public let index: Int
    /// Nesting among included controls. Non-interactive containers are flattened.
    public let depth: Int
    public let role: String
    public let subrole, value, desc, identifier, url: String?
    public internal(set) var title: String?
    public let frame: CGRect
    public let enabled, focused: Bool
    public let actions: [String]
    public let selectedText: String?
    /// AX character offsets and lengths are in UTF-16 code units.
    public let selectionRange: NSRange?

    public init(index: Int, role: String, subrole: String? = nil, title: String? = nil,
                value: String? = nil, desc: String? = nil, identifier: String? = nil,
                frame: CGRect = .zero, enabled: Bool = true, focused: Bool = false, actions: [String] = [],
                depth: Int = 0, url: String? = nil, selectedText: String? = nil, selectionRange: NSRange? = nil) {
        self.index = index
        self.depth = depth
        self.role = role
        self.subrole = subrole
        self.title = title
        self.value = value
        self.desc = desc
        self.identifier = identifier
        self.frame = frame
        self.enabled = enabled
        self.focused = focused
        self.actions = actions
        self.url = url
        let show = focused && role != "AXSecureTextField" && subrole != "AXSecureTextField"
        self.selectedText = show ? selectedText.map { String($0.prefix(60)) } : nil
        self.selectionRange = show ? selectionRange : nil
    }

    var isSecure: Bool { role == "AXSecureTextField" || subrole == "AXSecureTextField" }
    var isText: Bool {
        ["AXTextArea", "AXTextField", "AXSearchField", "AXComboBox"].contains(role) || selectionRange != nil
    }
    func requireWritableValue() throws {
        if isSecure { throw CUAError.failure("目标为安全文本框，已拒绝 AXSetValue") }
    }

    var label: String { [title, desc, identifier].compactMap { $0 }.joined(separator: " ") }
}

public struct AppState: Codable, Sendable {
    public let pid: pid_t
    public let bundleID: String?
    public let name: String
    public let windowTitle: String?
    /// WindowServer number for screenshots. windowID is the backend's outline identity.
    public let windowNumber: CGWindowID?
    public let windowFrame: CGRect?
    public let windowVisible: Bool?
    let displayFrames: [CGRect]?
    public let windowID: UInt64?
    public let stateVersion: UInt64
    public let elements: [UIElementInfo]
    public let readMs: Double
    public let truncated: Bool
    public internal(set) var webContentUnavailable: String?
    // Live observations for this read only, not durable window properties.
    public internal(set) var isWindowThumbnail = false
    var isBackgroundWebProcess = false
    var isWebProcess = false
    var isWebWindowHidden = false

    private enum CodingKeys: String, CodingKey {
        case pid, bundleID, name, windowTitle, windowNumber, windowFrame, windowVisible, displayFrames
        case windowID, stateVersion, elements, readMs, truncated
        case webContentUnavailable = "web_content_unavailable"
    }

    public init(app: AppSummary, windowTitle: String?, stateVersion: UInt64,
                elements: [UIElementInfo], readMs: Double = 0, truncated: Bool = false, windowID: UInt64? = nil,
                windowNumber: CGWindowID? = nil, windowFrame: CGRect? = nil,
                windowVisible: Bool? = nil, displayFrames: [CGRect]? = nil, webContentUnavailable: String? = nil) {
        pid = app.pid
        bundleID = app.bundleID
        name = app.name
        self.windowTitle = windowTitle
        self.windowNumber = windowNumber
        self.windowFrame = windowFrame
        self.windowVisible = windowVisible ?? app.isActive
        self.displayFrames = displayFrames
        self.windowID = windowID
        self.stateVersion = stateVersion
        self.elements = elements
        self.readMs = readMs
        self.truncated = truncated
        self.webContentUnavailable = webContentUnavailable
    }

    public func ref(_ index: Int) -> ElementRef { .init(index: index, stateVersion: stateVersion) }
}

public enum MouseButton: String, Codable, Sendable { case left, right, middle }

public enum CUAAction: Codable, Sendable {
    case press(ElementTarget), setValue(ElementTarget, String), focus(ElementTarget)
    case selectText(ElementTarget?, String, occurrence: Int? = nil, before: Bool = false, after: Bool = false,
                    prefix: String? = nil, suffix: String? = nil)
    case click(CGPoint, button: MouseButton = .left, count: Int = 1)
    case typeText(String), pressKey(String), scroll(dx: Int32, dy: Int32)
    case typeTextAt(ElementTarget, String), pressKeyAt(ElementTarget, String)
    case drag(from: CGPoint, to: CGPoint), axAction(ElementRef, name: String)
    case hover(CGPoint, dwellMs: Int = 400), hoverAt(ElementTarget, dwellMs: Int = 400)
    case dragFrom(ElementTarget, to: CGPoint)

    var keyboardTarget: ElementTarget? {
        switch self {
        case .typeTextAt(let target, _), .pressKeyAt(let target, _): target
        default: nil
        }
    }

    var isKeyboard: Bool {
        switch self {
        case .typeText, .pressKey, .typeTextAt, .pressKeyAt: true
        default: false
        }
    }
}

public enum Expectation: Codable, Sendable {
    case exists(UISelector), gone(UISelector), valueEquals(UISelector, String)
    case selectedTextEquals(UISelector, String), windowTitleContains(String), focused(UISelector), none
}

public struct ActStep: Codable, Sendable {
    public let action: CUAAction
    public let expect: Expectation
    public let timeoutMs: Int
    public init(_ action: CUAAction, expect: Expectation = .none, timeoutMs: Int = 1500) {
        self.action = action
        self.expect = expect
        self.timeoutMs = timeoutMs
    }
}

public struct StepTiming: Codable, Sendable {
    public internal(set) var need: StepNeed?
    public internal(set) var decision: String?
    public internal(set) var selectedText: String?
    public internal(set) var note: String?
    public var dispatchMs: Double = 0
    public var effectMs: Double = 0
    public var probeCount = 0
    /// Full reads after dispatch, including refreshes for diff or the following step.
    public var fullReads = 0
    /// Time spent checking postconditions, excluding sleeps and report generation.
    public var verifyMs: Double = 0
}

/// One gate per batch. The engine always finishes a gate it entered.
public protocol CUAStepGate: Sendable {
    func enter(_ need: StepNeed, pid: pid_t) async throws -> ActDecision
    func finish() async
}

public struct StateDiff: Codable, Sendable {
    public var added: [String] = []
    public var removed: [String] = []
    public var changed: [String] = []
}

public struct ActReport: Codable, Sendable {
    public internal(set) var screenChanged: Bool?
    public internal(set) var changedRatio: Double?
    public internal(set) var warning: String?
    enum CodingKeys: String, CodingKey {
        case completed, failedIndex, reason, diff, timings, warning
        case screenChanged = "screen_changed", changedRatio = "changed_ratio"
    }
    public internal(set) var completed = 0
    public internal(set) var failedIndex: Int?
    public internal(set) var reason: String?
    public internal(set) var diff = StateDiff()
    public internal(set) var timings: [StepTiming] = []
}

public enum CUAError: Error, CustomStringConvertible, Sendable {
    case stale(String), unsupportedPress, failure(String)
    public static var stale: Self { .stale("gone") }

    public var description: String {
        switch self {
        case .stale(let why): "元素编号已过期（\(why)），请刷新 state 或使用 selector 重新定位"
        case .unsupportedPress: "目标不支持 AXPress"
        case .failure(let message): message
        }
    }
}

/// Versions must identify a particular mapping of indices to live elements.
/// dispatch receives resolved references only and must reject invalidated targets.
public protocol AXBackend: Sendable {
    /// Final teardown: every later call fails.
    func close() async
    /// Give back what other apps were asked for (AX enablement) and drop caches, but stay usable:
    /// the assistant stands by and may act again after the next wake.
    func release() async
    func secureInputEnabled() async -> Bool
    func isFrontmost(pid: pid_t) async -> Bool
    func isFocused(_ ref: ElementRef, pid: pid_t) async throws -> Bool
    func listApps() -> [AppSummary]
    func read(_ app: AppSummary, maxElements: Int) async throws -> AppState
    /// Only outlines sent to the caller change the version protected from history eviction.
    func readForModel(_ app: AppSummary, maxElements: Int) async throws -> AppState
    /// Resolve an older reference using durable backend identity, never a reused index.
    func revalidatedIndex(_ ref: ElementRef, in state: AppState) async throws -> Int
    /// nil means that this observation requires a full read.
    func probe(_ e: Expectation, pid: pid_t, hint: ElementRef?) async throws -> Bool?
    /// Reuse is opt-in. Both handles must still belong to the same window and version.
    func canReuse(_ ref: ElementRef, after hint: ElementRef, pid: pid_t) async throws -> Bool
    func observe(pid: pid_t, ref: ElementRef?, notify: @escaping @Sendable () -> Void)
        async -> @Sendable () async -> Void
    func dispatch(_ action: CUAAction, pid: pid_t) async throws
    /// Optional observation about this dispatch, kept separate from failures.
    func dispatchWithNote(_ action: CUAAction, pid: pid_t) async throws -> String?
    func hitTest(_ point: CGPoint, pid: pid_t) async throws -> UIElementInfo?
    func textEquals(_ ref: ElementRef, pid: pid_t, text: String, selected: Bool) async throws -> Bool
    /// Verify the just-dispatched selection, including the precise range if available.
    func selectionMatches(_ ref: ElementRef, pid: pid_t, text: String) async throws -> Bool
    /// Actual AXSelectedText after verifying the selection, or nil while pending.
    func verifiedSelection(_ ref: ElementRef, pid: pid_t, text: String) async throws -> String?
}

public extension AXBackend {
    func dispatchWithNote(_ action: CUAAction, pid: pid_t) async throws -> String? {
        try await dispatch(action, pid: pid)
        return nil
    }

    func readForModel(_ app: AppSummary, maxElements: Int) async throws -> AppState {
        try await read(app, maxElements: maxElements)
    }
    func revalidatedIndex(_ ref: ElementRef, in state: AppState) async throws -> Int { throw CUAError.stale }
    func close() async {}
    func release() async {}
    func secureInputEnabled() async -> Bool { false }
    func isFrontmost(pid: pid_t) async -> Bool { true }
    func isFocused(_ ref: ElementRef, pid: pid_t) async throws -> Bool {
        guard ref.index >= 0, ref.index < Int.max,
              let app = listApps().first(where: { $0.pid == pid }) else { throw CUAError.stale }
        let state = try await read(app, maxElements: max(300, ref.index + 1))
        guard state.stateVersion == ref.stateVersion else { throw CUAError.stale }
        return state.elements.contains { $0.index == ref.index && $0.focused }
    }
    func selectionMatches(_ ref: ElementRef, pid: pid_t, text: String) async throws -> Bool {
        try await textEquals(ref, pid: pid, text: text, selected: true)
    }
    func verifiedSelection(_ ref: ElementRef, pid: pid_t, text: String) async throws -> String? {
        try await selectionMatches(ref, pid: pid, text: text) ? text : nil
    }
    func probe(_ e: Expectation, pid: pid_t, hint: ElementRef?) async throws -> Bool? { nil }
    func canReuse(_ ref: ElementRef, after hint: ElementRef, pid: pid_t) async throws -> Bool { false }
}

extension Duration {
    var millisecondsDouble: Double {
        let parts = components
        return Double(parts.seconds) * 1e3 + Double(parts.attoseconds) / 1e15
    }
}
