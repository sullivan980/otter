import SwiftUI
import AppKit
import Combine

/// 极简设置页：分组卡片 + 统一行高 + 右侧控件，深浅色自动适配。
struct SettingsView: View {
    @ObservedObject var state: AppState
    @ObservedObject private var whitelist = WhitelistStore.shared
    /// 电池：设置页出现时读一次（不是轮询）；无电池时不显示该分组。
    @ObservedObject private var battery = BatteryMonitor.shared
    /// 菜单栏样式仓库（内置 7 种 + 紧凑合并；同 id 的 JSON 可覆盖）。
    @ObservedObject private var menuBarStyles = MenuBarStyleStore.shared
    /// 更新中心：菜单栏与这里共用同一份状态（只在点击时联网）。
    @ObservedObject private var updater = UpdateCenter.shared

    @State private var sampleInterval: Double = Prefs.shared.sampleInterval
    @State private var showCPU: Bool = Prefs.shared.showCPU
    @State private var showMem: Bool = Prefs.shared.showMem
    @State private var showDisk: Bool = Prefs.shared.showDisk
    @State private var showUp: Bool = Prefs.shared.showUp
    @State private var showDown: Bool = Prefs.shared.showDown
    @State private var showIcon: Bool = Prefs.shared.menuBarShowIcon
    @State private var colorByLoad: Bool = Prefs.shared.colorByLoad

    /// P2 海獭哨兵：学习状态由哨兵在后台采样后发布（@Published），这里只读。
    @ObservedObject private var sentinelStatus = SentinelStatusModel.shared
    @State private var sentinelEnabled: Bool = Prefs.shared.sentinelEnabled
    @State private var sentinelProcess: Bool = Prefs.shared.sentinelProcessEnabled
    @State private var sentinelSystem: Bool = Prefs.shared.sentinelSystemEnabled
    @State private var sentinelCadence: Double = Prefs.shared.sentinelCadence
    @State private var adaptiveSampling: Bool = Prefs.shared.adaptiveSampling

    @State private var dailyReportEnabled: Bool = Prefs.shared.dailyReportEnabled
    @State private var alertsEnabled: Bool = Prefs.shared.alertsEnabled
    @State private var alertCPU: Double = Prefs.shared.alertCPU
    @State private var alertMem: Double = Prefs.shared.alertMem
    @State private var alertDisk: Double = Prefs.shared.alertDisk
    @State private var alertDuration: Double = Prefs.shared.alertDuration

    @State private var launchAtLogin: Bool = LoginItem.isEnabled
    /// 权限卡：打开设置页时读一次状态（不轮询）。
    @StateObject private var permissionStatus = PermissionStatusModel()
    @State private var notificationsEnabled: Bool = Prefs.shared.notificationsEnabled
    @State private var language: String = Prefs.shared.language

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            SectionHeader(title: L("设置", "Settings"),
                          subtitle: L("常驻低频采样，面板打开期间才实时采集", "Low-frequency idle sampling; live mode only while panel is open"))

