import AppKit
import Combine
import SwiftUI
import UserNotifications

// MARK: - 首启权限引导
//
// 首次启动弹一次：欢迎 → 权限体检（完全磁盘访问 / 通知 / 开机自启）→ 完成。
// 不挡主功能：任何一步都可「跳过」，关闭窗口也算完成；UserDefaults 记标记。
// 权限检测只复用 FullDiskAccessProbe（与卸载页同一套），不轮询：
// 只在打开窗口、窗口重新激活、或点「再次检测」时跑。

// MARK: 纯逻辑（可自测）

enum OnboardingPermissionState: String {
    case granted
    case notGranted
    case restartNeeded
}

enum OnboardingLogic {
    static let completedKey = "otterOnboardingPermissionsDone"

    /// 与首启引导约定的深链：主候选（macOS 13+ 设置面板），失败回退旧路径。
    static let fullDiskAccessURLs = [
        "x-apple.systempreferences:com.apple.settings.PrivacySecurity.extension?Privacy_AllFiles",
        "x-apple.systempreferences:com.apple.preference.security?Privacy_AllFiles",
    ]

    /// 完全磁盘访问：读得到 TCC.db 才算已授权；未授权但用户已经去系统设置点过，
    /// 视为「需重启生效」（TCC 对运行中进程不刷新）。
    static func fdaState(status: FullDiskAccessStatus, requestedAccess: Bool) -> OnboardingPermissionState {
        switch status {
        case .granted: return .granted
        case .denied: return requestedAccess ? .restartNeeded : .notGranted
        case .unknown: return .notGranted
        }
    }

    static func notificationState(_ status: UNAuthorizationStatus) -> OnboardingPermissionState {
        switch status {
        case .authorized, .provisional, .ephemeral: return .granted
        case .denied, .notDetermined: return .notGranted
        @unknown default: return .notGranted
        }
    }

    static func loginState(_ status: LoginItem.Status) -> OnboardingPermissionState {
        status == .enabled ? .granted : .notGranted
    }

    static func statusText(_ state: OnboardingPermissionState) -> String {
        switch state {
        case .granted: return L("已开启", "On")
        case .notGranted: return L("未开启", "Off")
        case .restartNeeded: return L("需重启生效", "Restart to apply")
        }
    }

    /// 是否该弹：环境变量跳过优先；否则看 UserDefaults 标记。
    static func shouldPresent(defaults: UserDefaults, envSkip: Bool) -> Bool {
        !envSkip && !defaults.bool(forKey: completedKey)
    }

    static func markCompleted(defaults: UserDefaults) {
        defaults.set(true, forKey: completedKey)
    }

    static func reset(defaults: UserDefaults) {
        defaults.removeObject(forKey: completedKey)
    }
}

/// 文案集中放这里，自测可以断言不会漏。
enum OnboardingCopy {
    static var fullDiskAccessTitle: String { L("完全磁盘访问", "Full Disk Access") }
    static var fullDiskAccessWhy: String {
        L("必需。卸载应用、深度清理要读取其他应用的文件；没有它，这些文件会删不掉、留在原处。",
          "Required. Uninstalling apps and deep cleaning need to read other apps' files; without it they can't be removed and stay in place.")
    }
    static var fullDiskAccessSteps: String {
        L("在系统设置里：点「+」→ 在「应用程序」里选 Otter → 打开开关。",
          "In System Settings: click +, choose Otter in Applications, then turn the switch on.")
    }
    static var notificationsTitle: String { L("系统通知", "Notifications") }
    static var notificationsWhy: String {
        L("清理、卸载、告警和每日报告的结果，用横幅告诉你，不用盯着窗口。",
          "Banners for cleaning, uninstalling, alerts and the daily report — no need to watch the window.")
    }
    static var loginItemTitle: String { L("开机自启", "Launch at Login") }
    static var loginItemWhy: String {
        L("登录 Mac 后自动在菜单栏运行；不开启也可以随时手动打开。",
          "Run in the menu bar after you log in; you can also skip this and open Otter manually.")
    }
}

// MARK: - 引导模型

