import AppKit
import DesignSystem
import SwiftUI

/// First-launch guide (spec §3.8): welcome → permissions → model → ready. Skippable at any point; everything here is
/// also in Settings.
enum OnboardingStep: Int, CaseIterable {
    case welcome, permissions, model, ready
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
        window.contentView = NSHostingView(rootView: OnboardingView(model: model))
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
    static let heroIcon: CGFloat = 64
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
                case .ready: Ready()
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .padding(.horizontal, DS.Space.xxxl)
            .padding(.top, DS.Space.xxxl + DS.Space.s)
            .transition(.opacity)
            .id(model.step)

            Divider()
            HStack(spacing: DS.Space.m) {
                StepDots(count: OnboardingStep.allCases.count, current: model.step.rawValue)
                Spacer()
                if model.step != .welcome {
                    Button("上一步") { withAnimation(.easeInOut(duration: DS.Motion.standard)) { model.back() } }
                        .buttonStyle(.plain)
                        .foregroundStyle(.secondary)
                }
                if !model.isLast {
                    Button("跳过") { model.finish() }
                        .buttonStyle(.plain)
                        .foregroundStyle(.secondary)
                }
                Button(model.isLast ? "开始使用" : "继续") {
                    withAnimation(.easeInOut(duration: DS.Motion.standard)) { model.next() }
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.large)
                .keyboardShortcut(.defaultAction)
            }
            .padding(.horizontal, DS.Space.xxl)
            .padding(.vertical, DS.Space.l)
        }
        .frame(width: OnboardingLayout.size.width, height: OnboardingLayout.size.height)
        .onReceive(tick) { _ in if model.step == .permissions { model.settings.refresh() } }
    }
}

private struct StepDots: View {
    let count: Int, current: Int
    var body: some View {
        HStack(spacing: DS.Space.s) {
            ForEach(0..<count, id: \.self) { i in
                Capsule()
                    .fill(i == current ? Color.accentColor : Color.secondary.opacity(0.3))
                    .frame(width: i == current ? DS.Space.l : DS.Space.s - DS.Space.xxs, height: DS.Space.s - DS.Space.xxs)
            }
        }
        .animation(DS.Motion.swiftUISpring, value: current)
        .accessibilityElement()
        .accessibilityLabel("第 \(current + 1) 步，共 \(count) 步")
    }
}

/// Large symbol + title + subtitle header shared by every step.
private struct StepHeader: View {
    let symbol: String, title: String, subtitle: String
    var body: some View {
        VStack(spacing: DS.Space.m) {
            Image(systemName: symbol)
                .font(.system(size: OnboardingLayout.heroIcon * 0.62, weight: .medium))
                .foregroundStyle(.white)
                .frame(width: OnboardingLayout.heroIcon, height: OnboardingLayout.heroIcon)
                .background(
                    RoundedRectangle(cornerRadius: DS.Radius.window, style: .continuous)
                        .fill(LinearGradient(colors: [Color.dsBrand, Color.dsBrand.opacity(0.72)], startPoint: .top, endPoint: .bottom))
                )
                .shadow(color: Color.dsBrand.opacity(0.35), radius: DS.Space.s, y: DS.Space.xs)
            Text(title).font(.dsLargeTitle)
            Text(subtitle)
                .font(.dsBody)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: OnboardingLayout.contentWidth)
        }
    }
}

private struct Welcome: View {
    var body: some View {
        VStack(spacing: DS.Space.xxl) {
            StepHeader(symbol: "wind", title: "欢迎使用 Updraft",
                       subtitle: "你开口，它看屏幕、替你动手；耗时的事交给后台做完再告诉你")
            VStack(alignment: .leading, spacing: DS.Space.l) {
                Feature(symbol: "waveform", title: "说一声就行", detail: "按 ⌃⌥Space 或说「小伞」唤醒，说话时可以随时打断它")
                Feature(symbol: "eye", title: "只在需要时看屏幕", detail: "唤醒前的几秒只留在内存里，不会写到磁盘，也不会上传")
                Feature(symbol: "cursorarrow.motionlines", title: "在后台替你动手", detail: "操作应用时不抢你的鼠标和焦点，有风险的操作先问你")
            }
            .frame(width: OnboardingLayout.contentWidth, alignment: .leading)
        }
    }
}