            ScrollView {
                VStack(alignment: .leading, spacing: DS.xl) {
                    monitoringGroup
                    sentinelGroup
                    alertsGroup
                    generalGroup
                    permissionGroup
                    batteryGroup
                    whitelistGroup
                    updateGroup
                    aboutGroup
                }
                .padding(.horizontal, DS.pageInset)
                .padding(.bottom, DS.xl)
            }
        }
        .onAppear {
            battery.refresh()
            permissionStatus.refresh()
        }
        // 从系统设置切回时刷新权限卡（事件驱动，不轮询）。
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            permissionStatus.refresh()
        }
    }

    // MARK: - 电池（按需读取一次，无电池则整组隐藏）

    @ViewBuilder
    private var batteryGroup: some View {
        if let info = battery.info {
            settingsGroup(L("电池", "Battery")) {
                HStack(alignment: .firstTextBaseline, spacing: DS.xl) {
                    StatChip(title: L("循环次数", "Cycle Count"), value: "\(info.cycleCount)")
                    StatChip(title: L("最大容量", "Max Capacity"),
                             value: info.maxCapacityPercent.map { "\(Int($0.rounded()))%" } ?? "—")
                    StatChip(title: L("温度", "Temperature"),
                             value: info.temperatureCelsius.map { String(format: "%.1f℃", $0) } ?? "—")
                    StatChip(title: L("状态", "Status"),
                             value: info.isCharging ? L("充电中", "Charging")
                                 : (info.isPluggedIn ? L("已接电源", "Plugged in") : L("用电池", "On battery")))
                    Spacer(minLength: 0)
                }
                .frame(minHeight: 26)
                .padding(.vertical, 4)
            }
        }
    }

    // MARK: - 监控与菜单栏

    private var monitoringGroup: some View {
        settingsGroup(L("监控与菜单栏", "Monitoring & Menu Bar")) {
            settingRow(L("空闲采样间隔", "Idle Sampling Interval")) {
                Picker("", selection: $sampleInterval) {
                    Text("2s").tag(2.0)
                    Text(L("5s（推荐）", "5s (Recommended)")).tag(5.0)
                    Text("10s").tag(10.0)
                    Text("15s").tag(15.0)
                }
                .pickerStyle(.menu)
                .labelsHidden()
                .frame(width: 150)
                .onChange(of: sampleInterval) { v in
                    Prefs.shared.sampleInterval = v
                    NotificationCenter.default.post(name: ShellPrefs.changedNotification, object: nil)
                }
            }

            rowSeparator

            // P5：隐藏态按 novelty 自动 1–30s 调频；关掉退回固定空闲间隔。
            toggleRow(L("空闲自适应降频（1–30s）", "Adaptive idle sampling (1–30s)"), $adaptiveSampling) { v in
                Prefs.shared.adaptiveSampling = v
                AdaptiveSampling.shared.reset()
                NotificationCenter.default.post(name: ShellPrefs.changedNotification, object: nil)
            }

            rowSeparator

            settingRow(L("菜单栏指标", "Menu Bar Metrics")) {
                HStack(spacing: DS.md) {
                    metricToggle("CPU", $showCPU) { Prefs.shared.showCPU = $0 }
                    metricToggle(L("内存", "Mem"), $showMem) { Prefs.shared.showMem = $0 }
                    metricToggle(L("磁盘", "Disk"), $showDisk) { Prefs.shared.showDisk = $0 }
                    metricToggle(L("上传", "Up"), $showUp) { Prefs.shared.showUp = $0 }
                    metricToggle(L("下载", "Down"), $showDown) { Prefs.shared.showDown = $0 }
                }
            }

            rowSeparator

            // D17：样式选择接入设置页（此前只能在 JSON/偏好里改）。
            settingRow(L("菜单栏样式", "Menu Bar Style")) {
                Picker("", selection: Binding(
                    get: { menuBarStyles.style.id },
                    set: { id in
                        menuBarStyles.select(id)
                        NotificationCenter.default.post(name: ShellPrefs.changedNotification, object: nil)
                    }
                )) {
                    ForEach(menuBarStyles.styles) { style in
                        Text(style.name).tag(style.id)
                    }
                }
                .pickerStyle(.menu)
                .labelsHidden()
                .frame(width: 150)
            }

            rowSeparator

            toggleRow(L("显示獭图标", "Show Otter Icon"), $showIcon) { v in
                Prefs.shared.menuBarShowIcon = v
                NotificationCenter.default.post(name: ShellPrefs.changedNotification, object: nil)
            }

            rowSeparator

            toggleRow(L("高负载变色（≥85% 红）", "Color by Load (≥85% Red)"), $colorByLoad) { v in
                Prefs.shared.colorByLoad = v
                NotificationCenter.default.post(name: ShellPrefs.changedNotification, object: nil)
            }
        }
    }

    private func metricToggle(_ label: String, _ binding: Binding<Bool>, save: @escaping (Bool) -> Void) -> some View {
        Toggle(label, isOn: binding)
            .toggleStyle(.checkbox)
            .font(.callout)
            .onChange(of: binding.wrappedValue) { v in
                save(v)
                NotificationCenter.default.post(name: ShellPrefs.changedNotification, object: nil)
            }
    }

    // MARK: - 海獭哨兵（P2 每进程基线）

    private var sentinelGroup: some View {
        settingsGroup(L("海獭哨兵（每进程基线）", "Otter Sentinel (Per-Process Baseline)")) {
            toggleRow(L("按每个进程自己的平时水平告警",
                        "Alert on each process's own normal level"), $sentinelEnabled) { v in
                Prefs.shared.sentinelEnabled = v
                if v {
                    NotificationCenter.default.post(name: ShellPrefs.changedNotification, object: nil)
                } else {
                    // 关掉总开关：清空跟踪状态，零采样开销、零常驻内存。
                    ProcessSentinel.shared.reset()
                }
            }
            if sentinelEnabled {
                rowSeparator
                toggleRow(L("进程基线偏差（它今天和平时不一样）",
                            "Process baseline deviation"), $sentinelProcess) { v in
                    Prefs.shared.sentinelProcessEnabled = v
                }
                rowSeparator
                toggleRow(L("整机基线偏差（整台机器和平时不一样）",
                            "System baseline deviation"), $sentinelSystem) { v in
                    Prefs.shared.sentinelSystemEnabled = v
                }
                rowSeparator
                settingRow(L("学习期快照节拍", "Snapshot cadence")) {
                    Picker("", selection: $sentinelCadence) {
                        Text(L("15 秒（推荐）", "15s (Recommended)")).tag(15.0)
                        Text(L("1 分钟", "1 min")).tag(60.0)
                        Text(L("5 分钟", "5 min")).tag(300.0)
                        Text(L("15 分钟", "15 min")).tag(900.0)
                    }
                    .pickerStyle(.menu)
                    .labelsHidden()
                    .frame(width: 150)
                    .onChange(of: sentinelCadence) { v in
                        Prefs.shared.sentinelCadence = v
                        NotificationCenter.default.post(name: ShellPrefs.changedNotification, object: nil)
                    }
                }
                rowSeparator
                sentinelStatusRow
                Text(L("只看「它自己平时什么样」：每条进程样本 240 个（15s 拍约 1 小时）前静默，报警后基线冻结 5 分钟防止被异常带跑。关掉后零采样开销。",
                       "Only compares a process with its own normal: silent until 240 samples (~1h at 15s), baseline frozen for 5 min after an alert. Zero sampling cost when off."))
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.top, DS.xs)
            }
        }
    }

    /// 学习状态行：`哨兵学习中 12/24` + 样本进度。
    private var sentinelStatusRow: some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: DS.sm) {
                Image(systemName: sentinelStatus.isLearning ? "hourglass" : "checkmark.seal")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                Text(sentinelStatus.summary)
                    .font(.callout)
                Spacer(minLength: DS.sm)
            }
            Text(sentinelStatus.detail)
                .font(.system(size: 11, design: .monospaced))
                .monospacedDigit()
                .foregroundStyle(.secondary)
        }
        .frame(minHeight: 26)
        .padding(.vertical, 4)
    }

    // MARK: - 阈值告警

    private var alertsGroup: some View {
        settingsGroup(L("阈值告警", "Alerts")) {
            toggleRow(L("资源持续过高时发送系统通知", "Notify when resource usage stays high"), $alertsEnabled) { v in
                Prefs.shared.alertsEnabled = v
                // 关掉告警时清空「持续计时」，重新打开后不会补发历史告警。
                if !v { AlertMonitor.shared.reset() }
            }
            rowSeparator
            toggleRow(L("每日海獭日报（模板生成，不联网）", "Daily Otter Report (template, offline)"),
                      $dailyReportEnabled) { v in
                Prefs.shared.dailyReportEnabled = v
            }
            if dailyReportEnabled {
                Text(L("每天第一次采样时生成一条三行日报；距上一条不足 20 小时就顺延。历史在磁盘分区「空间编年史」下方。",
                       "One three-line report on the first sample each day, at least 20h after the last. History lives under Space Chronicle in Disk."))
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.bottom, DS.xs)
            }
            if alertsEnabled {
                rowSeparator
                thresholdRow("CPU", value: $alertCPU) { Prefs.shared.alertCPU = $0 }
                rowSeparator
                thresholdRow(L("内存", "Memory"), value: $alertMem) { Prefs.shared.alertMem = $0 }
                rowSeparator
                thresholdRow(L("磁盘", "Disk"), value: $alertDisk) { Prefs.shared.alertDisk = $0 }
                rowSeparator
                // D3：持续 N 秒才告警（默认 30s）；只暴露这一项，不新增冷却等设置项。
                settingRow(L("持续时长后才告警", "Alert After Sustained")) {
                    Picker("", selection: $alertDuration) {
                        Text(L("30 秒", "30s")).tag(30.0)
                        Text(L("60 秒", "60s")).tag(60.0)
                        Text(L("2 分钟", "2 min")).tag(120.0)
                        Text(L("5 分钟", "5 min")).tag(300.0)
                    }
                    .pickerStyle(.menu)
                    .labelsHidden()
                    .frame(width: 120)
                    .onChange(of: alertDuration) { v in
                        Prefs.shared.alertDuration = v
                        // 改阈值/时长后从当前时刻重新计时，避免旧计时立刻触发。
                        AlertMonitor.shared.reset()
                    }
                }
            }
        }
    }

    private func thresholdRow(_ label: String, value: Binding<Double>, save: @escaping (Double) -> Void) -> some View {
        HStack(spacing: DS.md) {
            Text(label).font(.callout).frame(width: 56, alignment: .leading)
            Slider(value: value, in: 60...98, step: 1)
                .onChange(of: value.wrappedValue) { save($0) }
            Text("\(Int(value.wrappedValue))%")
                .font(.system(size: 11, design: .monospaced))
                .monospacedDigit()
                .foregroundStyle(.secondary)
                .frame(width: 38, alignment: .trailing)
        }
        .frame(minHeight: 26)
        .padding(.vertical, 4)
    }

    // MARK: - 通用

    private var generalGroup: some View {
        settingsGroup(L("通用", "General")) {
            toggleRow(L("登录时自动启动", "Launch at Login"), $launchAtLogin) { v in
                Prefs.shared.launchAtLogin = v
                LoginItem.setEnabled(v)
            }
            rowSeparator
            toggleRow(L("启用系统通知", "Enable Notifications"), $notificationsEnabled) { v in
                Prefs.shared.notificationsEnabled = v
            }
            rowSeparator
            settingRow(L("界面语言", "Language")) {
                Picker("", selection: $language) {
                    Text(L("跟随系统", "System")).tag("system")
                    Text("中文").tag("zh")
                    Text("English").tag("en")
                }
                .pickerStyle(.menu)
                .labelsHidden()
                .frame(width: 150)
                .onChange(of: language) { v in
                    Prefs.shared.language = v
                    NotificationCenter.default.post(name: ShellPrefs.changedNotification, object: nil)
                }
            }
        }
    }

    // MARK: - 清理白名单

    private var whitelistGroup: some View {
        settingsGroup(L("清理白名单（永不删除）", "Clean Whitelist")) {
            if whitelist.paths.isEmpty {
                Text(L("暂无保护路径", "No protected paths"))
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .frame(height: 26, alignment: .leading)
            } else {
                ForEach(Array(whitelist.paths.enumerated()), id: \.element) { index, path in
                    if index > 0 { rowSeparator }
                    HStack(spacing: DS.sm) {
                        Image(systemName: "lock.shield")
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                        Text(path)
                            .font(.system(size: 11, design: .monospaced))
                            .lineLimit(1)
                            .truncationMode(.middle)
                        Spacer(minLength: DS.sm)
                        Button { whitelist.remove(path) } label: {
                            Image(systemName: "trash")
                                .font(.system(size: 11))
                                .foregroundStyle(.secondary)
                                .padding(3)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .help(L("移除保护", "Remove protection"))
                    }
                    .frame(minHeight: 26)
                    .padding(.vertical, 2)
                }
            }
            rowSeparator
            HStack {
                Button(L("添加保护路径…", "Add Protected Path…")) {
                    let panel = NSOpenPanel()
                    panel.canChooseDirectories = true
                    panel.canChooseFiles = true
                    panel.allowsMultipleSelection = false
                    if panel.runModal() == .OK, let url = panel.url {
                        whitelist.add(url.path)
                    }
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                Spacer()
            }
            .padding(.top, DS.xs)
        }
    }

    // MARK: - 更新

    private var updateGroup: some View {
        settingsGroup(L("更新", "Updates")) {
            HStack(spacing: DS.sm) {
                Text(L("当前版本", "Current version"))
                    .font(.callout)
                Spacer(minLength: DS.sm)
                Text("v\(updater.currentVersion)")
                    .font(.system(size: 12, design: .monospaced))
                    .foregroundStyle(.secondary)
            }
            .frame(height: 26)

            rowSeparator

            HStack(spacing: DS.sm) {
                Button(updater.phase == .checking ? L("检查中…", "Checking…") : L("检查更新", "Check for Updates")) {
                    updater.check()
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .disabled(updater.isBusy)

                if case .available(let info) = updater.phase {
                    Button(L("下载并安装 v\(info.version)", "Install v\(info.version)")) {
                        updater.install(info)
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                }

                Spacer(minLength: DS.sm)

                Text(updateStatusText)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
            }
            .frame(minHeight: 26)
            .padding(.vertical, 4)
        }
    }

    private var updateStatusText: String {
        switch updater.phase {
        case .idle:
            return L("只在点「检查更新」时联网", "Network only when you check")
        case .checking:
            return L("正在检查…", "Checking…")
        case .upToDate:
            return L("已是最新", "Up to date")
        case .available(let info):
            return info.notes.isEmpty ? L("有新版本 v\(info.version)", "v\(info.version) available") : info.notes
        case .downloading:
            return L("正在下载…", "Downloading…")
        case .installing:
            return L("正在安装，应用会重启", "Installing, app will restart")
        case .failed(let message):
            return message
        }
    }

    // MARK: - 权限（与首启引导共用同一套检测与深链）

    private var permissionGroup: some View {
        let fdaState: OnboardingPermissionState = permissionStatus.fda == .granted ? .granted : .notGranted
        let notificationState = OnboardingLogic.notificationState(permissionStatus.notification)
        let loginState = OnboardingLogic.loginState(permissionStatus.login)

        return settingsGroup(L("权限", "Permissions")) {
            permissionRow(
                title: L("完全磁盘访问", "Full Disk Access"),
                status: OnboardingLogic.statusText(fdaState),
                granted: fdaState == .granted,
                actionTitle: L("打开系统设置", "Open System Settings")
            ) {
                FailureText.openFullDiskAccessSettings()
            }
            rowSeparator
            permissionRow(
                title: L("系统通知", "Notifications"),
                status: OnboardingLogic.statusText(notificationState),
                granted: notificationState == .granted,
                actionTitle: permissionStatus.notification == .notDetermined
                    ? L("开启通知", "Enable Notifications")
                    : L("打开通知设置", "Open Notification Settings")
            ) {
                if permissionStatus.notification == .notDetermined {
                    Notifications.shared.requestAuthorization { _ in
                        permissionStatus.refresh()
                    }
                } else {
                    Notifications.shared.openSystemSettings()
                }
            }
            rowSeparator
            permissionRow(
                title: L("开机自启", "Launch at Login"),
                status: OnboardingLogic.statusText(loginState),
                granted: loginState == .granted,
                actionTitle: permissionStatus.login == .requiresApproval
                    ? L("去允许", "Allow")
                    : (loginState == .granted ? L("关闭", "Turn Off") : L("开启", "Turn On"))
            ) {
                if permissionStatus.login == .requiresApproval {
                    LoginItem.openSystemSettings()
                } else {
                    _ = LoginItem.setEnabled(!LoginItem.isEnabled, informUser: true)
                }
                permissionStatus.refresh()
            }
            rowSeparator
            HStack(spacing: DS.md) {
                Text(L("重新查看权限引导", "Reopen permission setup")).font(.callout)
                Spacer(minLength: DS.md)
                Button(L("重新查看", "Reopen")) {
                    OnboardingController.shared.show(force: true)
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
            }
            .frame(minHeight: 26)
            .padding(.vertical, 4)
        }
    }

    private func permissionRow(title: String,
                               status: String,
                               granted: Bool,
                               actionTitle: String,
                               action: @escaping () -> Void) -> some View {
        HStack(spacing: DS.md) {
            Text(title).font(.callout)
            Spacer(minLength: DS.md)
            Text(status)
                .font(.caption)
                .foregroundStyle(granted ? Color(nsColor: .systemGreen) : Color.secondary)
            Button(actionTitle, action: action)
                .buttonStyle(.bordered)
                .controlSize(.small)
        }
        .frame(minHeight: 26)
        .padding(.vertical, 4)
    }

    // MARK: - 关于

    private var aboutGroup: some View {
        let v = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "?"
        return settingsGroup(L("关于", "About")) {
            HStack(spacing: DS.sm) {
                Image(systemName: "checkmark.seal")
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                Text("Otter v\(v) · " + L("本地原生运行，仅检查更新时联网", "Local native app, network only for update checks"))
                    .font(.callout)
                    .foregroundStyle(.secondary)
                Spacer()
            }
            .frame(height: 26)
        }
    }

    // MARK: - 布局零件

    private func settingsGroup<Content: View>(_ title: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: DS.sm) {
            Text(title)
                .font(.footnote.weight(.semibold))
                .foregroundStyle(.secondary)
                .padding(.leading, DS.xs)
            VStack(alignment: .leading, spacing: 0) {
                content()
            }
            .cardSurface(padding: DS.md)
        }
    }

    /// 开关行：右侧复选框，点标题文字也能切换（保持原有交互语义）。
    private func toggleRow(_ title: String, _ binding: Binding<Bool>, onChange: @escaping (Bool) -> Void) -> some View {
        HStack(spacing: DS.md) {
            Text(title)
                .font(.callout)
                .contentShape(Rectangle())
                .onTapGesture { binding.wrappedValue.toggle() }
            Spacer(minLength: DS.md)
            Toggle("", isOn: binding)
                .toggleStyle(.checkbox)
                .labelsHidden()
                .accessibilityLabel(title)
                .onChange(of: binding.wrappedValue) { onChange($0) }
        }
        .frame(minHeight: 26)
        .padding(.vertical, 4)
    }

    private func settingRow<Control: View>(_ title: String, @ViewBuilder control: () -> Control) -> some View {
        HStack(spacing: DS.md) {
            Text(title).font(.callout)
            Spacer(minLength: DS.md)
            control()
        }
        .frame(minHeight: 26)
        .padding(.vertical, 4)
    }

    private var rowSeparator: some View {
        Rectangle()
            .fill(DS.divider)
            .frame(height: DS.hairline)
    }
}