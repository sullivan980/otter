import AppKit
import Combine
import SwiftUI
import UserNotifications

// MARK: - 首启权限引导
//
// 首次安装弹出：欢迎 → 完全磁盘访问 → 通知 → 开机自启 → 完成。
// 非模态、可跳过，不挡主功能；升级不打扰，重装才重新引导（安装指纹）。
// 检测只在三处跑：窗口出现、窗口重新激活（从系统设置切回）、点「再检测一次」。
// 不轮询、不加常驻 timer；FDA 探针与卸载页共用 FullDiskAccessProbe。

// MARK: 纯逻辑（可自测）

enum OnboardingPermissionState: String {
    case granted
    case notGranted
    case restartNeeded
}

/// 安装指纹：路径 | 创建时间 | 版本。升级（版本变化）不打扰，同版本重装重新引导。
struct OnboardingInstallStamp: Equatable {
    let path: String
    let created: Int
    let version: String

    var raw: String { "\(path)|\(created)|\(version)" }

    static func current() -> OnboardingInstallStamp {
        let url = Bundle.main.bundleURL
        let attrs = try? FileManager.default.attributesOfItem(atPath: url.path)
        let created = (attrs?[.creationDate] as? Date)?.timeIntervalSince1970 ?? 0
        let version = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? ""
        return OnboardingInstallStamp(path: url.path, created: Int(created), version: version)
    }
}

struct OnboardingLaunchDecision {
    let show: Bool
    let resetCompleted: Bool
    let storeStamp: Bool
}

enum OnboardingGate {
    static let completedKey = "otterOnboardingPermissionsDone"
    static let installStampKey = "otterOnboardingInstallStamp"
    /// 重构前旧引导的完成标记：从旧版本升级上来的用户不再打扰。
    static let legacyCompletedKey = "otterOnboarded"

    /// 没有安装指纹时，用旧偏好/旧引导标记判断「这台机器之前装过 Otter」，
    /// 避免升级用户被当成全新安装打扰（本版本起会持续写安装指纹）。
    static func hasPriorInstall(defaults: UserDefaults = .standard) -> Bool {
        if defaults.bool(forKey: legacyCompletedKey) { return true }
        let markers = [
            "menuBarStyle", "menuBarPreset", "notificationsEnabled", "language",
            "launchAtLogin", "sampleInterval", "adaptiveSampling", "sentinelEnabled",
            "dailyReportEnabled", "alertsEnabled", "showCPU", "showMem", "showDisk",
            "sentinelCadence",
        ]
        return markers.contains { defaults.object(forKey: $0) != nil }
    }

    static func decide(stored: OnboardingInstallStamp?,
                       current: OnboardingInstallStamp,
                       completed: Bool,
                       legacyCompleted: Bool,
                       priorInstall: Bool = false,
                       envSkip: Bool) -> OnboardingLaunchDecision {
        if envSkip {
            return OnboardingLaunchDecision(show: false, resetCompleted: false, storeStamp: false)
        }
        guard let stored = stored else {
            let shouldShow = !completed && !legacyCompleted && !priorInstall
            return OnboardingLaunchDecision(show: shouldShow, resetCompleted: false, storeStamp: true)
        }
        if stored.version != current.version {
            // 升级：只更新指纹，不打扰已配置好的用户。
            return OnboardingLaunchDecision(show: false, resetCompleted: false, storeStamp: true)
        }
        if stored != current {
            // 同版本重装（路径/创建时间变了）：重置标记并重新引导。
            return OnboardingLaunchDecision(show: true, resetCompleted: true, storeStamp: true)
        }
        return OnboardingLaunchDecision(show: !completed, resetCompleted: false, storeStamp: false)
    }

    static func notificationsGranted(_ status: UNAuthorizationStatus) -> Bool {
        switch status {
        case .authorized, .provisional, .ephemeral: return true
        case .denied, .notDetermined: return false
        @unknown default: return false
        }
    }

    /// 首启检测到「完全磁盘访问 + 通知」都已授权 → 不弹（用户已配置好）。
    static func shouldAutoComplete(fdaGranted: Bool, notificationsGranted: Bool) -> Bool {
        fdaGranted && notificationsGranted
    }

    static func loadStamp(defaults: UserDefaults = .standard) -> OnboardingInstallStamp? {
        guard let raw = defaults.string(forKey: installStampKey) else { return nil }
        let parts = raw.split(separator: "|", omittingEmptySubsequences: false).map(String.init)
        guard parts.count == 3, let created = Int(parts[1]) else { return nil }
        return OnboardingInstallStamp(path: parts[0], created: created, version: parts[2])
    }

