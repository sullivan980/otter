import AppKit
import SwiftUI

// MARK: - 主界面分区（收敛为 3 个按需核心分区）

enum MainSection: String, CaseIterable, Identifiable {
    case clean, disk, settings
    var id: String { rawValue }
    var title: String {
        switch self {
        case .clean: return L("清理", "Clean")
        case .disk: return L("磁盘", "Disk")
        case .settings: return L("设置", "Settings")
        }
    }
    var icon: String {
        switch self {
        case .clean: return "sparkles"
        case .disk: return "internaldrive"
        case .settings: return "gearshape"
        }
    }
}

// MARK: - 主窗口（按需创建，关闭即释放全部 ViewModel 与扫描缓存）

final class MainWindowController: NSWindowController, NSWindowDelegate {
    private let state: AppState
    var onClose: (() -> Void)?

    init(state: AppState) {
        self.state = state
        let win = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 920, height: 640),
                           styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
                           backing: .buffered,
                           defer: true)
        win.title = "Otter"
        win.titleVisibility = .hidden
        win.titlebarAppearsTransparent = true
        win.isMovableByWindowBackground = true
        win.minSize = NSSize(width: 780, height: 520)
        win.isOpaque = false
        win.backgroundColor = .clear
        win.hasShadow = true
        win.center()
        win.isReleasedWhenClosed = false
        super.init(window: win)
        win.delegate = self

        let radius: CGFloat = 18
        let effect = NSVisualEffectView()
        effect.material = .underWindowBackground
        effect.blendingMode = .behindWindow
        effect.state = .active
        effect.maskImage = Self.roundedMask(radius: radius)

        let container = NSView()
        container.wantsLayer = true
        container.layer?.cornerRadius = radius
        container.layer?.masksToBounds = true
        effect.autoresizingMask = [.width, .height]
        effect.frame = container.bounds
        container.addSubview(effect)

        let host = NSHostingView(rootView: MainRootView(state: state))
        host.autoresizingMask = [.width, .height]
        host.frame = container.bounds
        host.layer?.backgroundColor = NSColor.clear.cgColor
        container.addSubview(host)

        win.contentView = container
        win.setFrameAutosaveName("OtterMainWindow")
    }

    private static func roundedMask(radius: CGFloat) -> NSImage {
        let edge = radius * 2 + 1
        let img = NSImage(size: NSSize(width: edge, height: edge), flipped: false) { rect in
            NSColor.black.setFill()
            NSBezierPath(roundedRect: rect, xRadius: radius, yRadius: radius).fill()
            return true
        }
        img.capInsets = NSEdgeInsets(top: radius, left: radius, bottom: radius, right: radius)
        img.resizingMode = .stretch
        return img
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func select(section: String) {
        if let s = MainSection(rawValue: section) { state.selectedSection = s.rawValue }
    }

    func windowWillClose(_ notification: Notification) {
        window?.contentView = nil
        onClose?()
    }
}
