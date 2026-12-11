import AppKit
import SwiftUI

// MARK: - 主界面分区（清理 / 卸载 / 磁盘 / 设置）

enum MainSection: String, CaseIterable, Identifiable {
    case clean, uninstall, disk, settings
    var id: String { rawValue }
    var title: String {
        switch self {
        case .clean: return L("清理", "Clean")
        case .uninstall: return L("卸载", "Uninstall")
        case .disk: return L("磁盘", "Disk")
        case .settings: return L("设置", "Settings")
        }
    }
    var icon: String {
        switch self {
        case .clean: return "sparkles"
        case .uninstall: return "trash"
        case .disk: return "internaldrive"
        case .settings: return "gearshape"
        }
    }
}

// MARK: - 主窗口（按需创建，关闭即释放全部 ViewModel 与扫描缓存）
//
// 外观交给系统：全尺寸内容 + 透明标题栏，侧栏用系统 sidebar 材质，
// 圆角/描边/深浅色全部由 macOS 自己处理（不再自绘窗口蒙版）。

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

        // 透明窗口下系统只裁标题栏一侧的圆角；这里把内容整体裁到窗口圆角，
        // 四角与系统窗口一致（半径 12pt），不额外铺任何背景材质。
        let radius: CGFloat = 12
        let container = NSView()
        container.wantsLayer = true
        container.layer?.cornerRadius = radius
        container.layer?.masksToBounds = true
        container.layer?.backgroundColor = NSColor.clear.cgColor

        let host = NSHostingView(rootView: MainRootView(state: state))
        host.autoresizingMask = [.width, .height]
        host.frame = container.bounds
        host.layer?.backgroundColor = NSColor.clear.cgColor
        container.addSubview(host)

        win.contentView = container
        win.setFrameAutosaveName("OtterMainWindow")
        // 截图/验收钩子：忽略上次保存的窗口位置，回到当前屏幕中央。
        if ProcessInfo.processInfo.environment["OTTER_WINDOW_CENTER"] == "1" {
            win.center()
        }
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func select(section: String) {
        if let s = MainSection(rawValue: section) { state.selectedSection = s.rawValue }
    }

    func windowWillClose(_ notification: Notification) {
        window?.contentView = nil
        onClose?()
        // 关窗后把 malloc 空闲页归还系统：SwiftUI/AppKit 的一次性窗口缓存与图标解码会留下
        // 已释放但仍驻留的空闲页（实测 vmmap 23.4MB→21.9MB），不调用这个 API 会长期停在高位。
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) {
            malloc_zone_pressure_relief(nil, 0)
        }
    }
}