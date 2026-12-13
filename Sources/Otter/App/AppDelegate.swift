import AppKit
import SwiftUI

final class AppDelegate: NSObject, NSApplicationDelegate {
    private var state: AppState!
    private var statusBar: StatusBarController!
    private var hud: HUDWindowController!
    private var mainWindow: MainWindowController?

    /// 冷启动深链：`application(_:open:)` 可能先于 `applicationDidFinishLaunching` 被调用，
    /// 此时 state 尚未装配，先把**一条**路由暂存，等装配完成后消费一次。
    /// 守卫本身有自测断言（OtterPendingRoute），避免 reintroduce 冷启动崩溃。
    private var pendingRoute = OtterPendingRoute()

    func application(_ application: NSApplication, open urls: [URL]) {
        for url in urls {
            guard let route = OtterURLRouter.route(for: url) else { continue }
            guard let state = state else {
                pendingRoute.store(route)
                continue
            }
            state.handleRoute(route)
        }
    }

    /// 消费冷启动期间暂存的深链（装配完成后调用；重复消费是 no-op）。
    private func consumePendingRouteIfNeeded() {
        guard let route = pendingRoute.take() else { return }
        state?.handleRoute(route)
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        bootstrapServices()

        // 验收自测入口：OTTER_SELFTEST=metrics|clean|menubar|disk-fixture|disk-scan|uninstall|uninstall-fixture|orphans-fixture|alerts 跑一次并退出（只读 / fixture / 纯逻辑）。
        if let mode = ProcessInfo.processInfo.environment["OTTER_SELFTEST"] {
            runSelfTest(mode: mode)
        }

        // 验收辅助：OTTER_APPEARANCE=light|dark 固定外观，便于深/浅两套视觉自检。
        if let forced = ProcessInfo.processInfo.environment["OTTER_APPEARANCE"] {
            NSApp.appearance = NSAppearance(named: forced.lowercased() == "dark" ? .darkAqua : .aqua)
        }

        state = AppState()
        state.sampler = RealMetricsSampler()
        state.start()

        // 截图/验收钩子：启动后直接进入「暂停采集」态，便于抓菜单栏睡觉表情。
        if ProcessInfo.processInfo.environment["OTTER_START_PAUSED"] == "1" {
            state.setPaused(true)
        }

        hud = HUDWindowController(state: state)
        statusBar = StatusBarController(state: state, hud: hud)
        statusBar.install()

        // 首启权限引导：只在第一次启动出现；引导里会引导用户开通知，
        // 所以首次启动不静默弹通知授权，避免和引导窗口抢系统弹窗。
        if !OnboardingController.willShowOnLaunch() {
            Notifications.shared.requestAuthorization()
        }
        OnboardingController.shared.showIfNeeded()

        writeBootLogIfRequested()

        state.openMainWindow = { [weak self] in self?.showMain(section: nil) }
        state.openMainSection = { [weak self] sec in self?.showMain(section: sec) }
        state.openHUD = { [weak self] pid in
            guard let self = self else { return }
            self.state.hudFocusPid = pid
            self.statusBar.showHUD()
        }

        // 冷启动深链：装配完成后补开主窗口 / HUD（带参也不会提前碰未装配的 state）。
        consumePendingRouteIfNeeded()

        if Prefs.shared.launchAtLogin { LoginItem.setEnabled(true) }

        let env = ProcessInfo.processInfo.environment
        if env["OTTER_SHOW_HUD"] != nil {
            // 截图/验收钩子：OTTER_HUD_FOCUS=<pid> 直接打开「聚焦进程」态。
            if let raw = env["OTTER_HUD_FOCUS"], let pid = Int32(raw) {
                state.hudFocusPid = pid
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
                self?.statusBar.showHUD()
                // 截图/验收钩子：把 HUD 提到最前，避免其它应用窗口盖住面板导致截图取不到内容。
                if env["OTTER_HUD_SCREEN"] == "main" { NSApp.activate(ignoringOtherApps: true) }
            }
            // 截图钩子：等采样出 TOP 进程后聚焦第一名，抓「高亮进程行」。
            if env["OTTER_HUD_FOCUS_TOP"] == "1" {
                DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) { [weak self] in
                    guard let self = self, let pid = self.state.metrics.topProcesses.first?.id else { return }
                    self.state.hudFocusPid = pid
                }
            }
        }
        if env["OTTER_SHOW_MAIN"] != nil {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
                self?.showMain(section: env["OTTER_MAIN_SECTION"])
            }
        }
    }

    /// NF-06 打点：启动到菜单栏装配完成的耗时（ms）。仅 OTTER_BOOT_LOG 设置时写文件。
    private func writeBootLogIfRequested() {
        let path = ProcessInfo.processInfo.environment["OTTER_BOOT_LOG"] ?? ""
        guard !path.isEmpty else { return }
        let ms = Int(Date().timeIntervalSince(otterLaunchDate) * 1000)
        try? "{\"boot_ms\":\(ms)}\n".write(toFile: path, atomically: true, encoding: .utf8)
    }

    private func showMain(section: String?) {
        if mainWindow == nil {
            let win = MainWindowController(state: state)
            win.onClose = { [weak self] in self?.mainWindow = nil }
            mainWindow = win
        }
        mainWindow?.showWindow(nil)
        if let s = section { mainWindow?.select(section: s) }
        NSApp.activate(ignoringOtherApps: true)
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        guard state != nil else { return false }
        showMain(section: nil)
        return false
    }
}
