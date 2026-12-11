import AppKit
import Combine
import CoreGraphics
import SwiftUI

/// HUD 面板：无边框、不激活 App、可浮在全屏 Space 之上。
final class HUDWindow: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }

    var onEscape: (() -> Void)?

    override func keyDown(with event: NSEvent) {
        if event.keyCode == 53 { // esc 收起
            onEscape?()
            return
        }
        super.keyDown(with: event)
    }
}

/// HUD 窗口控制器：固定 400×500，锚定菜单栏图标正下方。
/// 懒加载：启动时不创建 NSPanel / NSHostingView，收起时释放 contentView，保证空闲零 SwiftUI 内存占用。
final class HUDWindowController {
    private var panel: HUDWindow?
    private let state: AppState
    private var outsideMonitor: Any?
    private var localMonitor: Any?
    private weak var anchorButton: NSStatusBarButton?

    /// 固定尺寸（不随内容缩放）
    static let size = NSSize(width: 400, height: 500)

    init(state: AppState) {
        self.state = state
    }

    private func ensurePanel() -> HUDWindow {
        if let p = panel { return p }
        let p = HUDWindow(contentRect: NSRect(origin: .zero, size: Self.size),
                          styleMask: [.borderless, .nonactivatingPanel],
                          backing: .buffered,
                          defer: true)
        p.title = L("Otter 面板", "Otter Panel")
        p.isOpaque = false
        p.backgroundColor = .clear
        p.hasShadow = true
        p.level = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.statusWindow)) + 1)
        p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle, .stationary]
        p.isMovable = false
        p.isMovableByWindowBackground = false
        p.hidesOnDeactivate = false
        p.worksWhenModal = true
        p.isReleasedWhenClosed = false
        p.animationBehavior = .none
        p.onEscape = { [weak self] in self?.hide() }
        panel = p
        return p
    }

    var isVisible: Bool { panel?.isVisible ?? false }

    func toggle(relativeTo button: NSStatusBarButton?) {
        if isVisible { hide() } else { show(relativeTo: button) }
    }

    func show(relativeTo button: NSStatusBarButton?) {
        anchorButton = button
        // D6：面板打开期间才订阅热压力变化通知（事件驱动，无轮询）。
        ThermalMonitor.shared.start()
        // D7：面板打开时读一次电池健康（不常驻、不进采样循环）。
        BatteryMonitor.shared.refresh()
        // 截图/验收钩子：OTTER_HUD_SCREEN=main 时把面板固定到主显示器，
        // 避免多显示器（菜单栏在副屏）时面板出现在副屏导致截图取不到。
        let forceMain = ProcessInfo.processInfo.environment["OTTER_HUD_SCREEN"] == "main"
        let anchorScreen = forceMain ? NSScreen.screens.first : (button?.window?.screen ?? NSScreen.main)
        guard let screen = anchorScreen ?? NSScreen.main ?? NSScreen.screens.first else { return }
        let p = ensurePanel()
        // 注意：NSPanel 在 orderFront 之前就可能已经带一个默认 contentView（普通 NSView），
        // 只判断 `contentView == nil` 会让首次打开时面板空白（实测：contentView 是 0 子视图的
        // NSView，SwiftUI 树从未装上）。这里按「是否是我们的 hosting view」判断。
        if !(p.contentView is NSHostingView<HUDView>) {
            let s = state
            let host = NSHostingView(rootView: HUDView(state: s, onAction: { [weak self] section in
                self?.hide()
                DispatchQueue.main.async {
                    if let section = section {
                        s.openMainSection?(section)
                    } else {
                        s.openMainWindow?()
                    }
                }
            }))
            host.autoresizingMask = [.width, .height]
            host.frame = NSRect(origin: .zero, size: Self.size)
            p.contentView = host
        }
        position(panel: p, on: screen, anchor: button)
        p.alphaValue = 0
        p.orderFrontRegardless()
        p.makeKey()
        NSAnimationContext.runAnimationGroup({ ctx in
            ctx.duration = 0.12
            ctx.timingFunction = CAMediaTimingFunction(name: .easeOut)
            p.animator().alphaValue = 1
        }, completionHandler: nil)
        state.hudVisible = true
        installOutsideMonitor()
    }

    func hide() {
        removeMonitors()
        // 收起即退订热压力通知，空闲期零常驻。
        ThermalMonitor.shared.stop()
        state.hudVisible = false
        // 聚焦态只在本次面板会话有效，下次打开回到普通 TOP 列表。
        state.hudFocusPid = nil
        guard let p = panel, p.isVisible else {
            panel?.contentView = nil
            return
        }
        NSAnimationContext.runAnimationGroup({ ctx in
            ctx.duration = 0.10
            p.animator().alphaValue = 0
        }, completionHandler: { [weak self] in
            guard let self = self, let p = self.panel else { return }
            if self.state.hudVisible { p.alphaValue = 1; return }
            p.orderOut(nil)
            p.alphaValue = 1
            // 收起即释放 SwiftUI 视图树与 Metal/CA 缓存，空闲期零面板内存占用
            p.contentView = nil
        })
    }

    /// 锚定到菜单栏图标下方，钳制在屏幕可用区域内
    private func position(panel: HUDWindow, on screen: NSScreen, anchor: NSStatusBarButton?) {
        let size = panel.frame.size
        let visible = screen.visibleFrame

        var anchorRect = CGRect.zero
        if let btn = anchor, let win = btn.window {
            anchorRect = win.convertToScreen(btn.convert(btn.bounds, to: nil))
        }

        let menuBarVisible = screen.frame.maxY > visible.maxY + 1
        let topY = menuBarVisible ? visible.maxY : screen.frame.maxY
        let centerX = anchorRect.isEmpty ? screen.frame.midX : anchorRect.midX
        let x = min(max(centerX - size.width / 2, screen.frame.minX + 8),
                    screen.frame.maxX - size.width - 8)
        let y = topY - size.height - 6
        panel.setFrameOrigin(NSPoint(x: x, y: y))
    }

    // MARK: - 点外部收起

    private func installOutsideMonitor() {
        guard outsideMonitor == nil, localMonitor == nil else { return }

        outsideMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] _ in
            guard let self = self, let p = self.panel, p.isVisible else { return }
            let pt = NSEvent.mouseLocation
            if p.frame.contains(pt) { return }
            if let win = self.anchorButton?.window, win.frame.contains(pt) { return }
            self.hide()
        }

        localMonitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown, .keyDown]) { [weak self] event in
            guard let self = self, let p = self.panel, p.isVisible else { return event }
            if event.type == .keyDown {
                if event.keyCode == 53, p.isKeyWindow {
                    self.hide()
                    return nil
                }
                return event
            }
            if event.window === p { return event }
            if let win = self.anchorButton?.window, event.window === win { return event }
            self.hide()
            return event
        }
    }

    private func removeMonitors() {
        if let m = outsideMonitor { NSEvent.removeMonitor(m); outsideMonitor = nil }
        if let m = localMonitor { NSEvent.removeMonitor(m); localMonitor = nil }
    }
}