final class OnboardingModel: ObservableObject {
    @Published var step = 0
    @Published private(set) var fdaStatus: FullDiskAccessStatus = .unknown
    @Published private(set) var notificationStatus: UNAuthorizationStatus = .notDetermined
    @Published private(set) var loginStatus: LoginItem.Status = .notRegistered
    /// 用户点过「打开系统设置」（用于判断「刚授权但还没重启」）。
    @Published private(set) var fdaRequested = false

    private var activationObserver: NSObjectProtocol?

    init(observeActivation: Bool = true) {
        if observeActivation {
            activationObserver = NotificationCenter.default.addObserver(
                forName: NSApplication.didBecomeActiveNotification,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                self?.refresh()
            }
        }
        refresh()
    }

    deinit {
        if let observer = activationObserver {
            NotificationCenter.default.removeObserver(observer)
        }
    }

    var fdaState: OnboardingPermissionState {
        OnboardingLogic.fdaState(status: fdaStatus, requestedAccess: fdaRequested)
    }

    var notificationState: OnboardingPermissionState {
        OnboardingLogic.notificationState(notificationStatus)
    }

    var loginState: OnboardingPermissionState {
        OnboardingLogic.loginState(loginStatus)
    }

    /// 只在窗口打开 / 重新激活 / 点「再次检测」时调用。
    func refresh() {
        fdaStatus = FullDiskAccessProbe.status()
        loginStatus = LoginItem.status
        Notifications.shared.authorizationStatus { [weak self] status in
            self?.notificationStatus = status
        }
    }

    // MARK: 动作

    func openPrivacySettings() {
        fdaRequested = true
        OnboardingLogic.openURLs(OnboardingLogic.fullDiskAccessURLs)
    }

    func openNotificationSettings() {
        Notifications.shared.openSystemSettings()
    }

    func handleNotificationAction() {
        if notificationStatus == .notDetermined {
            Notifications.shared.requestAuthorization { [weak self] _ in
                self?.refresh()
            }
        } else {
            openNotificationSettings()
        }
    }

    func handleLoginItemAction() {
        switch loginStatus {
        case .enabled:
            _ = LoginItem.setEnabled(false, informUser: true)
        case .requiresApproval:
            LoginItem.openSystemSettings()
        default:
            _ = LoginItem.setEnabled(true, informUser: true)
        }
        refresh()
    }

    func restartApp() {
        OnboardingRelaunch.relaunch()
    }
}

// MARK: - 深链 / 重启

extension OnboardingLogic {
    static func openURLs(_ urls: [String]) {
        for raw in urls {
            if let url = URL(string: raw), NSWorkspace.shared.open(url) { return }
        }
    }
}

enum OnboardingRelaunch {
    /// `open -n` 起新实例，随后退出旧实例；权限重开 App 后才生效。
    static func relaunch() {
        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/usr/bin/open")
        task.arguments = ["-n", Bundle.main.bundleURL.path]
        do {
            try task.run()
        } catch {
            NSLog("[otter] 重新启动失败: %@", error.localizedDescription)
            return
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) {
            NSApp.terminate(nil)
        }
    }
}

// MARK: - 窗口控制器

final class OnboardingController: NSObject, NSWindowDelegate {
    static let shared = OnboardingController()

    private var window: NSWindow?
    private var model: OnboardingModel?

    private override init() { super.init() }

    /// 启动时是否需要弹（也会把 OTTER_NO_ONBOARD / OTTER_ONBOARD_RESET 算进来）。
    static func willShowOnLaunch() -> Bool {
        let env = ProcessInfo.processInfo.environment
        if env["OTTER_SHOW_ONBOARD"] == "1" { return true }
        if env["OTTER_NO_ONBOARD"] != nil { return false }
        return OnboardingLogic.shouldPresent(defaults: .standard, envSkip: false)
    }

