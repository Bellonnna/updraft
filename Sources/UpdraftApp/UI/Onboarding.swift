import AppKit
import DesignSystem
import SwiftUI

/// First-launch guide (spec §3.8): welcome → permissions → model → ready. Skippable at any point; everything here is
/// also in Settings.
enum OnboardingStep: Int, CaseIterable {
    case welcome, permissions, model, executors, ready
}

@MainActor @Observable
final class OnboardingModel {
    var step: OnboardingStep
    let settings: SettingsModel
    var onFinish: (() -> Void)?

    init(start: OnboardingStep = .welcome, settings: SettingsModel) {
        step = start
        self.settings = settings
    }

    var isLast: Bool { step == OnboardingStep.allCases.last }

    func next() {
        guard let n = OnboardingStep(rawValue: step.rawValue + 1) else { finish(); return }
        step = n
        settings.refresh()
    }

    func back() { if let p = OnboardingStep(rawValue: step.rawValue - 1) { step = p } }

    func finish() {
        UserDefaults.standard.set(true, forKey: OnboardingWindowController.doneKey)
        onFinish?()
    }
}

@MainActor
final class OnboardingWindowController: NSWindowController {
    static let doneKey = "onboardingDone"
    static var needed: Bool { !UserDefaults.standard.bool(forKey: doneKey) }

    let model: OnboardingModel

    init(settings: SettingsModel) {
        model = OnboardingModel(settings: settings)
        let window = NSWindow(contentRect: CGRect(origin: .zero, size: OnboardingLayout.size),
                              styleMask: [.titled, .closable, .fullSizeContentView], backing: .buffered, defer: false)
        window.titlebarAppearsTransparent = true
        window.titleVisibility = .hidden
        window.isMovableByWindowBackground = true
        window.isReleasedWhenClosed = false
        // Frosted window: the desktop shows through, blurred (spec 3.8). Solid when Reduce Transparency is on.
        let host = NSHostingView(rootView: OnboardingView(model: model))
        if NSWorkspace.shared.accessibilityDisplayShouldReduceTransparency {
            window.contentView = host
        } else {
            let frost = NSVisualEffectView()
            frost.material = .sidebar
            frost.blendingMode = .behindWindow
            frost.state = .active
            host.translatesAutoresizingMaskIntoConstraints = false
            frost.addSubview(host)
            NSLayoutConstraint.activate([
                host.leadingAnchor.constraint(equalTo: frost.leadingAnchor),
                host.trailingAnchor.constraint(equalTo: frost.trailingAnchor),
                host.topAnchor.constraint(equalTo: frost.topAnchor),
                host.bottomAnchor.constraint(equalTo: frost.bottomAnchor),
            ])
            window.contentView = frost
        }
        super.init(window: window)
        model.onFinish = { [weak self] in self?.close() }
        window.center()
    }

    required init?(coder: NSCoder) { fatalError("Programmatic window") }

    func show() {
        NSApp.activate()
        window?.makeKeyAndOrderFront(nil)
    }
}

enum OnboardingLayout {
    static let size = CGSize(width: 640, height: 520)
    static let heroIcon: CGFloat = 88
    static let contentWidth: CGFloat = 480
}

struct OnboardingView: View {
    @Bindable var model: OnboardingModel
    // Poll permission state while that step is visible: TCC has no change notification.
    private let tick = Timer.publish(every: 1, on: .main, in: .common).autoconnect()

