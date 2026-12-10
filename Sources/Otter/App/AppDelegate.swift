import AppKit
import SwiftUI

final class AppDelegate: NSObject, NSApplicationDelegate {
    private var state: AppState!
    private var statusBar: StatusBarController!
    private var hud: HUDWindowController!
    private var mainWindow: MainWindowController?

    /// 冷启动深链：`application(_:open:)` 可能先于 `applicationDidFinishLaunching` 被调用，
    /// 此时 state 尚未装配，先把分区暂存，等 didFinishLaunching 装配完成后消费。
    private var pendingSection: String?

    func application(_ application: NSApplication, open urls: [URL]) {
        for url in urls {
            guard let section = OtterURLRouter.section(for: url) else { continue }
            guard let state = state else {
                pendingSection = section
                continue
            }
            state.openMainSection?(section)
            state.openMainWindow?()
        }
    }

    /// 消费冷启动期间暂存的深链分区（装配完成后调用）。
    private func consumePendingSectionIfNeeded() {
        guard let section = pendingSection else { return }
        pendingSection = nil
        showMain(section: section)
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

        hud = HUDWindowController(state: state)
        statusBar = StatusBarController(state: state, hud: hud)
        statusBar.install()

        writeBootLogIfRequested()

        state.openMainWindow = { [weak self] in self?.showMain(section: nil) }
        state.openMainSection = { [weak self] sec in self?.showMain(section: sec) }

        // 冷启动深链：装配完成后补开主窗口。
        consumePendingSectionIfNeeded()

        if Prefs.shared.launchAtLogin { LoginItem.setEnabled(true) }
        Notifications.shared.requestAuthorization()

        let env = ProcessInfo.processInfo.environment
        if env["OTTER_SHOW_HUD"] != nil {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
                self?.statusBar.showHUD()
                // 截图/验收钩子：把 HUD 提到最前，避免其它应用窗口盖住面板导致截图取不到内容。
                if env["OTTER_HUD_SCREEN"] == "main" { NSApp.activate(ignoringOtherApps: true) }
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