    /// 启动时调用；只弹一次，OTTER_NO_ONBOARD=1 时静默跳过。
    func showIfNeeded() {
        let env = ProcessInfo.processInfo.environment
        if env["OTTER_NO_ONBOARD"] != nil { return }
        if env["OTTER_ONBOARD_RESET"] == "1" || env["OTTER_SHOW_ONBOARD"] == "1" {
            OnboardingLogic.reset(defaults: .standard)
        }
        guard OnboardingLogic.shouldPresent(defaults: .standard, envSkip: false) else { return }
        // 等菜单栏装配完成再出现，避免抢启动那一帧。
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { [weak self] in
            self?.show(force: true)
        }
    }

    /// 设置页「重新查看权限引导」或启动时使用。
    func show(force: Bool) {
        if let win = window {
            model?.refresh()
            NSApp.activate(ignoringOtherApps: true)
            win.makeKeyAndOrderFront(nil)
            return
        }
        guard force || OnboardingLogic.shouldPresent(defaults: .standard, envSkip: false) else { return }

        let model = OnboardingModel()
        let view = OnboardingView(
            model: model,
            onSkip: { [weak self] in self?.finish() },
            onFinish: { [weak self] in self?.finish() }
        )

        let win = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 640, height: 520),
                           styleMask: [.titled, .closable, .fullSizeContentView],
                           backing: .buffered,
                           defer: false)
        win.title = L("欢迎使用 Otter", "Welcome to Otter")
        win.titleVisibility = .hidden
        win.titlebarAppearsTransparent = true
        win.isMovableByWindowBackground = true
        win.isReleasedWhenClosed = false
        win.backgroundColor = .windowBackgroundColor
        win.contentView = NSHostingView(rootView: view)
        win.delegate = self
        win.center()
        window = win
        self.model = model

        NSApp.activate(ignoringOtherApps: true)
        win.makeKeyAndOrderFront(nil)
    }

    /// 跳过 / 完成 / 关闭窗口：都记为已引导，不再自动出现。
    private func finish() {
        OnboardingLogic.markCompleted(defaults: .standard)
        window?.close()
    }

    func windowWillClose(_ notification: Notification) {
        OnboardingLogic.markCompleted(defaults: .standard)
        window = nil
        model = nil
    }
}

// MARK: - 界面

struct OnboardingView: View {
    @ObservedObject var model: OnboardingModel
    var onSkip: () -> Void
    var onFinish: () -> Void

    private static let stepCount = 3

    var body: some View {
        VStack(spacing: 0) {
            header
                .padding(.horizontal, 28)
                .padding(.top, 26)
            content
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                .padding(.horizontal, 28)
                .padding(.top, 12)
            footer
        }
        .frame(width: 640, height: 520)
        .background(Color(nsColor: .windowBackgroundColor))
    }

    // MARK: 顶栏 / 底栏

    private var header: some View {
        HStack(spacing: DS.sm) {
            Image(nsImage: NSApp.applicationIconImage)
                .resizable()
                .frame(width: 30, height: 30)
            VStack(alignment: .leading, spacing: 1) {
                Text("Otter").font(.system(size: 14, weight: .semibold))
                Text(L("设置向导", "Setup"))
                    .font(.system(size: 10.5))
                    .foregroundStyle(.secondary)
            }
            Spacer()
            Text(L("第 \(model.step + 1) / \(Self.stepCount) 步",
                   "Step \(model.step + 1) of \(Self.stepCount)"))
                .font(.caption)
                .foregroundStyle(.secondary)
                .monospacedDigit()
        }
    }