    var body: some View {
        VStack(spacing: 0) {
            Group {
                switch model.step {
                case .welcome: Welcome()
                case .permissions: PermissionsStep(settings: model.settings)
                case .model: ModelStep(settings: model.settings)
                case .executors: ExecutorStep(settings: model.settings)
                case .ready: Ready()
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .padding(.horizontal, DS.Space.xxxl)
            .padding(.top, DS.Space.xxxl + DS.Space.l)
            .transition(.asymmetric(insertion: .opacity, removal: .opacity.animation(.easeIn(duration: DS.Motion.exit))))
            .id(model.step)

            HStack(spacing: DS.Space.xs) {
                StepDots(count: OnboardingStep.allCases.count, current: model.step.rawValue)
                Spacer()
                if model.step != .welcome {
                    Button("上一步") { go { model.back() } }.buttonStyle(DSQuietButtonStyle())
                }
                if !model.isLast {
                    Button("跳过") { model.finish() }.buttonStyle(DSQuietButtonStyle())
                }
                Button(model.isLast ? "开始使用" : "继续") { go { model.next() } }
                    .buttonStyle(DSPrimaryButtonStyle())
                    .keyboardShortcut(.defaultAction)
                    .padding(.leading, DS.Space.s)
            }
            .padding(.horizontal, DS.Space.xxl)
            .padding(.vertical, DS.Space.xl)
        }
        .frame(width: OnboardingLayout.size.width, height: OnboardingLayout.size.height)
        .onReceive(tick) { _ in if model.step == .permissions { model.settings.refresh() } }
    }

    private func go(_ change: () -> Void) {
        withAnimation(.easeInOut(duration: DS.Motion.standard)) { change() }
    }
}

/// Spec 2.6 "appear": fade in, drop `appearDrop`, blur `appearBlur`→0, `gentle` spring, staggered by `order`.
/// Reduce Motion: opacity only.
private struct Appear: ViewModifier {
    let order: Int
    @State private var shown = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    func body(content: Content) -> some View {
        content
            .opacity(shown ? 1 : 0)
            .offset(y: shown || reduceMotion ? 0 : DS.Motion.appearDrop)
            .blur(radius: shown || reduceMotion ? 0 : DS.Motion.appearBlur)
            .onAppear {
                let delay = Double(order) * DS.Motion.stagger * 2
                withAnimation(.spring(response: DS.Motion.gentle.response, dampingFraction: DS.Motion.gentle.damping).delay(delay)) {
                    shown = true
                }
            }
    }
}

private extension View {
    func appear(_ order: Int) -> some View { modifier(Appear(order: order)) }
}

private struct StepDots: View {
    let count: Int, current: Int
    var body: some View {
        HStack(spacing: DS.Space.s - DS.Space.xxs) {
            ForEach(0..<count, id: \.self) { i in
                Capsule()
                    .fill(i == current ? Color.dsInk : Color.secondary.opacity(0.25))
                    .frame(width: i == current ? DS.Space.l : DS.Space.s - DS.Space.xxs, height: DS.Space.s - DS.Space.xxs)
            }
        }
        .animation(.spring(response: DS.Motion.snappy.response, dampingFraction: DS.Motion.snappy.damping), value: current)
        .accessibilityElement()
        .accessibilityLabel("第 \(current + 1) 步，共 \(count) 步")
    }
}

/// The app's own icon (welcome step only; spec 3.8: no gradient symbol tiles).
private struct AppIconImage: View {
    var body: some View {
        let image = Bundle.main.image(forResource: "AppIcon") ?? NSApp.applicationIconImage ?? NSImage()
        Image(nsImage: image)
            .resizable()
            .interpolation(.high)
            .frame(width: OnboardingLayout.heroIcon, height: OnboardingLayout.heroIcon)
            .accessibilityHidden(true)
    }
}

/// Title + subtitle shared by every step.
private struct StepHeader: View {
    let title: String, subtitle: String
    var body: some View {
        VStack(spacing: DS.Space.s) {
            Text(title).font(.dsLargeTitle)
            Text(subtitle)
                .font(.dsBody)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: OnboardingLayout.contentWidth)
        }
    }
}

/// Glass list card used by the permission and model steps.
private struct GlassList<Content: View>: View {
    @ViewBuilder let content: Content
    var body: some View {
        VStack(spacing: 0) { content }
            .padding(.horizontal, DS.Space.l)
            .padding(.vertical, DS.Space.xs)
            .frame(width: OnboardingLayout.contentWidth)
            .dsGlass(cornerRadius: DS.Radius.card)
    }
}

private struct Welcome: View {
    var body: some View {
        VStack(spacing: DS.Space.xxl) {
            VStack(spacing: DS.Space.l) {
                AppIconImage()
                StepHeader(title: "欢迎使用 Updraft",
                           subtitle: "你开口，它看屏幕、替你动手；耗时的事交给后台做完再告诉你")
            }
            .appear(0)
            VStack(alignment: .leading, spacing: DS.Space.l) {
                Feature(symbol: "waveform", title: "说一声就行", detail: "按 ⌃⌥Space 或说「小伞」唤醒，说话时可以随时打断它").appear(1)
                Feature(symbol: "eye", title: "只在需要时看屏幕", detail: "唤醒前的几秒只留在内存里，不会写到磁盘，也不会上传").appear(2)
                Feature(symbol: "cursorarrow.motionlines", title: "在后台替你动手", detail: "操作应用时不抢你的鼠标和焦点，有风险的操作先问你").appear(3)
            }
            .frame(width: OnboardingLayout.contentWidth - DS.Space.xxxl * 2, alignment: .leading)
        }
    }
}

private struct Feature: View {
    let symbol: String, title: String, detail: String
    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: DS.Space.m) {
            Image(systemName: symbol)
                .font(.system(size: 15, weight: .regular))
                .foregroundStyle(.secondary)
                .frame(width: DS.Space.xxl, alignment: .center)
            VStack(alignment: .leading, spacing: DS.Space.xxs) {
                Text(title).font(.dsHeadline)
                Text(detail).font(.dsCallout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
        }
    }
}

private struct PermissionsStep: View {
    let settings: SettingsModel
    var body: some View {
        VStack(spacing: DS.Space.xxl) {
            StepHeader(title: "授予权限", subtitle: "权限只在本机使用。授权后回到这里，会自动打勾").appear(0)
            GlassList {
                ForEach(Array(settings.permissions.enumerated()), id: \.element.name) { i, item in
                    if i > 0 { Divider().padding(.leading, DS.Space.xxl + DS.Space.m) }
                    PermissionRow(item: item).padding(.vertical, DS.Space.s)
                }
            }
            .appear(1)
        }
    }
}

private struct ModelStep: View {
    @Bindable var settings: SettingsModel
    var body: some View {
        VStack(spacing: DS.Space.l) {
            StepHeader(title: "选择对话模型", subtitle: "推荐全双工：随时能打断，声音自然。没有 Key 也可以先用 ChatGPT 订阅").appear(0)
            VStack(alignment: .leading, spacing: DS.Space.s) {
                GroupCaption("全双工（推荐）")
                GlassList { rows(settings.providerChoices.filter(\.duplex)) }
                GroupCaption("轮流对话 · 苹果本机识别和朗读，音质一般").padding(.top, DS.Space.xs)
                GlassList { rows(settings.providerChoices.filter { !$0.duplex }) }
            }
            .appear(1)
        }
    }

