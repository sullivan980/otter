import SwiftUI
import AppKit

// MARK: - 主界面根视图（侧栏 + 三分区）
//
// 分区状态由根视图持有（@StateObject），切换分区不丢失扫描/清理进度；
// 卸载分区离开时由视图自身释放图标/选中态（见 UninstallViewModel.leaveSection）。
// 外观完全交给系统：侧栏用 sidebar 材质，内容区用语义页底色，深浅色自动适配。
struct MainRootView: View {
    @ObservedObject var state: AppState
    @ObservedObject private var results = OperationResultCenter.shared

    @StateObject private var clean = CleanViewModel()
    @StateObject private var uninstall = UninstallViewModel()
    @StateObject private var disk = DiskViewModel()

    var body: some View {
        HStack(spacing: 0) {
            MainSidebar(state: state)
            content
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(DS.page)
        }
        .overlay(alignment: .topTrailing) {
            if let result = results.current {
                OperationResultCard(result: result)
                    .padding(.top, 14)
                    .padding(.trailing, DS.lg)
                    .transition(.move(edge: .top).combined(with: .opacity))
            }
        }
        .animation(.easeOut(duration: 0.2), value: results.current?.id)
        // C/D · 通知「安全清理…」/ otter://clean?preselect=high：切到清理分区并预勾选高置信项。
        .onReceive(state.$cleanPreselectToken) { token in
            guard token > 0 else { return }
            state.selectedSection = "clean"
            clean.applyExternalPreselect()
            // 一次性消费：避免下次打开主窗口又触发一次预勾选扫描。
            DispatchQueue.main.async { state.cleanPreselectToken = 0 }
        }
        .ignoresSafeArea(.container, edges: .top)
        .frame(minWidth: 780, minHeight: 520)
    }

    @ViewBuilder
    private var content: some View {
        switch MainSection(rawValue: state.selectedSection) ?? .clean {
        case .clean:
            CleanView(model: clean)
        case .uninstall:
            UninstallView(model: uninstall)
        case .disk:
            DiskView(model: disk)
        case .settings:
            SettingsView(state: state)
        }
    }
}

// MARK: - 侧栏（系统 source-list 风格）

struct MainSidebar: View {
    @ObservedObject var state: AppState

    private var current: MainSection { MainSection(rawValue: state.selectedSection) ?? .clean }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            brand
                .padding(.top, 36)
                .padding(.horizontal, DS.md)
                .padding(.bottom, DS.lg)

            VStack(spacing: 2) {
                ForEach(MainSection.allCases) { section in
                    navRow(section)
                }
            }
            .padding(.horizontal, DS.sm)

            Spacer(minLength: DS.md)
            metricsFooter
                .padding(.horizontal, DS.md)
                .padding(.bottom, DS.md)
        }
        .frame(width: 208)
        .background(MaterialBackdrop(material: .sidebar, active: false))
        .overlay(alignment: .trailing) {
            Rectangle().fill(DS.divider).frame(width: DS.hairline)
        }
    }

    private var brand: some View {
        HStack(spacing: 10) {
            Image(nsImage: NSApp.applicationIconImage)
                .resizable()
                .frame(width: 26, height: 26)
            VStack(alignment: .leading, spacing: 0) {
                Text("Otter").font(.system(size: 14, weight: .semibold))
                Text(L("监控与清理", "Monitor & Cleaner"))
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
            Spacer(minLength: 0)
        }
    }

    private func navRow(_ section: MainSection) -> some View {
        let selected = current == section
        return Button {
            state.selectedSection = section.rawValue
        } label: {
            HStack(spacing: DS.sm) {
                Image(systemName: section.icon)
                    .font(.system(size: 13, weight: .medium))
                    .frame(width: 18)
                    .foregroundStyle(selected ? Color.accentColor : Color.secondary)
                Text(section.title)
                    .font(.callout.weight(selected ? .semibold : .regular))
                    .foregroundStyle(.primary)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, DS.sm)
            .frame(height: DS.rowHeight)
            .background(
                DS.shape(DS.controlRadius)
                    .fill(selected ? Color.accentColor.opacity(0.14) : Color.clear)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private var metricsFooter: some View {
        let m = state.metrics
        return VStack(alignment: .leading, spacing: DS.sm) {
            HStack(spacing: 6) {
                Circle()
                    .fill(m.isReady ? Color(nsColor: .systemGreen) : Color.secondary)
                    .frame(width: 6, height: 6)
                Text(L("实时状态", "Live Status"))
                    .font(.caption2.weight(.medium))
                    .foregroundStyle(.secondary)
                Spacer()
                Text(m.isReady ? L("运行中", "Running") : L("启动中", "Starting"))
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
            }
            SidebarMetricRow(label: "CPU", value: Fmt.percent(m.cpuPercent),
                             fraction: m.cpuPercent / 100,
                             tint: m.cpuPercent >= 85 ? Color(nsColor: .systemRed) : (m.cpuPercent >= 60 ? Color(nsColor: .systemOrange) : Color.accentColor))
            SidebarMetricRow(label: L("内存", "Memory"), value: Fmt.percent(m.memUsedPercent),
                             fraction: m.memUsedPercent / 100,
                             tint: m.memUsedPercent >= 85 ? Color(nsColor: .systemRed) : (m.memUsedPercent >= 60 ? Color(nsColor: .systemOrange) : Color.accentColor))
            SidebarMetricRow(label: L("磁盘", "Disk"), value: Fmt.percent(m.diskUsedPercent),
                             fraction: m.diskUsedPercent / 100, tint: Color.accentColor)
            HStack(spacing: DS.md) {
                HStack(spacing: 3) {
                    Image(systemName: "arrow.up")
                        .font(.system(size: 8, weight: .bold))
                        .foregroundStyle(.secondary)
                    Text(Fmt.rate(m.upBytesPerSec)).font(.caption2).monospacedDigit()
                }
                HStack(spacing: 3) {
                    Image(systemName: "arrow.down")
                        .font(.system(size: 8, weight: .bold))
                        .foregroundStyle(.secondary)
                    Text(Fmt.rate(m.downBytesPerSec)).font(.caption2).monospacedDigit()
                }
                Spacer()
            }
            .foregroundStyle(.secondary)
        }
        .padding(10)
        .background(DS.fill, in: DS.shape(10))
    }
}