    private var footer: some View {
        HStack(spacing: DS.sm) {
            HStack(spacing: 5) {
                ForEach(0..<Self.stepCount, id: \.self) { index in
                    Capsule()
                        .fill(index == model.step ? Color.accentColor : Color.primary.opacity(0.15))
                        .frame(width: index == model.step ? 16 : 6, height: 6)
                }
            }
            Spacer()
            Button(L("跳过", "Skip")) { onSkip() }
                .buttonStyle(.plain)
                .foregroundStyle(.secondary)
            if model.step > 0 {
                Button(L("上一步", "Back")) { model.step = max(0, model.step - 1) }
                    .buttonStyle(.bordered)
                    .controlSize(.regular)
            }
            if model.step < Self.stepCount - 1 {
                Button(L("继续", "Continue")) { model.step = min(Self.stepCount - 1, model.step + 1) }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.regular)
            } else {
                Button(L("完成", "Finish")) { onFinish() }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.regular)
            }
        }
        .padding(.horizontal, 28)
        .padding(.top, 12)
        .padding(.bottom, 20)
    }

    // MARK: 内容

    @ViewBuilder
    private var content: some View {
        switch model.step {
        case 0: welcomeStep
        case 1: permissionStep
        default: doneStep
        }
    }

    private var welcomeStep: some View {
        VStack(alignment: .leading, spacing: DS.lg) {
            Text(L("欢迎使用 Otter", "Welcome to Otter"))
                .font(.system(size: 23, weight: .semibold))
            Text(L("Otter 常驻菜单栏，看得到 CPU、内存和磁盘，也能清理垃圾、卸载应用。",
                   "Otter lives in the menu bar: see CPU, memory and disk, clean junk, and uninstall apps."))
                .font(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            VStack(alignment: .leading, spacing: 10) {
                bullet(icon: "menubar.rectangle",
                       title: L("菜单栏与面板", "Menu bar & panel"),
                       detail: L("点菜单栏的獭图标打开面板，常用状态一眼可见。",
                                "Click the otter icon in the menu bar to open the panel."))
                bullet(icon: "sparkles",
                       title: L("清理与卸载", "Clean & Uninstall"),
                       detail: L("磁盘垃圾移到废纸篓，卸载时连带清掉残留文件。",
                                "Move junk to the Trash, and remove app leftovers when uninstalling."))
                bullet(icon: "hand.raised",
                       title: L("只做你确认的事", "Nothing without your say-so"),
                       detail: L("所有删除都要二次确认，默认移到系统废纸篓，可随时还原。",
                                "Every removal asks first, goes to the system Trash, and can be restored."))
            }
            .padding(DS.md)
            .background(DS.surface, in: DS.shape(DS.cardRadius))
            .overlay(DS.shape(DS.cardRadius).strokeBorder(DS.stroke, lineWidth: DS.hairline))

            Text(L("下一步：花 1 分钟把权限给对，之后就能直接用。",
                   "Next: one minute to grant the right permissions."))
                .font(.caption)
                .foregroundStyle(.tertiary)
            Spacer(minLength: 0)
        }
    }

    private func bullet(icon: String, title: String, detail: String) -> some View {
        HStack(alignment: .top, spacing: DS.sm) {
            Image(systemName: icon)
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(Color.accentColor)
                .frame(width: 18)
            VStack(alignment: .leading, spacing: 1) {
                Text(title).font(.callout.weight(.medium))
                Text(detail)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 0)
        }
    }

    // MARK: 权限体检

    private var permissionStep: some View {
        VStack(alignment: .leading, spacing: DS.sm) {
            Text(L("把权限给对", "Grant permissions"))
                .font(.system(size: 23, weight: .semibold))
            Text(L("都可以在系统设置里随时改；先跳过也能用，只是部分功能受限。",
                   "You can change these anytime in System Settings; skipping still works with limits."))
                .font(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            permissionRow(
                icon: "internaldrive",
                title: OnboardingCopy.fullDiskAccessTitle,
                why: OnboardingCopy.fullDiskAccessWhy,
                note: model.fdaState == .granted ? nil : OnboardingCopy.fullDiskAccessSteps,
                state: model.fdaState,
                buttons: { fdaButtons }
            )

            permissionRow(
                icon: "bell.badge",
                title: OnboardingCopy.notificationsTitle,
                why: OnboardingCopy.notificationsWhy,
                note: nil,
                state: model.notificationState,
                buttons: { notificationButtons }
            )

            permissionRow(
                icon: "power",
                title: OnboardingCopy.loginItemTitle,
                why: OnboardingCopy.loginItemWhy,
                note: nil,
                state: model.loginState,
                buttons: { loginButtons }
            )

            HStack(spacing: DS.sm) {
                Button(L("再次检测", "Check Again")) { model.refresh() }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                Text(L("在系统设置里改完，回到这个窗口会自动刷新。",
                       "After changing settings, coming back refreshes this window."))
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
                Spacer(minLength: 0)
            }
            .padding(.top, DS.xs)
            Spacer(minLength: 0)
        }
    }

    private var fdaButtons: some View {
        HStack(spacing: DS.sm) {
            if model.fdaState == .restartNeeded {
                Button(L("重新启动 Otter", "Restart Otter")) { model.restartApp() }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
            } else if model.fdaState != .granted {
                Button(L("打开系统设置", "Open System Settings")) { model.openPrivacySettings() }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
            }
        }
    }

    private var notificationButtons: some View {
        HStack(spacing: DS.sm) {
            if model.notificationState != .granted {
                Button(model.notificationStatus == .notDetermined
                       ? L("开启通知", "Enable Notifications")
                       : L("打开通知设置", "Open Notification Settings")) {
                    model.handleNotificationAction()
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
            }
        }
    }

    private var loginButtons: some View {
        HStack(spacing: DS.sm) {
            if model.loginStatus == .requiresApproval {
                Button(L("打开系统设置", "Open System Settings")) { model.handleLoginItemAction() }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
            } else {
                Button(model.loginState == .granted
                       ? L("关闭自启", "Turn Off")
                       : L("开启自启", "Turn On")) {
                    model.handleLoginItemAction()
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
            }
        }
    }

    private func permissionRow<Buttons: View>(icon: String,
                                             title: String,
                                             why: String,
                                             note: String?,
                                             state: OnboardingPermissionState,
                                             @ViewBuilder buttons: () -> Buttons) -> some View {
        HStack(alignment: .top, spacing: DS.md) {
            Image(systemName: icon)
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(state == .granted ? Color(nsColor: .systemGreen) : Color.accentColor)
                .frame(width: 20)
                .padding(.top, 2)
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: DS.sm) {
                    Text(title).font(.callout.weight(.semibold))
                    Text(OnboardingLogic.statusText(state))
                        .font(.system(size: 10, weight: .medium))
                        .padding(.horizontal, 7)
                        .padding(.vertical, 2)
                        .background(Capsule().fill(state == .granted
                                                   ? Color(nsColor: .systemGreen).opacity(0.16)
                                                   : Color.primary.opacity(0.07)))
                        .foregroundStyle(state == .granted ? Color(nsColor: .systemGreen) : Color.secondary)
                }
                Text(why)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                if let note = note {
                    Text(note)
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if state == .restartNeeded {
                    Text(L("在系统设置里打开 Otter 的开关后，需要重新启动 Otter 才会生效。",
                           "After turning Otter on in System Settings, reopen Otter for it to take effect."))
                        .font(.caption2)
                        .foregroundStyle(Color(nsColor: .systemOrange))
                        .fixedSize(horizontal: false, vertical: true)
                }
                buttons()
                    .padding(.top, 2)
            }
            Spacer(minLength: 0)
        }
        .padding(DS.md)
        .background(DS.surface, in: DS.shape(DS.cardRadius))
        .overlay(DS.shape(DS.cardRadius).strokeBorder(DS.stroke, lineWidth: DS.hairline))
    }

    // MARK: 完成

    private var doneStep: some View {
        VStack(alignment: .leading, spacing: DS.md) {
            Image(systemName: "checkmark.seal.fill")
                .font(.system(size: 30))
                .foregroundStyle(Color(nsColor: .systemGreen))
                .padding(.top, DS.sm)
            Text(L("设置完成", "You're all set"))
                .font(.system(size: 23, weight: .semibold))
            Text(L("Otter 会留在菜单栏。点獭图标打开面板；主界面里可以清理、卸载、看磁盘。",
                   "Otter stays in the menu bar. Click the otter icon for the panel; the main window handles cleaning, uninstalling and disk."))
                .font(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            Text(L("权限随时可以在「设置 → 关于 → 重新查看权限引导」里再检查。",
                   "You can re-check permissions anytime in Settings → About → Reopen setup."))
                .font(.caption)
                .foregroundStyle(.tertiary)
            Spacer(minLength: 0)
        }
    }
}