    static func saveStamp(_ stamp: OnboardingInstallStamp, defaults: UserDefaults = .standard) {
        defaults.set(stamp.raw, forKey: installStampKey)
    }

    static func markCompleted(defaults: UserDefaults = .standard) {
        defaults.set(true, forKey: completedKey)
    }

    static func reset(defaults: UserDefaults = .standard) {
        defaults.removeObject(forKey: completedKey)
        defaults.removeObject(forKey: installStampKey)
    }
}

enum OnboardingLogic {
    /// 与卸载页权限预检共用的深链常量。
    static var fullDiskAccessURLs: [String] { FullDiskAccessProbe.settingsURLs }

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
        OnboardingGate.notificationsGranted(status) ? .granted : .notGranted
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
}

/// 五步引导的文案（自测断言完整性）。
enum OnboardingCopy {
    static var fullDiskAccessTitle: String { L("完全磁盘访问", "Full Disk Access") }
    static var fullDiskAccessWhy: String {
        L("卸载应用时，其他应用的文件需要这项权限才能删掉。",
          "Uninstalling needs this permission to remove other apps' files.")
    }
    static var fullDiskAccessWithout: String {
        L("不开的话，卸载会提示删不干净，残留文件会留在原处。",
          "Without it, uninstalling reports leftovers that stay in place.")
    }
    static var fullDiskAccessSteps: String {
        L("系统设置 → 隐私与安全性 → 完全磁盘访问权限 → 点「+」→ 在「应用程序」里选 Otter → 打开开关。",
          "System Settings → Privacy & Security → Full Disk Access → click + → choose Otter in Applications → turn it on.")
    }
    static var notificationsTitle: String { L("系统通知", "Notifications") }
    static var notificationsWhy: String {
        L("清理、卸载、告警和每日报告的结果，用横幅告诉你。",
          "Banners for cleaning, uninstalling, alerts and the daily report.")
    }
    static var notificationsWithout: String {
        L("不开也能用，只是完成后没有系统提醒，需要自己回到窗口看结果。",
          "Skipping still works, but there will be no banner; check the window for results.")
    }
    static var notificationsSteps: String {
        L("点下面的按钮，在系统弹窗里选「允许」。",
          "Click the button and choose Allow in the system prompt.")
    }
    static var loginItemTitle: String { L("开机自启", "Launch at Login") }
    static var loginItemWhy: String {
        L("登录 Mac 后自动在菜单栏运行，不用每天手动打开。",
          "Runs in the menu bar after you log in, no need to open it each day.")
    }
    static var loginItemWithout: String {
        L("不开也可以，随时能从「应用程序」里手动打开 Otter。",
          "Skipping is fine; you can open Otter from Applications anytime.")
    }
    static var loginItemSteps: String {
        L("在下面打开开关即可；如果系统要求确认，会带你去「登录项」里允许 Otter。",
          "Turn on the switch below; if macOS asks, it takes you to Login Items to allow Otter.")
    }
}

// MARK: - 引导模型

final class OnboardingModel: ObservableObject {
    static let stepCount = 5

    @Published var step = 0
    /// 自启默认开启（PRD），在本步开关上可见；完成时统一应用。
    @Published var launchAtLogin = true
    @Published private(set) var fdaStatus: FullDiskAccessStatus = .unknown
    @Published private(set) var notificationStatus: UNAuthorizationStatus = .notDetermined
    @Published private(set) var loginStatus: LoginItem.Status = .notRegistered
    /// 用户点过「打开系统设置」（用于判断「刚授权但还没重启」）。
    @Published private(set) var fdaRequested = false
    @Published private(set) var loginErrorText: String?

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

    /// 只在窗口出现 / 重新激活 / 点「再检测一次」时调用。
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
        FullDiskAccessProbe.openSystemSettings()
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

    /// 完成时应用「开机自启」选择；失败不吞，窗口关闭后弹提示可重试。
    func applyLaunchAtLoginOnFinish() {
        let ok = LoginItem.setEnabled(launchAtLogin, informUser: false)
        if launchAtLogin && !ok {
            DispatchQueue.main.async { LoginItem.presentFailureAlertIfNeeded() }
        }
    }
}

