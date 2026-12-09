import AppKit
import SwiftUI

final class AppDelegate: NSObject, NSApplicationDelegate {
    private var state: AppState!
    private var statusBar: StatusBarController!
    private var hud: HUDWindowController!
    private var mainWindow: MainWindowController?

    func application(_ application: NSApplication, open urls: [URL]) {
        for url in urls {
            guard let section = OtterURLRouter.section(for: url) else { continue }
            state.openMainSection?(section)
            state.openMainWindow?()
        }
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        bootstrapServices()

        // 验收自测入口：OTTER_SELFTEST=uninstall|uninstall-fixture 跑一次并退出（只读 / fixture）。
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

        state.openMainWindow = { [weak self] in self?.showMain(section: nil) }
        state.openMainSection = { [weak self] sec in self?.showMain(section: sec) }

        if Prefs.shared.launchAtLogin { LoginItem.setEnabled(true) }
        Notifications.shared.requestAuthorization()

        let env = ProcessInfo.processInfo.environment
        if env["OTTER_SHOW_HUD"] != nil {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
                self?.statusBar.showHUD()
            }
        }
        if env["OTTER_SHOW_MAIN"] != nil {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
                self?.showMain(section: env["OTTER_MAIN_SECTION"])
            }
        }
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
        showMain(section: nil)
        return false
    }
}
