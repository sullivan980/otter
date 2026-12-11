import AppKit
import Combine
import Foundation

// MARK: - 菜单栏表情态（P5 像素海獭的品牌延伸）
//
// 母图：Resources/icon.icns 解出的 1024px P5 像素海獭。离线派生方式：
//   1. 按「暖色（棕/奶油）+ 深色描边」掩膜掉青色背景与白色雪堆；
//   2. 裁出头部 + 双爪，按面积占比降到 36×36（@2x 画布）；
//   3. 从母图暗色连通域定位双眼与鼻头，抠成 2×2 透明洞；
//   4. 警觉在右上加 3px 感叹号；睡觉把眼睛改成 1 行横缝并加 z。
// 运行期只使用内嵌的 36×36 位图，不再读 1024 母图、不做图像处理。
// 每个状态 3 个候选的 PNG 存在 tmp/wave-f/expressions/，推荐版：
//   平静 calm-1（纯剪影）/ 警觉 alert-1（感叹号）/ 睡觉 sleep-2（闭眼 + z）。
// 硬约束：NSImage.isTemplate = true、纯黑 + alpha、18×18pt（36px@2x）。

enum MenuBarMood: String, CaseIterable, Codable {
    case calm
    case alert
    case sleep

    var title: String {
        switch self {
        case .calm: return L("平静", "Calm")
        case .alert: return L("警觉", "Alert")
        case .sleep: return L("睡觉", "Sleeping")
        }
    }

    var accessibilityDescription: String {
        switch self {
        case .calm: return L("Otter 平静", "Otter calm")
        case .alert: return L("Otter 警觉：最近有告警", "Otter alert: recent alert")
        case .sleep: return L("Otter 睡觉：采样已暂停", "Otter sleeping: sampling paused")
        }
    }
}

/// 状态机：暂停 → 睡觉；最近 6h 有告警 → 警觉；否则平静。
/// 只在事件（告警 / 暂停 / 恢复）或一次到点 Timer 上更新，不轮询。
final class MenuBarMoodController: ObservableObject {
    static let shared = MenuBarMoodController()
    static let alertWindow: TimeInterval = 6 * 3600

    @Published private(set) var mood: MenuBarMood = .calm
    private var lastAlertAt: Date?
    private var paused = false
    private var expiryTimer: Timer?

    private init(now: Date = Date()) {
        recompute(now: now)
    }

    /// 冷启动恢复：由 AppState 在装配时把哨兵日志里最近一条告警传进来。
    /// 放在这里而不是 init 里，菜单栏表情模块就不依赖 Daily/SentinelLog。
    func restoreLastAlert(_ date: Date?, now: Date = Date()) {
        lastAlertAt = date
        recompute(now: now)
    }

    func setPaused(_ paused: Bool, now: Date = Date()) {
        self.paused = paused
        recompute(now: now)
    }

    /// 告警产生时调用（阈值告警 / 哨兵告警都走这里）。
    func noteAlert(at: Date = Date()) {
        lastAlertAt = at
        recompute(now: at)
    }

    /// 自测/时间推进用：按给定时刻重算一次。
    func refresh(now: Date = Date()) {
        recompute(now: now)
    }

    /// 自测用：清掉注入状态与到点 Timer。
    func resetForTest(now: Date = Date()) {
        expiryTimer?.invalidate()
        expiryTimer = nil
        lastAlertAt = nil
        paused = false
        mood = .calm
        refresh(now: now)
    }

    private func recompute(now: Date) {
        expiryTimer?.invalidate()
        expiryTimer = nil

        let next: MenuBarMood
        if paused {
            next = .sleep
        } else if let last = lastAlertAt, now.timeIntervalSince(last) < Self.alertWindow {
            next = .alert
        } else {
            next = .calm
        }
        if mood != next { mood = next }

        // 6h 窗口到点只安排一次 Timer（事件驱动，不是轮询）。
        guard next == .alert, let last = lastAlertAt else { return }
        let remaining = max(1, Self.alertWindow - now.timeIntervalSince(last) + 0.5)
        let timer = Timer(timeInterval: remaining, repeats: false) { [weak self] _ in
            self?.refresh()
        }
        timer.tolerance = 30
        RunLoop.main.add(timer, forMode: .common)
        expiryTimer = timer
    }
}

enum MenuBarExpressionIcon {
    static let pointSize: CGFloat = 18
    static let pixelSize = 36

    private static var cache: [MenuBarMood: NSImage] = [:]

    static func image(for mood: MenuBarMood) -> NSImage? {
        if let cached = cache[mood] { return cached }
        let mask = alphaMask(for: mood)
        guard let image = makeImage(from: mask) else { return nil }
        cache[mood] = image
        return image
    }

    static func alphaMask(for mood: MenuBarMood) -> [[Bool]] {
        parse(rows(for: mood))
    }

    static func nonBlankPixels(for mood: MenuBarMood) -> Int {
        alphaMask(for: mood).reduce(0) { partial, row in
            partial + row.reduce(0) { $0 + ($1 ? 1 : 0) }
        }
    }

    /// 轻量签名（FNV-1a）给自测比较三态是否真的不同。
    static func signature(for mood: MenuBarMood) -> Int {
        var hash: UInt32 = 2_166_136_261
        for row in alphaMask(for: mood) {
            for bit in row {
                hash ^= bit ? 1 : 0
                hash = hash &* 16_777_619
            }
        }
        return Int(hash & 0x7fff_ffff)
    }

    private static func rows(for mood: MenuBarMood) -> [String] {
        switch mood {
        case .calm: return calm
        case .alert: return alert
        case .sleep: return sleep
        }
    }