// MARK: - 重启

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

    /// 启动时调用：按安装指纹决定是否弹（升级不打扰、重装再弹、已完成不弹）。
    func showIfNeeded() {
        let env = ProcessInfo.processInfo.environment
        if env["OTTER_NO_ONBOARD"] != nil { return }
        let defaults = UserDefaults.standard
        if env["OTTER_ONBOARD_RESET"] == "1" {
            OnboardingGate.reset(defaults: defaults)
        }
        if env["OTTER_SHOW_ONBOARD"] == "1" {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self] in
                self?.show(force: true)
            }
            return
        }

        let current = OnboardingInstallStamp.current()
        let decision = OnboardingGate.decide(
            stored: OnboardingGate.loadStamp(defaults: defaults),
            current: current,
            completed: defaults.bool(forKey: OnboardingGate.completedKey),
            legacyCompleted: defaults.bool(forKey: OnboardingGate.legacyCompletedKey),
            priorInstall: OnboardingGate.hasPriorInstall(defaults: defaults),
            envSkip: false
        )
        if decision.storeStamp { OnboardingGate.saveStamp(current, defaults: defaults) }
        if decision.resetCompleted { defaults.set(false, forKey: OnboardingGate.completedKey) }
        guard decision.show else { return }

        // 首启检测到 FDA + 通知都已授权 → 不弹，直接记完成。
        Notifications.shared.authorizationStatus { [weak self] status in
            let bothGranted = OnboardingGate.shouldAutoComplete(
                fdaGranted: FullDiskAccessProbe.status() == .granted,
                notificationsGranted: OnboardingGate.notificationsGranted(status)
            )
            if bothGranted {
                OnboardingGate.markCompleted(defaults: defaults)
                return
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self] in
                self?.show(force: true)
            }
        }
    }

    /// 设置页「重新查看权限引导」或首启决定后使用。
    func show(force: Bool) {
        if let win = window {
            model?.refresh()
            NSApp.activate(ignoringOtherApps: true)
            win.makeKeyAndOrderFront(nil)
            return
        }
        guard force || !UserDefaults.standard.bool(forKey: OnboardingGate.completedKey) else { return }

        let model = OnboardingModel()
        let view = OnboardingView(
            model: model,
            onSkip: { [weak self] in self?.finish() },
            onFinish: { [weak self] in
                model.applyLaunchAtLoginOnFinish()
                self?.finish()
            }
        )

        let win = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 620, height: 480),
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
        OnboardingGate.markCompleted()
        window?.close()
    }

    func windowWillClose(_ notification: Notification) {
        OnboardingGate.markCompleted()
        window = nil
        model = nil
    }
}

// MARK: - 界面

struct OnboardingView: View {
    @ObservedObject var model: OnboardingModel
    var onSkip: () -> Void
    var onFinish: () -> Void

    var body: some View {
        VStack(spacing: 0) {
            header
                .padding(.horizontal, 26)
                .padding(.top, 22)
            content
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                .padding(.horizontal, 26)
                .padding(.top, 10)
            footer
        }
        .frame(width: 620, height: 480)
        .background(Color(nsColor: .windowBackgroundColor))
    }

    // MARK: 顶栏 / 底栏

    private var header: some View {
        HStack(spacing: DS.sm) {
            Image(nsImage: NSApp.applicationIconImage)
                .resizable()
                .frame(width: 28, height: 28)
            VStack(alignment: .leading, spacing: 1) {
                Text("Otter").font(.system(size: 13.5, weight: .semibold))
                Text(L("设置向导", "Setup"))
                    .font(.system(size: 10, weight: .regular))
                    .foregroundStyle(.secondary)
            }
            Spacer()
            Text(L("第 \(model.step + 1) / \(OnboardingModel.stepCount) 步",
                   "Step \(model.step + 1) of \(OnboardingModel.stepCount)"))
                .font(.caption)
                .foregroundStyle(.secondary)
                .monospacedDigit()
        }
    }

