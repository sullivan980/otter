import AppKit
import SwiftUI

/// 轻监控面板（400×500）：仅在打开期间挂载并高频采样，收起即释放。
/// 外观全部走系统材质与语义色：popover 材质打底、内容面卡片化、深浅色自动适配。
struct HUDView: View {
    @ObservedObject var state: AppState
    /// 注意：这里不把 ShellState 作为 @ObservedObject。趋势历史每次采样都会 @Published，
    /// 与 state.metrics 同一 tick 触发一次重复的 body 求值；直接读单例（body 内读取）即可，
    /// 因为 metrics 更新本身已经会让面板重绘。省掉一次每秒的无效重绘。
    private let shell = ShellState.shared
    /// 热压力：事件驱动（打开面板时订阅），nominal 不展示。
    @ObservedObject private var thermal = ThermalMonitor.shared
    /// 电池健康：只在面板打开时读一次（BatteryMonitor.refresh），不进采样循环。
    @ObservedObject private var battery = BatteryMonitor.shared

    private var m: SystemMetrics { state.metrics }

    var onAction: ((String?) -> Void)? = nil

    var body: some View {
        VStack(spacing: DS.sm) {
            header

            VStack(spacing: DS.sm) {
                cpuCard
                memoryCard
                diskAndNetRow
                processesCard
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)

            actions
        }
        .padding(.horizontal, DS.lg)
        .padding(.vertical, DS.md)
        .frame(width: 400, height: 500)
        .background(panelBackground)
        .clipShape(DS.shape(DS.cardRadius))
        .overlay(DS.shape(DS.cardRadius).strokeBorder(DS.stroke, lineWidth: DS.hairline))
    }

    // MARK: - 背景 & 顶栏

    private var panelBackground: some View {
        ZStack {
            MaterialBackdrop(material: .popover, blending: .behindWindow)
            // 轻微压暗/提亮，保证卡片与文字在任何壁纸下都可读
            Color(nsColor: .windowBackgroundColor).opacity(0.22)
        }
    }