private struct Feature: View {
    let symbol: String, title: String, detail: String
    var body: some View {
        HStack(alignment: .top, spacing: DS.Space.m) {
            Image(systemName: symbol)
                .font(.system(size: 18, weight: .medium))
                .foregroundStyle(Color.dsBrand)
                .frame(width: DS.Space.xxl + DS.Space.xs, height: DS.Space.xxl)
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
            StepHeader(symbol: "lock.shield", title: "授予权限",
                       subtitle: "权限只在本机使用。授权后回到这里，会自动打勾")
            VStack(spacing: 0) {
                ForEach(Array(settings.permissions.enumerated()), id: \.element.name) { i, item in
                    if i > 0 { Divider().padding(.leading, DS.Space.xxl + DS.Space.m) }
                    PermissionRow(item: item).padding(.vertical, DS.Space.s)
                }
            }
            .padding(.horizontal, DS.Space.l)
            .padding(.vertical, DS.Space.xs)
            .background(RoundedRectangle(cornerRadius: DS.Radius.card, style: .continuous).fill(.background.secondary))
            .overlay(RoundedRectangle(cornerRadius: DS.Radius.card, style: .continuous).strokeBorder(.separator))
            .frame(width: OnboardingLayout.contentWidth)
        }
    }
}

private struct ModelStep: View {
    @Bindable var settings: SettingsModel
    var body: some View {
        VStack(spacing: DS.Space.xxl) {
            StepHeader(symbol: "cpu", title: "选择模型",
                       subtitle: "登录了 ChatGPT 桌面版就能直接用订阅，以后可以在设置里更换")
            VStack(spacing: 0) {
                ForEach(Array(settings.providerChoices.enumerated()), id: \.element.id) { i, choice in
                    if i > 0 { Divider().padding(.leading, DS.Space.xxl + DS.Space.xs + DS.Space.m) }
                    ProviderRow(choice: choice, selected: settings.provider == choice.id) { settings.provider = choice.id }
                        .padding(.vertical, DS.Space.s)
                }
            }
            .padding(.horizontal, DS.Space.l)
            .padding(.vertical, DS.Space.xs)
            .background(RoundedRectangle(cornerRadius: DS.Radius.card, style: .continuous).fill(.background.secondary))
            .overlay(RoundedRectangle(cornerRadius: DS.Radius.card, style: .continuous).strokeBorder(.separator))
            .frame(width: OnboardingLayout.contentWidth)
        }
    }
}

private struct Ready: View {
    var body: some View {
        VStack(spacing: DS.Space.xxl) {
            StepHeader(symbol: "checkmark", title: "准备好了", subtitle: "Updraft 会待在菜单栏里。随时唤醒它")
            HStack(spacing: DS.Space.xs) {
                KeyCap("⌃"); KeyCap("⌥"); KeyCap("Space")
                Text("或者说「小伞」").font(.dsBody).foregroundStyle(.secondary).padding(.leading, DS.Space.s)
            }
            VStack(alignment: .leading, spacing: DS.Space.s) {
                Text("可以试试这样说").font(.dsCaption).foregroundStyle(.secondary)
                ForEach(["看一下我屏幕上现在是什么", "帮我在备忘录里记一下明天下午三点开会", "交给后台去做：整理下载文件夹，做完告诉我"], id: \.self) { s in
                    Text("「\(s)」").font(.dsBody)
                }
            }
            .padding(DS.Space.l)
            .frame(width: OnboardingLayout.contentWidth, alignment: .leading)
            .background(RoundedRectangle(cornerRadius: DS.Radius.card, style: .continuous).fill(.background.secondary))
            .overlay(RoundedRectangle(cornerRadius: DS.Radius.card, style: .continuous).strokeBorder(.separator))
        }
    }
}
