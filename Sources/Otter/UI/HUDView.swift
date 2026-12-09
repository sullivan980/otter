import AppKit
import SwiftUI

/// 毛玻璃底（浅色 / 深色都跟随系统）
struct VisualEffectBackground: NSViewRepresentable {
    var material: NSVisualEffectView.Material = .popover
    var blending: NSVisualEffectView.BlendingMode = .behindWindow

    func makeNSView(context: Context) -> NSVisualEffectView {
        let v = NSVisualEffectView()
        v.material = material
        v.blendingMode = blending
        v.state = .active
        return v
    }

    func updateNSView(_ nsView: NSVisualEffectView, context: Context) {
        nsView.material = material
        nsView.blendingMode = blending
    }
}

/// 轻监控面板（400×500）：仅在打开期间挂载并高频采样，收起即释放。
struct HUDView: View {
    @ObservedObject var state: AppState
    @ObservedObject private var shell = ShellState.shared
    @ObservedObject private var themeStore = ThemeStore.shared

    private var theme: AppTheme { themeStore.theme }
    private var m: SystemMetrics { state.metrics }

    var onAction: ((String?) -> Void)? = nil

    var body: some View {
        VStack(spacing: 8) {
            header

            VStack(spacing: 7) {
                cpuCard
                memoryCard
                diskAndNetRow
                processesCard
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)

            actions
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
        .frame(width: 400, height: 500)
        .background(panelBackground)
        .clipShape(RoundedRectangle(cornerRadius: theme.radius, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: theme.radius, style: .continuous)
                .strokeBorder(theme.panelStroke, lineWidth: 1)
        )
        .tint(theme.accent)
        .preferredColorScheme(theme.isDark ? .dark : .light)
    }

    // MARK: - 背景 & 顶栏

    private var panelBackground: some View {
        ZStack {
            if theme.usesMaterial {
                VisualEffectBackground(material: .popover, blending: .behindWindow)
            }
            theme.gradient.opacity(theme.usesMaterial ? 0.55 : 1.0)
            LinearGradient(colors: [theme.accent.opacity(0.10), Color.clear],
                           startPoint: .topLeading, endPoint: .center)
        }
    }

    private var header: some View {
        HStack(spacing: 8) {
            Image(systemName: "water.waves")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(.secondary)
            Text(L("系统状态", "System Status"))
                .font(.system(size: 13, weight: .semibold))
            HStack(spacing: 5) {
                HUDDot(on: !state.isPaused && m.isReady)
                Text(state.isPaused ? L("已暂停", "Paused") : (m.isReady ? L("实时监控", "Live") : L("读取中…", "Loading…")))
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
            }
            Spacer()
            if m.uptime > 0 {
                Text(Fmt.uptime(m.uptime))
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundStyle(.tertiary)
            }
        }
        .frame(height: 22)
    }

    // MARK: - CPU

    private var cpuCard: some View {
        HUDCard(padding: 10) {
            VStack(alignment: .leading, spacing: 6) {
                HStack(alignment: .firstTextBaseline) {
                    Text("CPU")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(.secondary)
                    if m.coreCount > 0 {
                        Text("\(m.coreCount) " + L("核", "cores"))
                            .font(.system(size: 10))
                            .foregroundStyle(.tertiary)
                    }
                    Spacer()
                    Text(m.isReady ? Fmt.percent(m.cpuPercent) : "--")
                        .font(.system(size: 16, weight: .semibold, design: .monospaced))
                        .foregroundStyle(loadColor(m.cpuPercent))
                }
                HUDSparkline(values: shell.historyValues(.cpu, count: 30).map { min(max($0 / 100, 0), 1) }, tint: theme.accent)
                    .frame(height: 36)
                if !m.cpuCores.isEmpty {
                    HStack(spacing: 3) {
                        ForEach(Array(m.cpuCores.prefix(16).enumerated()), id: \.offset) { _, load in
                            GeometryReader { geo in
                                VStack(spacing: 0) {
                                    Spacer(minLength: 0)
                                    RoundedRectangle(cornerRadius: 1.5)
                                        .fill(theme.accent.opacity(0.75))
                                        .frame(height: max(2, geo.size.height * CGFloat(min(max(load, 0), 100) / 100)))
                                }
                            }
                        }
                    }
                    .frame(height: 16)
                }
            }
        }
    }

    // MARK: - 内存

    private var memoryCard: some View {
        HUDCard(padding: 10) {
            VStack(alignment: .leading, spacing: 6) {
                HStack(alignment: .firstTextBaseline) {
                    Text(L("内存", "Memory"))
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(.secondary)
                    if m.memTotalBytes > 0 {
                        Text("\(Fmt.bytes(Double(m.memUsedBytes))) / \(Fmt.bytes(Double(m.memTotalBytes)))")
                            .font(.system(size: 10, design: .monospaced))
                            .foregroundStyle(.tertiary)
                    }
                    Spacer()
                    Text(m.isReady ? Fmt.percent(m.memUsedPercent) : "--")
                        .font(.system(size: 16, weight: .semibold, design: .monospaced))
                        .foregroundStyle(loadColor(m.memUsedPercent))
                }
                HUDSparkline(values: shell.historyValues(.mem, count: 30).map { min(max($0 / 100, 0), 1) }, tint: .blue)
                    .frame(height: 32)
            }
        }
    }

    // MARK: - 磁盘 + 网络

    private var diskAndNetRow: some View {
        HStack(spacing: 8) {
            HUDCard(padding: 10) {
                VStack(alignment: .leading, spacing: 5) {
                    HStack {
                        Text(L("磁盘", "Disk"))
                            .font(.system(size: 10.5, weight: .semibold))
                            .foregroundStyle(.secondary)
                        Spacer()
                        Text(m.isReady ? Fmt.percent(m.diskUsedPercent) : "--")
                            .font(.system(size: 12, weight: .semibold, design: .monospaced))
                    }
                    ProgressView(value: min(max(m.diskUsedPercent / 100, 0), 1))
                        .tint(m.diskUsedPercent >= 85 ? .red : .teal)
                    if m.diskTotalBytes > 0 {
                        let free = max(0, m.diskTotalBytes - m.diskUsedBytes)
                        Text(L("可用", "Free") + " \(Fmt.bytes(Double(free)))")
                            .font(.system(size: 9.5, design: .monospaced))
                            .foregroundStyle(.tertiary)
                    }
                }
            }

            HUDCard(padding: 10) {
                VStack(alignment: .leading, spacing: 5) {
                    Text(L("网络", "Network"))
                        .font(.system(size: 10.5, weight: .semibold))
                        .foregroundStyle(.secondary)
                    HStack(spacing: 4) {
                        Image(systemName: "arrow.down").font(.system(size: 9, weight: .bold)).foregroundStyle(.cyan)
                        Text(Fmt.rate(m.downBytesPerSec))
                            .font(.system(size: 11, design: .monospaced))
                    }
                    HStack(spacing: 4) {
                        Image(systemName: "arrow.up").font(.system(size: 9, weight: .bold)).foregroundStyle(.purple)
                        Text(Fmt.rate(m.upBytesPerSec))
                            .font(.system(size: 11, design: .monospaced))
                    }
                }
            }
        }
    }

    // MARK: - TOP 进程

    private var processesCard: some View {
        HUDCard(padding: 10) {
            VStack(alignment: .leading, spacing: 4) {
                HStack {
                    Text(L("TOP 进程", "Top Processes"))
                        .font(.system(size: 10.5, weight: .semibold))
                        .foregroundStyle(.secondary)
                    Spacer()
                    Text(L("右键可退出", "Right-click to quit"))
                        .font(.system(size: 9))
                        .foregroundStyle(.tertiary)
                }
                if m.topProcesses.isEmpty {
                    Text(L("采集中…", "Sampling…"))
                        .font(.system(size: 10))
                        .foregroundStyle(.tertiary)
                        .frame(maxWidth: .infinity, minHeight: 42, alignment: .center)
                } else {
                    ForEach(Array(m.topProcesses.prefix(3).enumerated()), id: \.element.id) { idx, p in
                        HStack(spacing: 6) {
                            Text("\(idx + 1)")
                                .font(.system(size: 9, weight: .semibold, design: .monospaced))
                                .foregroundStyle(.tertiary)
                                .frame(width: 10, alignment: .leading)
                            Text(p.name)
                                .font(.system(size: 11))
                                .lineLimit(1)
                                .truncationMode(.middle)
                            Spacer(minLength: 6)
                            Text(Fmt.percent(p.cpuPercent))
                                .font(.system(size: 10, design: .monospaced))
                                .foregroundStyle(.secondary)
                            Text(Fmt.bytes(Double(p.memBytes)))
                                .font(.system(size: 9.5, design: .monospaced))
                                .foregroundStyle(.tertiary)
                                .frame(width: 54, alignment: .trailing)
                        }
                        .contentShape(Rectangle())
                        .contextMenu {
                            Button("退出「\(p.name)」") { confirmKill(p, force: false) }
                            Button("强制退出「\(p.name)」", role: .destructive) { confirmKill(p, force: true) }
                        }
                    }
                }
            }
        }
    }

    // MARK: - 底部快捷入口

    private var actions: some View {
        HStack(spacing: 8) {
            actionButton(L("清理垃圾", "Clean"), icon: "sparkles", primary: true) { onAction?("clean") }
            actionButton(L("磁盘分析", "Disk"), icon: "internaldrive", primary: false) { onAction?("disk") }
            actionButton(L("设置", "Settings"), icon: "gearshape", primary: false) { onAction?("settings") }
        }
    }

    private func actionButton(_ title: String, icon: String, primary: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 5) {
                Image(systemName: icon).font(.system(size: 11, weight: .medium))
                Text(title).font(.system(size: 11.5, weight: .medium))
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 7)
            .background(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(primary ? theme.accent : Color.primary.opacity(0.07))
            )
            .foregroundStyle(primary ? Color.white : Color.primary)
        }
        .buttonStyle(.plain)
    }

    private func loadColor(_ pct: Double) -> Color {
        if pct >= 85 { return .red }
        if pct >= 60 { return .orange }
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