    private static func parse(_ rows: [String]) -> [[Bool]] {
        guard rows.count == pixelSize else {
            return Array(repeating: Array(repeating: false, count: pixelSize), count: pixelSize)
        }
        return rows.map { row in
            let chars = Array(row)
            return (0..<pixelSize).map { index in
                index < chars.count && chars[index] == "#"
            }
        }
    }

    private static func makeImage(from mask: [[Bool]]) -> NSImage? {
        guard let rep36 = NSBitmapImageRep(bitmapDataPlanes: nil,
                                           pixelsWide: 36, pixelsHigh: 36,
                                           bitsPerSample: 8, samplesPerPixel: 4,
                                           hasAlpha: true, isPlanar: false,
                                           colorSpaceName: .deviceRGB,
                                           bytesPerRow: 0, bitsPerPixel: 0) else { return nil }
        // 直接写 bitmapData（RGBA，透明底 + 纯黑 alpha）。setColor 在无 GUI 的
        // self-test 进程里会因 colorspace 解析失败而写出全透明图，这里绕开它。
        if let data = rep36.bitmapData {
            let rowBytes = rep36.bytesPerRow
            for row in 0..<36 {
                for col in 0..<36 where mask[row][col] {
                    let index = row * rowBytes + col * 4
                    data[index] = 0
                    data[index + 1] = 0
                    data[index + 2] = 0
                    data[index + 3] = 255
                }
            }
        }

        guard let rep18 = NSBitmapImageRep(bitmapDataPlanes: nil,
                                           pixelsWide: 18, pixelsHigh: 18,
                                           bitsPerSample: 8, samplesPerPixel: 4,
                                           hasAlpha: true, isPlanar: false,
                                           colorSpaceName: .deviceRGB,
                                           bytesPerRow: 0, bitsPerPixel: 0) else { return nil }
        if let data = rep18.bitmapData {
            let rowBytes = rep18.bytesPerRow
            for row in 0..<18 {
                for col in 0..<18 {
                    var filled = 0
                    for dy in 0..<2 {
                        for dx in 0..<2 where mask[row * 2 + dy][col * 2 + dx] { filled += 1 }
                    }
                    if filled >= 2 {
                        let index = row * rowBytes + col * 4
                        data[index] = 0
                        data[index + 1] = 0
                        data[index + 2] = 0
                        data[index + 3] = 255
                    }
                }
            }
        }

        let image = NSImage(size: NSSize(width: pointSize, height: pointSize))
        image.addRepresentation(rep36)
        image.addRepresentation(rep18)
        image.isTemplate = true
        return image
    }

    // 以下矩阵由 tmp/wave-f/expressions/ 的候选生成脚本从 P5 母图派生并人工挑选。

    // calm-1
    static let calm_1: [String] = [
        "....................................",
        "....................................",
        "....................................",
        "....................................",
        "....................................",
        "....................................",
        "....................................",
        "....................................",
        "....................................",
        "....................................",
        "....................................",
        ".............#####..................",
        "...........#########................",
        ".........#############..............",
        "........###############.............",
        "......###################...........",
        "......###################...........",
        "......###################...........",
        "......####..########..###...........",
        "......####..########..###...........",
        "......#########..########...........",
        "......#########..########...........",
        "......###################...........",
        ".......##################...........",
        "......###################...........",
        "......###################...........",
        "....#######################.........",
        "....#######....#...########.........",
        "...#######...........#######........",
        "...#######...........#######........",
        "....######...........######.........",
        ".....###...............##...........",
        "....................................",
        "....................................",
        "....................................",
        "....................................",
    ]
    // alert-1
    static let alert_1: [String] = [
        ".............................###....",
        ".............................###....",
        ".............................###....",
        ".............................###....",
        ".............................###....",
        ".............................###....",
        "....................................",
        ".............................###....",
        ".............................###....",
        "....................................",
        "....................................",
        ".............#####..................",
        "...........#########................",
        ".........#############..............",
        "........###############.............",
        "......###################...........",
        "......###################...........",
        "......###################...........",
        "......####..########..###...........",
        "......####..########..###...........",
        "......#########..########...........",
        "......#########..########...........",
        "......###################...........",
        ".......##################...........",
        "......###################...........",
        "......###################...........",
        "....#######################.........",
        "....#######....#...########.........",
        "...#######...........#######........",
        "...#######...........#######........",
        "....######...........######.........",
        ".....###...............##...........",
        "....................................",
        "....................................",
        "....................................",
        "....................................",
    ]
    // sleep-2
    static let sleep_2: [String] = [
        "....................................",
        "............................#####...",
        "...............................#....",
        "..............................#.....",
        ".............................#......",
        "............................#####...",
        "....................................",
        "....................................",
        "....................................",
        "....................................",
        "....................................",
        ".............#####..................",
        "...........#########................",
        ".........#############..............",
        "........###############.............",
        "......###################...........",
        "......###################...........",
        "......###################...........",
        "......###....######....##...........",
        "......####..########..###...........",
        "......#########..########...........",
        "......#########..########...........",
        "......###################...........",
        ".......##################...........",
        "......###################...........",
        "......###################...........",
        "....#######################.........",
        "....#######....#...########.........",
        "...#######...........#######........",
        "...#######...........#######........",
        "....######...........######.........",
        ".....###...............##...........",
        "....................................",
        "....................................",
        "....................................",
        "....................................",
    ]

    private static let calm = calm_1
    private static let alert = alert_1
    private static let sleep = sleep_2
}
