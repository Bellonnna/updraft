import Foundation
import UpdraftCore

/// Glue for the realtime interaction layer:
/// standby/active state machine, tool dispatch from the realtime model, task-news routing.
public actor InteractionController {
    public struct Settings: Sendable {
        public var idleToStandby: TimeInterval = 20
        /// A speculative (prewarmed) connection is closed if no wake follows within this time.
        public var prewarmTTL: TimeInterval = 30
        /// Minimum gap between two looks (model-requested or automatic).
        public var minLookInterval: TimeInterval = 1.5
        /// Attach a crop around the mouse when the user says "this/here" (local, no model round trip).
        public var autoLookOnDeixis = true
        /// When the user stops talking, attach the focused window if the screen changed since the model last saw it,
        /// so "what's this / click that" is answered without a look_screen round trip. Live-video providers ignore it.
        public var autoAttachTurnFrame = true
        /// Warm up the default background executor when the user starts talking.
        public var prewarmExecutorOnSpeech = true
        /// Live-video pacing (providers that take the screen stream): full rate while the user talks or an action
        /// runs, then this idle rate. Halves-to-fifths the video cost of a quiet active session.
        public var liveVideoBusyFPS = 5
        public var liveVideoIdleFPS = 1
        public var liveVideoBoost: TimeInterval = 3
        /// Long sessions get slower and dearer as the provider's own context grows (every turn image stays in it).
        /// Past any of these budgets the connection is rotated at the next quiet moment: the new one starts from a
        /// folded recap out of the local ledger instead of the full history.
        public var rotateAfterTurns = 40
        public var rotateAfterImages = 48
        public var rotateAfter: TimeInterval = 25 * 60
        /// How long the conversation must have been quiet (nobody talking, no reply or tool pending) before rotating.
        public var rotateQuietGap: TimeInterval = 2.5
        public var recapChars = 2000
        public var maxWatches = 4
        public var allowTaskWake = true
        /// A finished task wakes us to report it if the user talked with us within this window.
        public var reportWindow: TimeInterval = 600
        /// In standby the realtime connection is closed after this long (the next wake reconnects with a recap).
        public var standbyDisconnectAfter: TimeInterval = 120
        /// Chime with on-screen notices (never during calls).
        public var noticeSound = true
        public var presenceThresholds = Presence.Thresholds()
        public var instructions = InteractionController.defaultInstructions
        public init() {}
    }

    public static let defaultInstructions = """
    你是 Updraft，一个住在用户 Mac 上的实时助手。你能持续听到用户说话，能看到屏幕。
    分工规则：
    - 用户问屏幕上的东西、要你指出位置：直接回答，用 overlay_* 工具圈出或指向。
    - 只有一步、目标明确的操作（点某个按钮、滚动）：用 quick_* 工具立即执行。
    - 多步任务、需要写代码、需要查资料、或者会跑很久的事：调用 delegate_task 交给后台执行器，然后告诉用户"已经交给后台在做"，可以继续陪用户聊天。
    - 用户说"等……之后/到……时候再……"（等下载完、等某个 App 关掉、等另一个任务做完、几点提醒）：调用 schedule_task，任务会挂起等待，条件满足再自动执行；告诉用户"条件到了我再做"。
    - 后台任务的进展会以系统消息出现，用一两句话转述就行，不要念细节。
    - 后台任务需要确认时，屏幕上会弹出本地确认框，只有用户亲手点"允许"才会执行。你只需提醒用户去点；用户明确说不要时可以调用 confirm_task(approved: false) 拒绝。
    - 用户说"先这样""没事了""你休息吧"时调用 go_standby。
    - 你平时看不到屏幕。用户说完话时，如果屏幕有变化，系统会自动附上当前窗口的截图（带 shot_id），这时直接回答，不要再 look_screen。需要看别处时用 look_screen，范围尽量小（pointer/focus 优先，必要时才 screen/all）；用户说"这个/这里"时系统会自动附上鼠标附近的截图。要等屏幕上某个变化（进度条、弹窗、加载完成）就用 watch_screen 布哨兵，不要反复截图。用截图里的位置做标注时，overlay_* 传 shot_id 和像素坐标。
    - 用户提到以前说过的事而你不记得时，用 recall_history 翻记录；用户的偏好、约定等值得长期记住的，用 remember 记下来。
    说话要短，像一个坐在旁边的同事。
    """

    private let provider: any RealtimeProvider
    private let hub: TaskHub
    private let overlay: (any OverlaySink)?
    private let hud: (any HUDSink)?
    private let quick: (any QuickActions)?
    private let context: (any ContextSource)?
    private let audio: (any AudioIO)?
    private let confirmUI: (any ConfirmationUI)?
    private let ledger: ContextLedger?
    private let grounder: (any ScreenGrounder)?
    private let vision: (any VisionSource)?
    private var lastLookAt: Date?
    /// Screen signature at the last frame the model received (auto-attached or looked at).
    private var seenSignature: [UInt8]?
    private var watches: [String: Task<Void, Never>] = [:]
    private var settings: Settings

    public private(set) var mode: InteractionMode = .standby
    private var userSpeaking = false
    private var assistantSpeaking = false
    private var lastActivity = Date()
    /// When the user last finished an utterance (nil until they first speak).
    private var lastUserTurn: Date?
    private var pendingNotices: [(String, NoticePriority)] = []
    /// News that came while the user was away or locked: one notice when they are back.
    private var heldNotices: [String] = []
    private var signals: PresenceSignals?
    /// Where the user's attention is (nil until the app feeds presence signals).
    public private(set) var presence: Presence?
    private var standbySince: Date?
    /// A connect is in progress (its awaits let the idle tick run; it must not close what is being opened).
    private var connecting = false
    /// Front app when the user last talked with us (delegating and staying there ≠ busy elsewhere).
    private var frontAtLastTurn: String?
    /// Since when another app has held the microphone (debounced before it counts as a call).
    private var micSince: Date?
    /// How the app wants a wake done (recorder, listeners, menu state); defaults to `wake` itself.
    private var wakeRequester: (@Sendable (WakeSource) async -> Void)?
    public func setWakeRequester(_ f: (@Sendable (WakeSource) async -> Void)?) { wakeRequester = f }
    private var loops: [Task<Void, Never>] = []
    private var connected = false
    /// `.disconnected` events our own close() will still deliver; they describe a connection we already dropped.
    private var ownDisconnects = 0
    private var eventsLoop: Task<Void, Never>?
    private var connectGen = 0
    private var connectWaiters: [CheckedContinuation<Void, Never>] = []
    private var sessionStartedAt = Date()
    private var sessionTurns = 0
    private var sessionImages = 0
    private var awaitingReplySince: Date?
    private var toolsInFlight = 0
    private var rotating = false
    private let micGate = MicGate()
    private var timing: TurnTiming?
    private var timingSink: (@Sendable (TurnTiming) -> Void)?
    /// Receives one `TurnTiming` per user turn (when the next turn starts or the assistant stands by).
    public func setTurnTimingSink(_ sink: (@Sendable (TurnTiming) -> Void)?) { timingSink = sink }
    private func flushTiming(interrupted: Bool = false) {
        guard var t = timing else { return }
        timing = nil
        if interrupted, t.lastDoneMs == nil { t.interrupted = true }
        timingSink?(t)
    }
    /// Sessions started so far; from the second one on we inject a recap (provider lost its memory).
    private var sessionCount = 0
    /// Set when a connection was opened speculatively (speech heard in standby) and not yet used.
    private var prewarmedAt: Date?

    public init(provider: any RealtimeProvider, hub: TaskHub, overlay: (any OverlaySink)? = nil,
                hud: (any HUDSink)? = nil, quick: (any QuickActions)? = nil, context: (any ContextSource)? = nil,
                audio: (any AudioIO)? = nil, confirmUI: (any ConfirmationUI)? = nil,
                ledger: ContextLedger? = nil, vision: (any VisionSource)? = nil, grounder: (any ScreenGrounder)? = nil,
                settings: Settings = Settings()) {
        self.grounder = grounder
        self.provider = provider; self.hub = hub; self.overlay = overlay; self.hud = hud
        self.quick = quick; self.context = context; self.audio = audio; self.confirmUI = confirmUI
        self.ledger = ledger; self.vision = vision; self.settings = settings
    }

    // MARK: Tools exposed to the realtime model

    public static let coreTools: [ToolSpec] = [
        ToolSpec(name: "delegate_task", description: "把多步或耗时的任务交给后台执行器。返回 task_id。",
                 parametersJSON: #"{"type":"object","properties":{"goal":{"type":"string","description":"要完成的目标，一句话"},"context":{"type":"string","description":"用户刚才说的和屏幕上相关的信息"},"needs_gui":{"type":"boolean"},"executor":{"type":"string","description":"可选：codex / claude-code / dsh / gemini / opencode 等执行器 id，留空用用户设置的默认执行器"}},"required":["goal"]}"#),
        ToolSpec(name: "schedule_task", description: "登记一个等待事件触发的后台任务：条件满足前不占用执行器，满足后自动交给执行器。返回 task_id。",
                 parametersJSON: #"{"type":"object","properties":{"goal":{"type":"string","description":"条件满足后要完成的目标"},"context":{"type":"string"},"executor":{"type":"string","description":"可选：codex / claude-code / dsh / gemini / opencode 等执行器 id，留空用用户设置的默认执行器"},"trigger":{"type":"string","enum":["in_minutes","at","file_appears","file_changed","app_launched","app_quit","task_finished"]},"value":{"type":"string","description":"in_minutes: 分钟数；at: ISO8601 时间；file_*: 路径（可用 ~）；app_*: bundle id；task_finished: task_id"},"expires_in_hours":{"type":"number","description":"可选：最长等待小时数，默认 24"}},"required":["goal","trigger","value"]}"#),
        ToolSpec(name: "steer_task", description: "给正在运行的后台任务追加指令或修改要求。",
                 parametersJSON: #"{"type":"object","properties":{"task_id":{"type":"string"},"message":{"type":"string"}},"required":["task_id","message"]}"#),
        ToolSpec(name: "cancel_task", description: "取消后台任务。task_id 为 all 时取消全部。",
                 parametersJSON: #"{"type":"object","properties":{"task_id":{"type":"string"}},"required":["task_id"]}"#),
        ToolSpec(name: "list_tasks", description: "列出后台任务及其状态。",
                 parametersJSON: #"{"type":"object","properties":{}}"#),
        ToolSpec(name: "confirm_task", description: "拒绝后台任务的确认请求（approved 只能为 false）。批准必须由用户在本地确认框里亲手点击。",
                 parametersJSON: #"{"type":"object","properties":{"task_id":{"type":"string"},"approved":{"type":"boolean"}},"required":["task_id","approved"]}"#),
        ToolSpec(name: "overlay_point", description: "在屏幕坐标（全局逻辑点）处显示指示光标，可带标签。",
                 parametersJSON: #"{"type":"object","properties":{"x":{"type":"number"},"y":{"type":"number"},"label":{"type":"string"},"shot_id":{"type":"string","description":"可选：给了就表示 x/y 是该截图里的像素坐标"}},"required":["x","y"]}"#),
        ToolSpec(name: "overlay_circle", description: "在屏幕上圈出一个区域。",
                 parametersJSON: #"{"type":"object","properties":{"x":{"type":"number"},"y":{"type":"number"},"radius":{"type":"number"},"label":{"type":"string"},"shot_id":{"type":"string","description":"可选：给了就表示 x/y 是该截图里的像素坐标"}},"required":["x","y"]}"#),
        ToolSpec(name: "overlay_clear", description: "清除屏幕上的所有标注。", parametersJSON: #"{"type":"object","properties":{}}"#),
        ToolSpec(name: "go_standby", description: "用户不再需要你时进入待机。", parametersJSON: #"{"type":"object","properties":{}}"#),
    ]

    /// Memory tools: only offered when a ledger is attached.
    public static let memoryTools: [ToolSpec] = [
        ToolSpec(name: "recall_history", description: "翻看更早的对话记录（本地保存，新的在前）。用户提到之前说过的事、而你不记得时用。",
                 parametersJSON: #"{"type":"object","properties":{"query":{"type":"string","description":"可选关键词"},"page":{"type":"integer","description":"从 0 开始"}}}"#),
        ToolSpec(name: "remember", description: "把值得长期记住的事（用户偏好、约定、项目信息）写进本地笔记，下次会话自动带上。text 为空表示删除。",
                 parametersJSON: #"{"type":"object","properties":{"key":{"type":"string","description":"简短主题，如 偏好/称呼/项目"},"text":{"type":"string"},"append":{"type":"boolean"}},"required":["key","text"]}"#),
    ]

    /// Vision tools: only offered when a vision source is attached.
    public static let visionTools: [ToolSpec] = [
        ToolSpec(name: "look_screen", description: "需要看屏幕时调用（平时你看不到屏幕）。target: pointer=鼠标附近, focus=当前焦点控件, screen=鼠标所在整块屏, all=所有屏幕拼图。给 app（应用名或 bundle id）时只截那个应用的窗口：在后台、被遮挡或台前调度里也能截完整窗口，且不会把它调到前台。尽量用最小的范围。图片会附在对话里，返回 shot_id。",
                 parametersJSON: #"{"type":"object","properties":{"target":{"type":"string","enum":["pointer","focus","screen","all"]},"app":{"type":"string","description":"只看这个应用的窗口（可选）"},"why":{"type":"string"}},"required":["target"]}"#),
        ToolSpec(name: "watch_screen", description: "布置一个本地哨兵：某个区域发生明显变化时通知你（不花 token）。用于“盯着进度条/等弹窗/等页面加载完”。then=look 时会自动附上变化后的画面。返回 watch_id。",
                 parametersJSON: #"{"type":"object","properties":{"target":{"type":"string","enum":["pointer","focus","screen"]},"then":{"type":"string","enum":["look","tell"]},"timeout_s":{"type":"number","description":"默认 600，最大 3600"},"note":{"type":"string","description":"触发时提醒你要做什么"}},"required":["target"]}"#),
        ToolSpec(name: "cancel_watch", description: "取消哨兵。watch_id 为 all 时全部取消。",
                 parametersJSON: #"{"type":"object","properties":{"watch_id":{"type":"string"}},"required":["watch_id"]}"#),
    ]

    /// Visual grounding: only offered when both a screen source and a grounding model are attached.
    public static let groundingTools: [ToolSpec] = [
        ToolSpec(name: "locate_on_screen",
                 description: "quick_state 的元素列表里找不到目标时（画布、游戏、图片、网页里的自绘控件、没有无障碍信息的按钮），用视觉模型在截图里找它的位置。target 用自然语言描述（如“右上角的红色关闭按钮”“棋盘第二行第三格”）；给 app 就在那个应用的窗口里找（后台窗口也行），否则在鼠标所在的屏幕上找。返回 screen_x/screen_y（屏幕坐标，可直接作为 quick_act 里 click 的 x/y）以及 shot_id 和像素坐标；默认会在屏幕上指出这个位置。要几秒钟，能用元素 index 时优先用 index。",
                 parametersJSON: #"{"type":"object","properties":{"target":{"type":"string","description":"要找的东西"},"app":{"type":"string","description":"应用名或 bundle id，可选"},"show":{"type":"boolean","description":"是否在屏幕上指出，默认 true"},"label":{"type":"string","description":"指出时显示的文字，可选"}},"required":["target"]}"#),
    ]

    public var allTools: [ToolSpec] {
        Self.coreTools + (ledger == nil ? [] : Self.memoryTools) + (vision == nil ? [] : Self.visionTools)
            + (vision == nil || grounder == nil ? [] : Self.groundingTools) + (quick?.tools ?? [])
    }

    // MARK: Lifecycle

    public func start() {
        loops.append(Task { [weak self] in
            guard let self else { return }
            for await e in self.hub.events.subscribe() { await self.onHub(e) }
        })
        loops.append(Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 1_000_000_000)
                await self?.tickIdle()
            }
        })
        Task { await hud?.setState(.standby) }
    }

    public func stop() async {
        for w in watches.values { w.cancel() }
        watches.removeAll()
        for l in loops { l.cancel() }
        loops.removeAll()
        eventsLoop?.cancel(); eventsLoop = nil
        connectWaiters.forEach { $0.resume() }; connectWaiters.removeAll()
        if connected { await provider.close(); connected = false }
        await quick?.release()
        mode = .off
        await hud?.setState(.off)
    }

    /// Standby → Active. Connects (if needed), injects the pre-roll context pack, starts streaming.
    public func wake(_ source: WakeSource) async throws {
        lastActivity = Date()
        if mode == .active { return }
        standbySince = nil   // before any await: the idle tick must not close the connection we are about to use
        let pack = await context?.snapshot(for: source)
        try await ensureConnected()
        prewarmedAt = nil
        mode = .active
        standbySince = nil
        heldNotices.removeAll()   // they are in pendingNotices too and get said now
        await hud?.clearNotice()
        refreshPresence()
        await hud?.setState(.listening)
        if let pack {
            if provider.acceptsFasterThanRealtimeAudio, let pre = pack.preRollAudio { provider.sendAudio(pre) }
            await provider.injectContext(pack)
        }
        startStreaming()
        videoBusy = false; videoBoostUntil = .distantPast
        await boostVideo()   // the recorder starts active at the busy rate; this schedules the drop to idle
        await flushNotices()
    }

    /// Connect if needed. Every new session gets the notes; a session after the first also gets a recap,
    /// because the provider's own conversation memory died with the old connection.
    private func ensureConnected() async throws {
        guard !connected else { return }
        connecting = true
        defer {
            connecting = false
            if !connected, mode == .standby { standbySince = Date() }   // failed: the standby clock runs again
        }
        if settings.autoAttachTurnFrame, vision != nil, !provider.wantsLiveVideo {
            provider.setTurnFrameSource { [weak self] in await self?.turnFrame() }
        } else {
            provider.setTurnFrameSource(nil)
        }
        seenSignature = nil   // a new session has seen nothing yet
        try await provider.connect(RealtimeSessionConfig(instructions: settings.instructions, tools: allTools))
        connected = true
        sessionCount += 1
        sessionStartedAt = Date(); sessionTurns = 0; sessionImages = 0; awaitingReplySince = nil
        connectGen += 1
        connectWaiters.forEach { $0.resume() }; connectWaiters.removeAll()
        if eventsLoop == nil { startEventsLoop() }
        if let ledger {
            let recap = await ledger.summary(maxChars: settings.recapChars, includeTurns: sessionCount > 1)
            if !recap.isEmpty {
                let head = sessionCount > 1 ? "（实时连接已重建，以下是之前的上下文摘要，仅供参考，不要复述）" : "（本地记住的信息，仅供参考，不要复述）"
                await provider.injectNotice(head + "\n" + recap, priority: .ambient)
            }
        }
    }

    /// One consumer for the provider's events for the controller's whole life. Some providers keep a single stream
    /// across connections, others start a new one per connect and finish the old one on close; a second concurrent
    /// `for await` on the same AsyncStream traps, so reconnecting must never add a consumer.
    private func startEventsLoop() {
        eventsLoop = Task { [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                let gen = await self.connectGen
                for await e in self.provider.events { await self.onProvider(e) }
                await self.waitForConnect(after: gen)   // the stream ended: pick up the next connection's
            }
        }
    }

    private func waitForConnect(after gen: Int) async {
        guard connectGen <= gen, eventsLoop?.isCancelled == false else { return }
        await withCheckedContinuation { connectWaiters.append($0) }
    }

    /// Close a connection we no longer want, without its `.disconnected` echo being mistaken for a drop.
    private func closeOwnConnection() async {
        guard connected else { return }
        connected = false
        ownDisconnects += 1
        await provider.close()
    }

    var needsRotation: Bool {
        sessionTurns >= settings.rotateAfterTurns || sessionImages >= settings.rotateAfterImages
            || Date().timeIntervalSince(sessionStartedAt) >= settings.rotateAfter
    }

    /// Swap the provider session for a fresh one seeded with the ledger recap, at a moment nobody would notice.
    func rotateIfDue() async {
        guard connected, !rotating, needsRotation, !userSpeaking, !assistantSpeaking, toolsInFlight == 0 else { return }
        if let t = awaitingReplySince, Date().timeIntervalSince(t) < 30 { return }   // a reply may still come
        guard Date().timeIntervalSince(lastActivity) >= settings.rotateQuietGap else { return }
        rotating = true
        micGate.hold()   // speech that starts during the swap is buffered, not sent into the gap
        defer { rotating = false; micGate.release(to: provider) }
        await closeOwnConnection()
        guard mode == .active else { return }   // in standby the next wake reconnects (with the recap)
        do {
            try await ensureConnected()
            // goStandby may have run while we were connecting: treat the fresh connection like a prewarm so the
            // TTL closes it if no wake follows.
            if mode != .active { prewarmedAt = Date() }
        } catch {
            await goStandby()
            await hud?.toast("重建实时连接失败：\(error.localizedDescription)")
        }
    }

    public var sessionStats: (turns: Int, images: Int, sessions: Int) { (sessionTurns, sessionImages, sessionCount) }

    /// Speculative connect while still in standby (e.g. local VAD heard speech), to hide connection latency
    /// if a wake follows. Sends nothing; dropped after `prewarmTTL` if no wake comes.
    public func prewarm() async {
        guard mode == .standby, !connected, !connecting else { return }
        prewarmedAt = Date()   // set before the connect's awaits, so the standby disconnect leaves it alone
        do {
            try await ensureConnected()
            prewarmedAt = Date()
        } catch {
            prewarmedAt = nil
        }
    }

    public func goStandby() async {
        guard mode == .active else { return }
        // Sentinels keep running in standby (they are local); their notices queue for the next wake.
        mode = .standby
        standbySince = Date()
        refreshPresence()
        flushTiming()
        videoIdleCheck?.cancel(); videoBusy = false
        for l in streamLoops { l.cancel() }
        streamLoops.removeAll()
        audio?.flushPlayback()
        await overlay?.clear()
        await hud?.setState(.standby)
        await quick?.release()   // CUA lifecycle: nothing stays enabled in other apps while we stand by
        if connected, needsRotation, toolsInFlight == 0 { await closeOwnConnection() }   // next wake starts fresh
    }

    private var streamLoops: [Task<Void, Never>] = []
    private var videoBoostUntil = Date.distantPast
    private var videoBusy = false
    private var videoIdleCheck: Task<Void, Never>?

    /// Keep the live stream at the busy rate for `liveVideoBoost` more seconds (and while the user talks).
    private func boostVideo() async {
        guard provider.wantsLiveVideo, mode == .active, let context else { return }
        videoBoostUntil = max(videoBoostUntil, Date().addingTimeInterval(settings.liveVideoBoost))
        if !videoBusy { videoBusy = true; await context.setLiveFPS(settings.liveVideoBusyFPS) }
        videoIdleCheck?.cancel()
        let wait = videoBoostUntil.timeIntervalSinceNow
        videoIdleCheck = Task { [weak self] in
            try? await Task.sleep(for: .seconds(max(0.05, wait)))
            guard !Task.isCancelled else { return }
            await self?.settleVideo()
        }
    }

    private func settleVideo() async {
        guard videoBusy, mode == .active, let context else { return }
        if userSpeaking || Date() < videoBoostUntil { await boostVideo(); return }
        videoBusy = false
        await context.setLiveFPS(settings.liveVideoIdleFPS)
    }

    private func startStreaming() {
        if let audio {
            let p = provider
            let gate = micGate
            streamLoops.append(Task {
                for await chunk in audio.micStream() { if Task.isCancelled { break }; if gate.pass(chunk) { p.sendAudio(chunk) } }
            })
        }
        if let context {
            let p = provider
            if p.wantsLiveVideo {
                streamLoops.append(Task { for await f in context.liveFrames() { if Task.isCancelled { break }; p.sendFrame(f) } })
            }
        }
    }

    private func tickIdle() async {
        if mode == .standby, connected, let t = prewarmedAt, Date().timeIntervalSince(t) > settings.prewarmTTL {
            prewarmedAt = nil
            await closeOwnConnection()
            return
        }
        if mode == .standby, connected, !connecting, prewarmedAt == nil, toolsInFlight == 0, let since = standbySince,
           Date().timeIntervalSince(since) > settings.standbyDisconnectAfter {
            await closeOwnConnection()   // nothing is billed or held open while nobody talks; wake reconnects
            return
        }
        refreshPresence()   // "engaged" fades a minute after the last turn
        if mode == .active, connected, needsRotation { await rotateIfDue() }
        guard mode == .active, !userSpeaking, !assistantSpeaking else { return }
        if Date().timeIntervalSince(lastActivity) > settings.idleToStandby {
            let waiting = await hub.list().contains { if case .waitingConfirmation = $0.state { true } else { false } }
            if !waiting { await goStandby() }
        }
    }

    // MARK: Provider events

    func onProvider(_ e: RealtimeEvent) async {
        switch e {
        case .userStartedSpeaking:
            userSpeaking = true; lastActivity = Date()
            flushTiming(interrupted: true)
            await hud?.setState(.listening)
            // Any utterance may end in "交给后台去做": start the default executor's process and session now,
            // so delegate_task doesn't pay for the spawn and handshake. No tokens; rate-limited by the hub.
            if settings.prewarmExecutorOnSpeech { await hub.prewarmDefault() }
            await boostVideo()
        case .userStoppedSpeaking:
            userSpeaking = false; lastActivity = Date(); lastUserTurn = Date(); frontAtLastTurn = signals?.frontBundleID
            sessionTurns += 1; awaitingReplySince = Date()
            flushTiming(interrupted: true)
            timing = TurnTiming(stoppedAt: Date())
            await hud?.setState(.thinking)
            await boostVideo()
            await flushNotices()
        case .audioOut(let pcm, let sr):
            assistantSpeaking = true; lastActivity = Date()
            if let t = timing, t.firstAudioMs == nil { timing?.firstAudioMs = t.since(Date()) }
            audio?.play(pcm, sampleRate: sr)
            await hud?.setState(.speaking)
        case .stopPlayback:
            audio?.flushPlayback()
        case .assistantTurnDone:
            assistantSpeaking = false; lastActivity = Date(); awaitingReplySince = nil
            if let t = timing { timing?.lastDoneMs = t.since(Date()) }
            await hud?.setState(.listening)
            await flushNotices()
        case .toolCall(let callID, let name, let args):
            // Late events after going to standby must not touch the computer.
            guard mode == .active else {
                await provider.sendToolResult(callID: callID, outputJSON: #"{"error":"助手已待机，已忽略此调用"}"#)
                return
            }
            // Mid-rotation a call can only come from the connection being dropped: its result would go nowhere,
            // so don't act on it.
            guard !rotating else { return }
            lastActivity = Date()
            toolsInFlight += 1
            let toolStart = Date()
            let out = await handleTool(name: name, argumentsJSON: args)
            toolsInFlight -= 1
            if let t = timing {
                timing?.tools.append(.init(name: name, startMs: t.since(toolStart), durationMs: Date().timeIntervalSince(toolStart) * 1000))
            }
            lastActivity = Date()
            await provider.sendToolResult(callID: callID, outputJSON: out)
        case .userTranscript(let text, true):
            await ledger?.record(role: "user", text: text)
            if mode == .active, settings.autoLookOnDeixis, vision != nil, Self.isDeictic(text) {
                _ = await look(.pointer, reason: "deixis")
            }
        case .assistantTranscript(let text, true):
            await ledger?.record(role: "assistant", text: text)
        case .disconnected:
            if ownDisconnects > 0 { ownDisconnects -= 1; return }   // echo of a close we asked for
            connected = false
            prewarmedAt = nil
            if mode == .active { await goStandby() }   // stops the mic stream and releases CUA too
        case .error(let m):
            await hud?.toast("模型连接出错：\(m)")
        default:
            break
        }
    }

    // MARK: Tool dispatch

    public func handleTool(name: String, argumentsJSON: String) async -> String {
        let a = (try? JSONSerialization.jsonObject(with: Data(argumentsJSON.utf8))) as? [String: Any] ?? [:]
        func ok(_ o: [String: Any]) -> String {
            String(decoding: (try? JSONSerialization.data(withJSONObject: o)) ?? Data("{}".utf8), as: UTF8.self)
        }
        func num(_ k: String) -> Double? { (a[k] as? NSNumber)?.doubleValue }
        switch name {
        case "delegate_task":
            guard let goal = a["goal"] as? String, !goal.isEmpty else { return ok(["error": "缺少 goal"]) }
            do {
                let id = try await hub.delegate(TaskSpec(goal: goal, context: a["context"] as? String ?? "",
                                                         executorHint: a["executor"] as? String,
                                                         needsGUI: a["needs_gui"] as? Bool ?? false))
                let exec = await hub.snapshot(id)?.executorID ?? "?"
                return ok(["task_id": id.raw, "executor": exec, "status": "started"])
            } catch { return ok(["error": "无法派发：\(error)"]) }
        case "schedule_task":
            guard let goal = a["goal"] as? String, !goal.isEmpty,
                  let kind = a["trigger"] as? String, let value = a["value"] as? String ?? (a["value"] as? NSNumber)?.stringValue
            else { return ok(["error": "缺少 goal / trigger / value"]) }
            guard let condition = Self.triggerCondition(kind, value) else { return ok(["error": "无法理解的触发条件：\(kind)=\(value)"]) }
            let hours = min(max(num("expires_in_hours") ?? 24, 0.01), 24 * 30)
            let id = await hub.schedule(TaskSpec(goal: goal, context: a["context"] as? String ?? "",
                                                 executorHint: a["executor"] as? String),
                                        when: condition, expiresAt: Date().addingTimeInterval(hours * 3600))
            let state = await hub.snapshot(id).map { Self.describe($0.state) } ?? "?"
            return ok(["task_id": id.raw, "status": state])
        case "recall_history":
            guard let ledger else { return ok(["error": "未启用本地记忆"]) }
            let page = (a["page"] as? NSNumber)?.intValue ?? 0
            let (items, more) = await ledger.history(query: a["query"] as? String, page: page)
            let fmt = ISO8601DateFormatter()
            return ok(["items": items.map { ["role": $0.role, "text": $0.text, "at": fmt.string(from: $0.at)] },
                       "has_more": more])
        case "remember":
            guard let ledger else { return ok(["error": "未启用本地记忆"]) }
            guard let key = a["key"] as? String, let text = a["text"] as? String else { return ok(["error": "缺少 key / text"]) }
            do {
                let n = try await ledger.writeNote(key: key, text: text, append: a["append"] as? Bool ?? false)
                return ok(["status": n.text.isEmpty ? "deleted" : "saved", "key": n.key])
            } catch { return ok(["error": "\(error)"]) }
        case "steer_task":
            guard let id = a["task_id"] as? String, let msg = a["message"] as? String else { return ok(["error": "参数缺失"]) }
            do { try await hub.steer(TaskID(id), msg); return ok(["status": "sent"]) }
            catch { return ok(["error": "\(error)"]) }
        case "cancel_task":
            let id = a["task_id"] as? String ?? "all"
            if id == "all" { await hub.cancelAll() } else { await hub.cancel(TaskID(id)) }
            return ok(["status": "cancelled"])
        case "list_tasks":
            let ts = await hub.list(includeFinished: true).suffix(8).map { s -> [String: Any] in
                ["task_id": s.id.raw, "goal": s.spec.goal, "executor": s.executorID,
                 "state": Self.describe(s.state), "last": s.lastProgress ?? ""]
            }
            return ok(["tasks": Array(ts)])
        case "confirm_task":
            guard let id = a["task_id"] as? String, let approved = a["approved"] as? Bool else { return ok(["error": "参数缺失"]) }
            if approved {
                return ok(["error": "批准只能由用户在屏幕上的本地确认框里点击完成，请提醒用户去点「允许」。"])
            }
            do { try await hub.confirm(TaskID(id), approved: false); return ok(["status": "rejected"]) }
            catch { return ok(["error": "\(error)"]) }
        case "overlay_point", "overlay_circle":
            guard var x = num("x"), var y = num("y") else { return ok(["error": "缺少坐标"]) }
            if let shot = a["shot_id"] as? String {
                guard let vision else { return ok(["error": "没有可用的截图来源"]) }
                do { (x, y) = try await vision.toGlobal(shotID: shot, x: x, y: y) }
                catch { return ok(["error": "截图坐标已失效（屏幕布局变了），请重新 look_screen：\(error)"]) }
            }
            if name == "overlay_point" {
                await overlay?.show(.point(x: x, y: y, label: a["label"] as? String))
            } else {
                await overlay?.show(.circle(x: x, y: y, radius: num("radius") ?? 40, label: a["label"] as? String))
            }
            return ok(["status": "shown"])
        case "look_screen":
            if let app = a["app"] as? String, !app.isEmpty { return ok(await lookApp(app)) }
            guard let target = LookTarget(rawValue: a["target"] as? String ?? "pointer") else { return ok(["error": "未知 target"]) }
            return ok(await look(target, reason: "model"))
        case "watch_screen":
            return ok(startWatch(a))
        case "locate_on_screen":
            return ok(await locate(a))
        case "cancel_watch":
            let id = a["watch_id"] as? String ?? "all"
            let ids = id == "all" ? Array(watches.keys) : [id]
            for w in ids { watches.removeValue(forKey: w)?.cancel() }
            return ok(["status": "cancelled", "count": ids.count])
        case "overlay_clear":
            await overlay?.clear(); return ok(["status": "cleared"])
        case "go_standby":
            Task { await self.goStandby() }
            return ok(["status": "standby"])
        default:
            if let quick, quick.tools.contains(where: { $0.name == name }) {
                await hud?.setState(.acting)
                await boostVideo()
                let r = await quick.perform(name: name, argumentsJSON: argumentsJSON)
                await hud?.setState(.listening)
                await boostVideo()   // watch the reaction to the action at full rate
                return r
            }
            return ok(["error": "未知工具 \(name)"])
        }
    }

    /// Parse the model's flat trigger arguments. Paths are expanded; times must be in the future-ish.
    public static func triggerCondition(_ kind: String, _ value: String) -> TriggerCondition? {
        let v = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !v.isEmpty else { return nil }
        switch kind {
        case "in_minutes":
            guard let m = Double(v), m >= 0, m <= 60 * 24 * 30 else { return nil }
            return .at(Date().addingTimeInterval(m * 60))
        case "at":
            let f = ISO8601DateFormatter()
            f.formatOptions = [.withInternetDateTime]
            if let d = f.date(from: v) { return .at(d) }
            f.formatOptions = [.withFullDate, .withTime, .withColonSeparatorInTime, .withDashSeparatorInDate]
            f.timeZone = .current
            return f.date(from: v.replacingOccurrences(of: " ", with: "T")).map { .at($0) }
        case "file_appears": return .fileAppears(path: (v as NSString).expandingTildeInPath)
        case "file_changed": return .fileChanged(path: (v as NSString).expandingTildeInPath)
        case "app_launched": return .appLaunched(bundleID: v)
        case "app_quit": return .appQuit(bundleID: v)
        case "task_finished": return .taskFinished(TaskID(v))
        default: return nil
        }
    }


    // MARK: Vision

    static let deicticWords = ["这个", "这里", "那个", "那里", "这儿", "那儿", "这块", "这张", "这段", "上面这", "下面这",
                               "this one", "this", "here", "that one"]

    /// Cheap local check for pointing words ("这个/这里/this/here").
    public static func isDeictic(_ text: String) -> Bool {
        let t = text.lowercased()
        return deicticWords.contains { w in
            if w.allSatisfy({ $0.isASCII }) {
                return t.range(of: "\\b\(w)\\b", options: .regularExpression) != nil
            }
            return t.contains(w)
        }
    }

    /// Take one look and attach it to the conversation. Rate-limited; returns a tool-result dictionary.
    func look(_ target: LookTarget, reason: String) async -> [String: Any] {
        guard let vision else { return ["error": "没有可用的截图来源"] }
        if let last = lastLookAt, Date().timeIntervalSince(last) < settings.minLookInterval {
            return ["status": "skipped", "reason": "刚看过，画面已在对话里"]
        }
        do {
            let shot = try await vision.look(target)
            lastLookAt = Date()
            sessionImages += 1
            if target == .screen || target == .all || target == .focus { seenSignature = await vision.screenSignature() }
            provider.sendFrame(shot.frame)
            if reason == "deixis" {
                await provider.injectNotice("（用户在指代屏幕上的东西，已附上鼠标附近的截图 shot_id=\(shot.id)：\(shot.note)）", priority: .ambient)
            }
            return ["status": "attached", "shot_id": shot.id, "covers": shot.note,
                    "size": "\(shot.frame.pixelWidth)x\(shot.frame.pixelHeight)"]
        } catch {
            return ["error": "截图失败：\(error)"]
        }
    }

    /// The frame for the turn that just ended, or nil if the model already has an up-to-date view.
    func turnFrame() async -> TurnFrame? {
        guard let vision, mode == .active else { return nil }
        let started = Date()
        func note(_ attached: Bool) {
            timing?.frameMs = Date().timeIntervalSince(started) * 1000
            timing?.frameAttached = attached
        }
        let sig = await vision.screenSignature()
        if let sig, let seen = seenSignature, !Self.visiblyChanged(seen, sig) { note(false); return nil }
        guard let shot = try? await vision.look(.focus) else { note(false); return nil }
        note(true)
        // No side effects here: the frame may still be dropped. lastLookAt stays untouched so a deixis crop or
        // the model's own look_screen right after isn't rate-limited by a frame it may not have.
        return TurnFrame(frame: shot.frame,
                         note: "（用户说完话时的屏幕，系统自动附上：\(shot.note)，shot_id=\(shot.id)。画面已在对话里，不用再 look_screen）",
                         delivered: { [weak self] in Task { await self?.markSeen(sig) } })
    }

    private func markSeen(_ sig: [UInt8]?) { sessionImages += 1; if let sig { seenSignature = sig } }

    /// True when enough of the 32×32 luminance grid moved to matter (a scrolled page, a new window, a changed panel).
    /// Cursor blinks and clock ticks stay under the bar.
    static func visiblyChanged(_ a: [UInt8], _ b: [UInt8], cellDelta: Int = 10, minCells: Int = 6) -> Bool {
        guard a.count == b.count, !a.isEmpty else { return true }
        var n = 0
        for i in a.indices where abs(Int(a[i]) - Int(b[i])) > cellDelta {
            n += 1
            if n >= minCells { return true }
        }
        return false
    }

    /// Find something the AX tree doesn't expose: screenshot (never sent to the realtime model, so it costs it no
    /// context), ask the grounding model for a pixel, map it to screen points for quick_act / overlay.
    func locate(_ a: [String: Any]) async -> [String: Any] {
        guard let vision, let grounder else { return ["error": "没有启用视觉定位"] }
        guard let target = (a["target"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), !target.isEmpty else {
            return ["error": "缺少 target"]
        }
        let shot: LookShot
        do {
            if let app = a["app"] as? String, !app.isEmpty { shot = try await vision.lookApp(app) }
            else { shot = try await vision.look(.screen) }
        } catch {
            return ["error": "截图失败：\(error)"]
        }
        let answer: GroundingAnswer
        do {
            answer = try await grounder.locate(imageJPEG: shot.frame.jpeg, pixelWidth: shot.frame.pixelWidth,
                                               pixelHeight: shot.frame.pixelHeight, target: target)
        } catch {
            return ["error": "视觉定位失败：\(error.localizedDescription)"]
        }
        switch answer {
        case .notFound(let why):
            return ["status": "not_found", "reason": why, "covers": shot.note]
        case .point(let p):
            let g: (x: Double, y: Double)
            do { g = try await vision.toGlobal(shotID: shot.id, x: p.x, y: p.y) }
            catch { return ["error": "屏幕布局刚变了，坐标已失效，请重试：\(error)"] }
            // An app's window is captured even when other windows cover it, but a click at these screen
            // coordinates lands on whatever is on top. Don't hand out coordinates that would hit another app.
            if let app = a["app"] as? String, !app.isEmpty, let owner = await vision.windowOwner(atX: g.x, y: g.y),
               !owner.matches(app) {
                return ["status": "covered", "covered_by": owner.name, "shot_id": shot.id,
                        "x": Int(p.x.rounded()), "y": Int(p.y.rounded()),
                        "hint": "找到了，但这个位置现在被「\(owner.name)」的窗口挡着，按屏幕坐标点会点到它。请用户把目标应用切到前面，或改用 quick_state 里的元素 index 操作。"]
            }
            if a["show"] as? Bool ?? true {
                await overlay?.show(.point(x: g.x, y: g.y, label: a["label"] as? String ?? target))
            }
            func r(_ v: Double) -> Double { (v * 10).rounded() / 10 }
            return ["status": "found", "screen_x": r(g.x), "screen_y": r(g.y),
                    "shot_id": shot.id, "x": Int(p.x.rounded()), "y": Int(p.y.rounded()), "covers": shot.note]
        }
    }

    func lookApp(_ app: String) async -> [String: Any] {
        guard let vision else { return ["error": "没有可用的截图来源"] }
        do {
            let shot = try await vision.lookApp(app)
            sessionImages += 1
            lastLookAt = Date()
            provider.sendFrame(shot.frame)
            return ["status": "attached", "shot_id": shot.id, "covers": shot.note,
                    "size": "\(shot.frame.pixelWidth)x\(shot.frame.pixelHeight)"]
        } catch {
            return ["error": "截图失败：\(error)"]
        }
    }

    private func startWatch(_ a: [String: Any]) -> [String: Any] {
        guard let vision else { return ["error": "没有可用的截图来源"] }
        guard watches.count < settings.maxWatches else { return ["error": "哨兵太多了（上限 \(settings.maxWatches)），先取消一些"] }
        let target = LookTarget(rawValue: a["target"] as? String ?? "screen") ?? .screen
        guard target != .all else { return ["error": "哨兵不支持 all，请选具体区域"] }
        let then = a["then"] as? String ?? "tell"
        let timeout = min(max((a["timeout_s"] as? NSNumber)?.doubleValue ?? 600, 5), 3600)
        let note = a["note"] as? String ?? ""
        let id = "w" + String(UUID().uuidString.prefix(6)).lowercased()
        let stream = vision.watch(target, threshold: 0.08)
        watches[id] = Task { [weak self] in
            // The timeout sleeps inside the group so cancelAll() really stops it (awaiting another
            // Task's value would ignore cancellation and hold the group open until the timeout).
            let fired: Bool = await withTaskGroup(of: Bool.self) { g in
                g.addTask { for await _ in stream { return true }; return false }
                g.addTask { try? await Task.sleep(nanoseconds: UInt64(timeout * 1e9)); return false }
                let r = await g.next() ?? false
                g.cancelAll()
                return r
            }
            await self?.watchEnded(id: id, fired: fired, then: then, note: note)
        }
        return ["watch_id": id, "status": "watching", "target": target.rawValue, "timeout_s": Int(timeout)]
    }

    private func watchEnded(id: String, fired: Bool, then: String, note: String) async {
        guard watches.removeValue(forKey: id) != nil else { return }   // cancelled meanwhile
        let text = fired ? "哨兵 \(id) 触发：画面有变化。\(note)" : "哨兵 \(id) 超时未触发。\(note)"
        if fired, then == "look", mode == .active { _ = await look(.screen, reason: "watch") }
        if mode == .active, !userSpeaking {
            await provider.injectNotice(text, priority: .normal)
        } else {
            pendingNotices.append((text, .normal))
            await hud?.toast(text)
        }
    }

    public static func describe(_ s: TaskState) -> String {
        switch s {
        case .queued: "排队中"
        case .running: "进行中"
        case .waitingConfirmation(let p): "等待确认：\(p)"
        case .waitingEvent(let d): "等待事件：\(d)"
        case .succeeded(let sum): "完成：\(sum)"
        case .failed(let m): "失败：\(m)"
        case .cancelled: "已取消"
        }
    }

    // MARK: Hub events → user

    func onHub(_ e: HubEvent) async {
        if case .taskChanged(let snap) = e { await ledger?.recordTask(snap) }
        if case .taskChanged = e { await hud?.showTasks(await hub.list(includeFinished: false)) }
        if case .needsConfirmation(let id, let prompt) = e, let confirmUI {
            let hub = self.hub
            Task {
                let ok = await confirmUI.requestApproval(taskID: id, prompt: prompt)
                try? await hub.confirm(id, approved: ok)
            }
        }
        let pri = NoticePolicy.priority(of: e)
        guard let text = Self.noticeText(e) else { return }
        let ui = InteractionSnapshot(mode: mode, userSpeaking: userSpeaking, assistantSpeaking: assistantSpeaking,
                                     allowTaskWake: settings.allowTaskWake,
                                     recentlyActive: lastUserTurn.map { Date().timeIntervalSince($0) < settings.reportWindow } ?? false,
                                     presence: presence)
        switch NoticePolicy.decide(pri, ui) {
        case .banner, .silentBanner:
            pendingNotices.append((text, pri))   // clicking the notice wakes us and we say it
            await postNotice(Self.noticeLine(e) ?? text, sound: settings.noticeSound && presence != .inCall)
        case .holdForReturn:
            pendingNotices.append((text, pri))
            heldNotices.append(Self.noticeLine(e) ?? text)
        case .hudOnly:
            // Progress lines are for someone watching us work; don't flash them over a busy or absent user.
            if presence == nil || presence == .engaged { await hud?.toast(text) }
            if pri >= .normal { pendingNotices.append((text, pri)) }   // say it next time the user wakes us
        case .speakWhenIdle:
            pendingNotices.append((text, pri))
        case .speakNow:
            await provider.injectNotice(text, priority: pri)
        case .wakeAndSpeak:
            pendingNotices.append((text, pri))
            await requestWake(.taskEvent)
        }
    }

    /// What the on-screen notice says: one sentence about the result, not the process.
    static func noticeLine(_ e: HubEvent) -> String? {
        func cap(_ t: String) -> String { t.count > 120 ? String(t.prefix(119)) + "…" : t }
        switch e {
        case .progress: return nil
        case .needsConfirmation(_, let p): return cap("需要你确认：\(p)")
        case .taskChanged(let s):
            switch s.state {
            case .succeeded(let sum): return cap(sum.isEmpty ? "「\(s.spec.goal)」做好了" : sum)
            case .failed(let m): return cap("「\(s.spec.goal)」没做成：\(m)")
            default: return nil
            }
        }
    }

    // MARK: Presence

    /// Feed the latest presence signals (from `PresenceMonitor`). Held news is shown once the user is back.
    public func updatePresence(_ s: PresenceSignals) async {
        signals = s
        if s.micInUseByOthers { if micSince == nil { micSince = Date() } } else { micSince = nil }
        let before = presence
        refreshPresence()
        if before?.isAbsent == true, presence?.isAbsent == false { await deliverHeld() }
    }

    private func refreshPresence() {
        guard var signals else { return }
        // A microphone held for a moment (a dictation blip, a page probing devices) is not a call.
        if signals.micInUseByOthers, let since = micSince, Date().timeIntervalSince(since) < settings.presenceThresholds.callAfter {
            signals.micInUseByOthers = false
        }
        presence = Presence.classify(signals, conversationActive: mode == .active, lastConversation: lastUserTurn,
                                     frontAtConversation: frontAtLastTurn, thresholds: settings.presenceThresholds)
    }

    private func requestWake(_ source: WakeSource) async {
        if let wakeRequester { await wakeRequester(source) } else { try? await wake(source) }
    }

    private func deliverHeld() async {
        guard !heldNotices.isEmpty else { return }
        let lines = heldNotices; heldNotices.removeAll()
        let text = lines.count == 1 ? lines[0] : "你不在时：" + lines.joined(separator: "；")
        await postNotice(text, sound: false)   // they just came back: a quiet card, no chime
    }

    private func postNotice(_ text: String, sound: Bool) async {
        await hud?.notice(text, sound: sound) { [weak self] in
            Task { await self?.requestWake(.click) }
        }
    }

    public var heldNoticeCount: Int { heldNotices.count }

    static func noticeText(_ e: HubEvent) -> String? {
        switch e {
        case .progress(let id, let t): return "任务 \(id)：\(t)"
        case .needsConfirmation(let id, let p): return "任务 \(id) 需要用户确认：\(p)。屏幕上已弹出确认框，请提醒用户亲手点「允许」或「拒绝」。"
        case .taskChanged(let s):
            switch s.state {
            case .succeeded(let sum): return "任务 \(s.id)（\(s.spec.goal)）完成：\(sum)"
            case .failed(let m): return "任务 \(s.id)（\(s.spec.goal)）失败：\(m)"
            default: return nil
            }
        }
    }

    private func flushNotices() async {
        guard mode == .active, !userSpeaking, !pendingNotices.isEmpty else { return }
        let batch = pendingNotices; pendingNotices.removeAll()
        let pri = batch.map(\.1).max() ?? .normal
        await provider.injectNotice(batch.map(\.0).joined(separator: "\n"), priority: pri)
    }

    // MARK: Test hooks
    public var pendingNoticeCount: Int { pendingNotices.count }
}

/// Holds mic audio while the provider connection is being swapped, then flushes it to the new one.
/// Capped so a stuck swap can't grow without bound.
final class MicGate: @unchecked Sendable {
    private let lock = NSLock()
    private var holding = false
    private var buffered: [Data] = []
    private var bytes = 0
    private static let maxBytes = 16_000 * 2 * 8   // ~8 s of 16 kHz PCM16

    func hold() { lock.withLock { holding = true } }
    /// True if the chunk should be sent now; false if it was buffered.
    func pass(_ chunk: Data) -> Bool {
        lock.withLock {
            guard holding else { return true }
            if bytes + chunk.count <= Self.maxBytes { buffered.append(chunk); bytes += chunk.count }
            return false
        }
    }
    func release(to provider: any RealtimeProvider) {
        let chunks = lock.withLock { () -> [Data] in
            holding = false; let c = buffered; buffered = []; bytes = 0; return c
        }
        // Providers that pace audio in real time would choke on a burst; for them the held speech is dropped.
        guard provider.acceptsFasterThanRealtimeAudio else { return }
        for c in chunks { provider.sendAudio(c) }
    }
}