    @ViewBuilder
    private func rows(_ choices: [SettingsModel.ProviderChoice]) -> some View {
        ForEach(Array(choices.enumerated()), id: \.element.id) { i, choice in
            if i > 0 { Divider().padding(.leading, DS.Space.xxl + DS.Space.xs + DS.Space.m) }
            ProviderRow(choice: choice, selected: settings.provider == choice.id) { settings.provider = choice.id }
                .padding(.vertical, DS.Space.xs + DS.Space.xxs)
        }
    }
}

private struct GroupCaption: View {
    let text: String
    init(_ text: String) { self.text = text }
    var body: some View {
        Text(text).font(.dsCaption).foregroundStyle(.secondary).padding(.leading, DS.Space.l)
    }
}

/// Spec 3.8: explain the split. The conversation model talks; executors do the long work on the user's own accounts.
private struct ExecutorStep: View {
    @Bindable var settings: SettingsModel
    var body: some View {
        let installed = settings.executorChoices.filter(\.installed)
        let missing = settings.executorChoices.filter { !$0.installed }
        let hidden = max(0, installed.count - 4)
        let examples = missing.prefix(3).map(\.name).joined(separator: "、")
        let moreLine = missing.isEmpty ? "" : "还支持 \(examples) 等 \(missing.count) 种，装好后自动出现"
        let hiddenLine = hidden > 0 ? "另外 \(hidden) 个已安装的可在设置里选。" : ""
        VStack(spacing: DS.Space.l) {
            StepHeader(title: "选择后台执行器",
                       subtitle: "对话模型负责听和说；耗时的活交给执行器，它用你自己的账号和额度").appear(0)
            VStack(alignment: .leading, spacing: DS.Space.s) {
                GroupCaption("已安装 · 点选默认")
                GlassList {
                    if installed.isEmpty {
                        Text(settings.executorChoices.isEmpty ? "正在检测…" : "还没有检测到执行器，可以先跳过")
                            .font(.dsCallout).foregroundStyle(.secondary)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.vertical, DS.Space.m)
                    }
                    ForEach(Array(installed.prefix(4).enumerated()), id: \.element.id) { i, choice in
                        if i > 0 { Divider() }
                        ExecutorPick(choice: choice, selected: isDefault(choice, installed)) { settings.defaultExecutor = choice.id }
                    }
                }
                Text("执行器沿用你在它那里的权限设置；超出范围的操作会弹出确认卡片，由你决定。\(hiddenLine)\(moreLine)")
                    .font(.dsCaption).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, DS.Space.l)
                    .padding(.top, DS.Space.xs)
            }
            .frame(width: OnboardingLayout.contentWidth)
            .appear(1)
        }
    }

    private func isDefault(_ c: SettingsModel.ExecutorChoice, _ installed: [SettingsModel.ExecutorChoice]) -> Bool {
        settings.defaultExecutor.isEmpty ? c.id == installed.first?.id : settings.defaultExecutor == c.id
    }
}