    private var footer: some View {
        HStack(spacing: DS.sm) {
            HStack(spacing: 5) {
                ForEach(0..<OnboardingModel.stepCount, id: \.self) { index in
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
            }
            if model.step < OnboardingModel.stepCount - 1 {
                Button(L("继续", "Continue")) { model.step = min(OnboardingModel.stepCount - 1, model.step + 1) }
                    .buttonStyle(.borderedProminent)
            } else {
                Button(L("完成", "Finish")) { onFinish() }
                    .buttonStyle(.borderedProminent)
            }
        }
        .padding(.horizontal, 26)
        .padding(.top, 10)
        .padding(.bottom, 18)
    }

    // MARK: 内容

    @ViewBuilder
    private var content: some View {
        switch model.step {
        case 0: welcomeStep
        case 1: fullDiskAccessStep
        case 2: notificationStep
        case 3: loginItemStep
        default: doneStep
        }
    }

    private var welcomeStep: some View {
        VStack(alignment: .leading, spacing: DS.md) {
            Text(L("欢迎使用 Otter", "Welcome to Otter"))
                .font(.system(size: 22, weight: .semibold))
            Text(L("Otter 常驻菜单栏，看得到 CPU、内存和磁盘，也能清理垃圾、卸载应用。",
                   "Otter lives in the menu bar: CPU, memory and disk, plus cleaning and uninstalling."))
                .font(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            VStack(alignment: .leading, spacing: 8) {
                bullet("menubar.rectangle",
                       L("菜单栏与面板", "Menu bar & panel"),
                       L("点菜单栏的獭图标打开面板。", "Click the otter icon in the menu bar."))
                bullet("sparkles",
                       L("清理与卸载", "Clean & Uninstall"),
                       L("垃圾移到废纸篓，卸载时连带清掉残留文件。", "Junk goes to Trash; uninstall removes leftovers too."))
                bullet("hand.raised",
                       L("只做你确认的事", "Nothing without your say-so"),
                       L("删除前二次确认，默认移到系统废纸篓，可随时还原。", "Confirmations before removal; Trash is restorable."))
            }
            .padding(DS.md)
            .background(DS.surface, in: DS.shape(DS.cardRadius))
            .overlay(DS.shape(DS.cardRadius).strokeBorder(DS.stroke, lineWidth: DS.hairline))
            Text(L("接下来 3 步把权限给对，之后就能直接用。",
                   "Three quick steps to grant permissions."))
                .font(.caption)
                .foregroundStyle(.tertiary)
            Spacer(minLength: 0)
        }
    }

    private func bullet(_ icon: String, _ title: String, _ detail: String) -> some View {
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

    // MARK: 第 2 步：完全磁盘访问

    private var fullDiskAccessStep: some View {
        permissionLayout(
            icon: "internaldrive",
            title: OnboardingCopy.fullDiskAccessTitle,
            why: OnboardingCopy.fullDiskAccessWhy,
            without: OnboardingCopy.fullDiskAccessWithout,
            steps: OnboardingCopy.fullDiskAccessSteps,
            state: model.fdaState,
            note: model.fdaState == .restartNeeded
                ? L("在系统设置里打开 Otter 的开关后，需要重新启动 Otter 才会生效。",
                    "After turning Otter on in System Settings, reopen Otter for it to take effect.")
                : nil
        ) {
            HStack(spacing: DS.sm) {
                if model.fdaState == .restartNeeded {
                    Button(L("重新启动 Otter", "Restart Otter")) { OnboardingRelaunch.relaunch() }
                        .buttonStyle(.borderedProminent)
                    Button(L("再检测一次", "Check Again")) { model.refresh() }
                        .buttonStyle(.bordered)
                } else if model.fdaState != .granted {
                    Button(L("打开系统设置", "Open System Settings")) { model.openPrivacySettings() }
                        .buttonStyle(.borderedProminent)
                    Button(L("再检测一次", "Check Again")) { model.refresh() }
                        .buttonStyle(.bordered)
                }
            }
        }
    }

    // MARK: 第 3 步：通知

    private var notificationStep: some View {
        permissionLayout(
            icon: "bell.badge",
            title: OnboardingCopy.notificationsTitle,
            why: OnboardingCopy.notificationsWhy,
            without: OnboardingCopy.notificationsWithout,
            steps: OnboardingCopy.notificationsSteps,
            state: model.notificationState,
            note: nil
        ) {
            HStack(spacing: DS.sm) {
                if model.notificationState != .granted {
                    Button(model.notificationStatus == .notDetermined
                           ? L("开启通知", "Enable Notifications")
                           : L("打开通知设置", "Open Notification Settings")) {
                        model.handleNotificationAction()
                    }
                    .buttonStyle(.borderedProminent)
                    Button(L("再检测一次", "Check Again")) { model.refresh() }
                        .buttonStyle(.bordered)
                }
            }
        }
    }

    // MARK: 第 4 步：开机自启

    private var loginItemStep: some View {
        VStack(alignment: .leading, spacing: DS.sm) {
            Text(OnboardingCopy.loginItemTitle)
                .font(.system(size: 22, weight: .semibold))
            Text(OnboardingCopy.loginItemWhy)
                .font(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            Text(OnboardingCopy.loginItemWithout)
                .font(.caption)
                .foregroundStyle(.tertiary)
                .fixedSize(horizontal: false, vertical: true)

            HStack(spacing: DS.md) {
                Toggle(L("登录时自动启动 Otter", "Launch Otter at login"),
                       isOn: $model.launchAtLogin)
                Spacer()
                Text(OnboardingLogic.statusText(model.loginState))
                    .font(.system(size: 10, weight: .medium))
                    .padding(.horizontal, 7)
                    .padding(.vertical, 2)
                    .background(Capsule().fill(model.loginState == .granted
                                               ? Color(nsColor: .systemGreen).opacity(0.16)
                                               : Color.primary.opacity(0.07)))
                    .foregroundStyle(model.loginState == .granted ? Color(nsColor: .systemGreen) : Color.secondary)
            }
            .padding(DS.md)
            .background(DS.surface, in: DS.shape(DS.cardRadius))
            .overlay(DS.shape(DS.cardRadius).strokeBorder(DS.stroke, lineWidth: DS.hairline))

            Text(OnboardingCopy.loginItemSteps)
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            if model.loginStatus == .requiresApproval {
                HStack(spacing: DS.sm) {
                    Text(L("系统还需要你确认一次。", "macOS needs one more confirmation."))
                        .font(.caption)
                        .foregroundStyle(.tertiary)
                    Button(L("打开登录项设置", "Open Login Items")) { LoginItem.openSystemSettings() }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                }
            }
            Spacer(minLength: 0)
        }
    }

    // MARK: 第 5 步：完成

    private var doneStep: some View {
        VStack(alignment: .leading, spacing: DS.md) {
            Image(systemName: "checkmark.seal.fill")
                .font(.system(size: 30))
                .foregroundStyle(Color(nsColor: .systemGreen))
                .padding(.top, DS.sm)
            Text(L("设置完成", "You're all set"))
                .font(.system(size: 22, weight: .semibold))
            Text(L("Otter 会留在菜单栏。点獭图标打开面板；主界面里可以清理、卸载、看磁盘。",
                   "Otter stays in the menu bar. Click the otter icon; the main window handles cleaning, uninstalling and disk."))
                .font(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            Text(L("随时可在「设置 → 权限」里再看一遍。",
                   "Revisit anytime in Settings → Permissions."))
                .font(.caption)
                .foregroundStyle(.tertiary)
            Spacer(minLength: 0)
        }
    }

    // MARK: 权限步骤通用布局（为什么 / 不开怎样 / 小白步骤 / 状态 / 按钮）

    private func permissionLayout<Buttons: View>(icon: String,
                                                 title: String,
                                                 why: String,
                                                 without: String,
                                                 steps: String,
                                                 state: OnboardingPermissionState,
                                                 note: String?,
                                                 @ViewBuilder buttons: () -> Buttons) -> some View {
        VStack(alignment: .leading, spacing: DS.sm) {
            HStack(spacing: DS.sm) {
                Image(systemName: icon)
                    .font(.system(size: 18, weight: .semibold))
                    .foregroundStyle(state == .granted ? Color(nsColor: .systemGreen) : Color.accentColor)
                Text(title).font(.system(size: 22, weight: .semibold))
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
                .font(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            Text(without)
                .font(.caption)
                .foregroundStyle(.tertiary)
                .fixedSize(horizontal: false, vertical: true)

            VStack(alignment: .leading, spacing: 3) {
                Text(L("怎么做", "How"))
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                Text(steps)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(DS.md)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(DS.fill, in: DS.shape(DS.rowRadius))

            if let note = note {
                Text(note)
                    .font(.caption)
                    .foregroundStyle(Color(nsColor: .systemOrange))
                    .fixedSize(horizontal: false, vertical: true)
            }

            buttons()
            Spacer(minLength: 0)
        }
    }
}

// MARK: - 设置页「权限」卡的实时状态（打开设置页时读一次，不轮询）

final class PermissionStatusModel: ObservableObject {
    @Published private(set) var fda: FullDiskAccessStatus = .unknown
    @Published private(set) var notification: UNAuthorizationStatus = .notDetermined
    @Published private(set) var login: LoginItem.Status = .notRegistered

    func refresh() {
        fda = FullDiskAccessProbe.status()
        login = LoginItem.status
        Notifications.shared.authorizationStatus { [weak self] status in
            self?.notification = status
        }
    }
}
