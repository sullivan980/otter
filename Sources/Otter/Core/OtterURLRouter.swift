import Foundation

/// 深链目标：主界面分区，或 HUD 面板（可带聚焦 pid）。
struct OtterRoute: Equatable {
    enum Target: Equatable {
        case section(String)
        case hud
    }

    var target: Target
    /// `otter://clean?preselect=high`（目前只认 high）。
    var preselect: String?
    /// `otter://hud?focus=<pid>`。
    var focusPid: Int32?

    var section: String? {
        if case .section(let value) = target { return value }
        return nil
    }
}

enum OtterURLRouter {
    static let scheme = "otter"
    static let sections = ["clean", "uninstall", "disk", "settings"]

    /// 带参路由：
    ///   · otter://clean?preselect=high → 清理分区，预勾选高置信项（仍停在预览态）；
    ///   · otter://hud?focus=<pid>     → 打开 HUD 并高亮该进程；
    ///   · otter://disk / otter://settings … 保持原来的无参分区跳转。
    static func route(for url: URL) -> OtterRoute? {
        guard url.scheme?.lowercased() == scheme else { return nil }
        let raw = (url.host ?? url.path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))).lowercased()
        guard !raw.isEmpty else { return nil }
        let components = URLComponents(url: url, resolvingAgainstBaseURL: false)
        var query: [String: String] = [:]
        for item in components?.queryItems ?? [] {
            if let value = item.value { query[item.name.lowercased()] = value }
        }
        if raw == "hud" {
            let pid = query["focus"].flatMap { Int32($0) }
            return OtterRoute(target: .hud, focusPid: pid)
        }
        guard sections.contains(raw) else { return nil }
        let preselect = query["preselect"]?.lowercased() == "high" ? "high" : nil
        return OtterRoute(target: .section(raw), preselect: preselect)
    }

    /// 兼容旧调用：只取分区名。
    static func section(for url: URL) -> String? {
        route(for: url)?.section
    }
}

/// 冷启动深链守卫：`application(_:open:)` 可能早于 `applicationDidFinishLaunching`，
/// 此时 state/窗口都还没装配。这里只暂存**一条**路由，装配完成后消费一次；
/// 重复消费是 no-op，绝不在 state 为 nil 时直接调用 UI。
struct OtterPendingRoute {
    private(set) var route: OtterRoute?
    var isEmpty: Bool { route == nil }

    mutating func store(_ route: OtterRoute) {
        self.route = route
    }

    mutating func take() -> OtterRoute? {
        defer { route = nil }
        return route
    }
}