private struct ExecutorPick: View {
    let choice: SettingsModel.ExecutorChoice
    let selected: Bool
    let pick: () -> Void
    var body: some View {
        Button(action: pick) {
            HStack(spacing: DS.Space.m) {
                VStack(alignment: .leading, spacing: DS.Space.xxs) {
                    Text(choice.name).font(.dsHeadline)
                    Text(choice.account).font(.dsCaption).foregroundStyle(.secondary)
                }
                Spacer(minLength: DS.Space.s)
                Image(systemName: selected ? "checkmark.circle.fill" : "circle")
                    .font(.system(size: 16))
                    .foregroundStyle(selected ? Color.dsInk : Color.secondary.opacity(0.5))
                    .contentTransition(.symbolEffect(.replace))
            }
            .contentShape(Rectangle())
            .padding(.vertical, DS.Space.s)
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

private struct Ready: View {
    var body: some View {
        VStack(spacing: DS.Space.xxl) {
            StepHeader(title: "准备好了", subtitle: "Updraft 会待在菜单栏里。随时唤醒它").appear(0)
            HStack(spacing: DS.Space.xs) {
                KeyCap("⌃"); KeyCap("⌥"); KeyCap("Space")
                Text("或者说「小伞」").font(.dsBody).foregroundStyle(.secondary).padding(.leading, DS.Space.s)
            }
            .appear(1)
            VStack(alignment: .leading, spacing: DS.Space.s) {
                Text("可以试试这样说").font(.dsCaption).foregroundStyle(.secondary)
                ForEach(["看一下我屏幕上现在是什么", "帮我在备忘录里记一下明天下午三点开会", "交给后台去做：整理下载文件夹，做完告诉我"], id: \.self) { s in
                    Text("「\(s)」").font(.dsBody)
                }
            }
            .padding(DS.Space.l)
            .frame(width: OnboardingLayout.contentWidth, alignment: .leading)
            .dsGlass(cornerRadius: DS.Radius.card)
            .appear(2)
        }
    }
}