    private var header: some View {
        HStack(spacing: DS.sm) {
            Image(systemName: "water.waves")
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(.secondary)
            Text(L("系统状态", "System Status"))
                .font(.system(size: 13, weight: .semibold))
            HStack(spacing: 5) {
                HUDDot(on: !state.isPaused && m.isReady)
                Text(state.isPaused ? L("已暂停", "Paused") : (m.isReady ? L("实时", "Live") : L("读取中…", "Loading…")))
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
            .padding(.horizontal, 7)
            .padding(.vertical, 2)
            .background(DS.fill, in: Capsule())
            // 热压力：只在非 nominal 时出现（短文案 + 语义色，完整说明在 tooltip）。
            if let severity = thermal.severity {
                HStack(spacing: 3) {
                    Image(systemName: "thermometer.sun.fill")
                        .font(.system(size: 8.5, weight: .semibold))
                    Text(severity.shortLabel)
                        .font(.system(size: 10, weight: .medium))
                }
                .foregroundStyle(severityTint(severity))
                .padding(.horizontal, 6)
                .padding(.vertical, 2)
                .background(severityTint(severity).opacity(0.14), in: Capsule())
                .help(severity.label + L("：系统热压力等级（轻度 / 偏高 / 临界）",
                                         ": system thermal pressure (fair / high / critical)"))
            }
            Spacer(minLength: DS.xs)
            // 电池健康：在标题栏一行内展示，避免额外占一行把底栏顶出面板。
            batteryHeaderChip
            if battery.info == nil, m.uptime > 0 {
                Text(Fmt.uptime(m.uptime))
                    .font(.caption2)
                    .monospacedDigit()
                    .foregroundStyle(.tertiary)
            }
        }
        .frame(height: 24)
    }

    // MARK: - CPU

    private var cpuCard: some View {
        HUDCard {
            VStack(alignment: .leading, spacing: DS.sm) {
                HStack(alignment: .firstTextBaseline, spacing: DS.sm) {
                    Text("CPU").font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                    if m.coreCount > 0 {
                        Text("\(m.coreCount) " + L("核", "cores"))
                            .font(.caption2)
                            .foregroundStyle(.tertiary)
                    }
                    Spacer()
                    MetricValue(text: m.isReady ? Fmt.percent(m.cpuPercent) : "--",
                             size: 20, tint: loadColor(m.cpuPercent))
                }
                HUDSparkline(values: shell.historyValues(.cpu, count: 30).map { min(max($0 / 100, 0), 1) },
                             tint: Color.accentColor)
                    .frame(height: 32)
                if !m.cpuCores.isEmpty {
                    HStack(alignment: .bottom, spacing: 3) {
                        ForEach(Array(m.cpuCores.prefix(16).enumerated()), id: \.offset) { _, load in
                            ZStack(alignment: .bottom) {
                                Capsule().fill(DS.track)
                                Capsule()
                                    .fill(Color.accentColor.opacity(0.9))
                                    .frame(height: max(2, 14 * CGFloat(min(max(load, 0), 100) / 100)))
                            }
                            .frame(width: 6, height: 14)
                        }
                        Spacer(minLength: 0)
                    }
                }
            }
        }
    }

    // MARK: - 内存

    private var memoryCard: some View {
        HUDCard {
            VStack(alignment: .leading, spacing: 6) {
                HStack(alignment: .firstTextBaseline, spacing: DS.sm) {
                    Text(L("内存", "Memory")).font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                    if m.memTotalBytes > 0 {
                        Text("\(Fmt.bytes(Double(m.memUsedBytes))) / \(Fmt.bytes(Double(m.memTotalBytes)))")
                            .font(.caption2)
                            .monospacedDigit()
                            .foregroundStyle(.tertiary)
                    }
                    Spacer()
                    MetricValue(text: m.isReady ? Fmt.percent(m.memUsedPercent) : "--",
                             size: 20, tint: loadColor(m.memUsedPercent))
                }
                HUDSparkline(values: shell.historyValues(.mem, count: 30).map { min(max($0 / 100, 0), 1) },
                             tint: Color(nsColor: .systemBlue))
                    .frame(height: 28)
            }
        }
    }

    // MARK: - 磁盘 + 网络

    private var diskAndNetRow: some View {
        HStack(spacing: DS.sm) {
            HUDCard {
                VStack(alignment: .leading, spacing: 6) {
                    HStack(alignment: .firstTextBaseline) {
                        Text(L("磁盘", "Disk")).font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                        Spacer()
                        MetricValue(text: m.isReady ? Fmt.percent(m.diskUsedPercent) : "--",
                                 size: 13,
                                 tint: m.diskUsedPercent >= 85 ? Color(nsColor: .systemRed) : .primary)
                    }
                    HUDBar(fraction: m.diskUsedPercent / 100,
                           tint: m.diskUsedPercent >= 85 ? Color(nsColor: .systemRed) : Color.accentColor)
                    if m.diskTotalBytes > 0 {
                        let free = max(0, m.diskTotalBytes - m.diskUsedBytes)
                        Text(L("可用", "Free") + " " + Fmt.bytes(Double(free)))
                            .font(.system(size: 9.5, design: .monospaced))
                            .foregroundStyle(.tertiary)
                    }
                }
            }

            HUDCard {
                VStack(alignment: .leading, spacing: 6) {
                    Text(L("网络", "Network")).font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                    netRow(icon: "arrow.down", value: Fmt.rate(m.downBytesPerSec))
                    netRow(icon: "arrow.up", value: Fmt.rate(m.upBytesPerSec))
                }
            }
        }
    }

    private func netRow(icon: String, value: String) -> some View {
        HStack(spacing: DS.xs) {
            Image(systemName: icon)
                .font(.system(size: 8.5, weight: .bold))
                .foregroundStyle(.secondary)
                .frame(width: 10)
            MetricValue(text: value, size: 12)
            Spacer(minLength: 0)
        }
    }

    // MARK: - 电池 / 热压力（都塞进标题栏，不另占一行）

    /// 电池健康：图标 + 循环次数 + 最大容量（状态用图标与 tooltip 表达）。
    @ViewBuilder
    private var batteryHeaderChip: some View {
        if let info = battery.info {
            HStack(spacing: 3) {
                Image(systemName: batteryIcon(info))
                    .font(.system(size: 9, weight: .semibold))
                Text(batteryShortText(info))
                    .font(.system(size: 10, weight: .medium))
                    .monospacedDigit()
                    .lineLimit(1)
                    .minimumScaleFactor(0.85)
            }
            .foregroundStyle(.secondary)
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(DS.fill, in: Capsule())
            .help(batteryHelp(info))
        }
    }

    private func batteryIcon(_ info: BatteryInfo) -> String {
        if info.isCharging { return "battery.100.bolt" }
        if info.isPluggedIn { return "powerplug" }
        return "battery.75"
    }

    /// 标题栏空间有限：只放「循环 · 容量」，温度与充电状态放 tooltip。
    private func batteryShortText(_ info: BatteryInfo) -> String {
        var parts: [String] = [L("\(info.cycleCount) 循环", "\(info.cycleCount) cyc")]
        if let percent = info.maxCapacityPercent {
            parts.append("\(Int(percent.rounded()))%")
        }
        if info.isCharging {
            parts.append(L("充电中", "Charging"))
        }
        return parts.joined(separator: " · ")
    }

    /// tooltip：循环次数 / 最大容量 / 温度 / 充电状态（按需读取一次）。
    private func batteryHelp(_ info: BatteryInfo) -> String {
        var parts: [String] = [L("电池健康", "Battery health"),
                               L("循环 \(info.cycleCount) 次", "\(info.cycleCount) cycles")]
        if let percent = info.maxCapacityPercent {
            parts.append(L("最大容量 \(Int(percent.rounded()))%", "max capacity \(Int(percent.rounded()))%"))
        }
        if let temperature = info.temperatureCelsius {
            parts.append(String(format: "%.1f℃", temperature))
        }
        if info.isCharging {
            parts.append(L("充电中", "charging"))
        } else if info.isPluggedIn {
            parts.append(L("已接电源", "plugged in"))
        } else {
            parts.append(L("使用电池", "on battery"))
        }
        return parts.joined(separator: " · ")
    }

    private func severityTint(_ severity: ThermalMonitor.Severity) -> Color {
        severity.isCritical ? Color(nsColor: .systemRed) : Color(nsColor: .systemOrange)
    }

    // MARK: - TOP 进程

    private var processesCard: some View {
        HUDCard {
            VStack(alignment: .leading, spacing: 2) {
                HStack {
                    Text(L("TOP 进程", "Top Processes"))
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                    if let focus = state.hudFocusPid {
                        Text(L("聚焦 PID \(focus)", "Focus PID \(focus)"))
                            .font(.system(size: 9, weight: .semibold))
                            .foregroundStyle(Color.accentColor)
                            .padding(.horizontal, 5)
                            .padding(.vertical, 1)
                            .background(Color.accentColor.opacity(0.14), in: Capsule())
                    }
                    Spacer()
                    Text(L("右键可退出", "Right-click to quit"))
                        .font(.system(size: 9))
                        .foregroundStyle(.tertiary)
                }
                .padding(.bottom, 2)

                HStack(spacing: 6) {
                    Text("#").frame(width: 12, alignment: .leading)
                    Text(L("进程", "Process")).frame(maxWidth: .infinity, alignment: .leading)
                    Text("CPU").frame(width: 42, alignment: .trailing)
                    Text(L("内存", "Memory")).frame(width: 58, alignment: .trailing)
                }
                .font(.system(size: 9))
                .foregroundStyle(.tertiary)

                if m.topProcesses.isEmpty {
                    Text(L("采集中…", "Sampling…"))
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                        .frame(maxWidth: .infinity, minHeight: 48, alignment: .center)
                } else {
                    ForEach(Array(m.topProcesses.prefix(3).enumerated()), id: \.element.id) { idx, p in
                        processRow(index: idx + 1, p: p, focused: state.hudFocusPid == p.id)
                    }
                    // 聚焦进程不在 TOP 3 时补一行：深链 / 通知「定位进程」仍要看得见目标。
                    if let focus = state.hudFocusPid,
                       !m.topProcesses.prefix(3).contains(where: { $0.id == focus }) {
                        HStack(spacing: 6) {
                            Image(systemName: "target")
                                .font(.system(size: 9, weight: .semibold))
                                .foregroundStyle(Color.accentColor)
                                .frame(width: 12, alignment: .leading)
                            Text(L("PID \(focus)", "PID \(focus)"))
                                .font(.system(size: 11.5))
                                .lineLimit(1)
                            Spacer(minLength: 4)
                            Text(L("不在 TOP 3", "not in top 3"))
                                .font(.system(size: 9))
                                .foregroundStyle(.tertiary)
                        }
                        .frame(height: 18)
                        .padding(.horizontal, 4)
                        .background(Color.accentColor.opacity(0.12),
                                    in: DS.shape(DS.rowRadius))
                    }
                }
            }
        }
    }

    /// 单条进程行：聚焦态用强调色底 + 描边，其余保持原样式。
    @ViewBuilder
    private func processRow(index: Int, p: TopProcess, focused: Bool) -> some View {
        HStack(spacing: 6) {
            Text("\(index)")
                .font(.system(size: 9, weight: .medium, design: .monospaced))
                .foregroundStyle(.tertiary)
                .frame(width: 12, alignment: .leading)
            Text(p.name)
                .font(.system(size: 11.5, weight: focused ? .semibold : .regular))
                .lineLimit(1)
                .truncationMode(.tail)
            Spacer(minLength: 4)
            Text(Fmt.percent(p.cpuPercent))
                .font(.system(size: 10.5, design: .monospaced))
                .foregroundStyle(.secondary)
                .frame(width: 42, alignment: .trailing)
            Text(Fmt.bytes(Double(p.memBytes)))
                .font(.system(size: 9.5, design: .monospaced))
                .foregroundStyle(.tertiary)
                .frame(width: 58, alignment: .trailing)
        }
        .frame(height: 18)
        .padding(.horizontal, focused ? 4 : 0)
        .background(focused ? Color.accentColor.opacity(0.14) : Color.clear,
                    in: DS.shape(DS.rowRadius))
        .overlay {
            if focused {
                DS.shape(DS.rowRadius).strokeBorder(Color.accentColor.opacity(0.5), lineWidth: 1)
            }
        }
        .contentShape(Rectangle())
        .contextMenu {
            Button(L("退出「\(p.name)」", "Quit \(p.name)")) { confirmKill(p, force: false) }
            Button(L("强制退出「\(p.name)」", "Force Quit \(p.name)"), role: .destructive) { confirmKill(p, force: true) }
        }
    }

    // MARK: - 底部快捷入口（系统标准按钮态：hover / press 由系统提供）

    private var actions: some View {
        HStack(spacing: DS.sm) {
            actionButton(L("清理", "Clean"), icon: "sparkles", primary: true) { onAction?("clean") }
            actionButton(L("卸载", "Uninstall"), icon: "trash", primary: false) { onAction?("uninstall") }
            actionButton(L("磁盘", "Disk"), icon: "internaldrive", primary: false) { onAction?("disk") }
            actionButton(L("设置", "Settings"), icon: "gearshape", primary: false) { onAction?("settings") }
        }
    }

    @ViewBuilder
    private func actionButton(_ title: String, icon: String, primary: Bool, action: @escaping () -> Void) -> some View {
        let button = Button(action: action) {
            Label(title, systemImage: icon)
                .font(.system(size: 11, weight: .medium))
                .lineLimit(1)
                .minimumScaleFactor(0.8)
                .frame(maxWidth: .infinity)
        }
        .controlSize(.large)
        if primary {
            button.buttonStyle(.borderedProminent)
        } else {
            button.buttonStyle(.bordered)
        }
    }

    private func loadColor(_ pct: Double) -> Color {
        if pct >= 85 { return Color(nsColor: .systemRed) }
        if pct >= 60 { return Color(nsColor: .systemOrange) }
        return .primary
    }

    private func confirmKill(_ p: TopProcess, force: Bool) {
        let alert = NSAlert()
        alert.messageText = force ? L("强制退出", "Force quit") + " \(p.name)?" : L("退出", "Quit") + " \(p.name)?"
        alert.informativeText = force
            ? L("会立即结束进程（SIGKILL），未保存的数据可能丢失。", "Sends SIGKILL immediately; unsaved data may be lost.")
            : L("会请求进程正常退出（SIGTERM）。", "Asks the process to quit normally (SIGTERM).")
        alert.alertStyle = force ? .critical : .warning
        alert.addButton(withTitle: force ? L("强制退出", "Force Quit") : L("退出", "Quit"))
        alert.addButton(withTitle: L("取消", "Cancel"))
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        if case .failure(let error) = ProcessService.terminate(pid: p.id, force: force) {
            OperationResultCenter.shared.post(kind: .error, title: L("退出失败", "Failed to Quit"), message: error.localizedDescription)
        } else {
            OperationResultCenter.shared.post(kind: .success, title: L("已请求退出", "Quit Requested"), message: p.name)
        }
    }
}