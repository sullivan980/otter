import SwiftUI
import AppKit

/// 极简设置页：采样节奏 / 菜单栏显示 / 阈值告警 / 通用与白名单。
struct SettingsView: View {
    @ObservedObject var state: AppState
    @ObservedObject private var whitelist = WhitelistStore.shared

    @State private var sampleInterval: Double = Prefs.shared.sampleInterval
    @State private var showCPU: Bool = Prefs.shared.showCPU
    @State private var showMem: Bool = Prefs.shared.showMem
    @State private var showDisk: Bool = Prefs.shared.showDisk
    @State private var showUp: Bool = Prefs.shared.showUp
    @State private var showDown: Bool = Prefs.shared.showDown
    @State private var showIcon: Bool = Prefs.shared.menuBarShowIcon
    @State private var colorByLoad: Bool = Prefs.shared.colorByLoad

    @State private var alertsEnabled: Bool = Prefs.shared.alertsEnabled
    @State private var alertCPU: Double = Prefs.shared.alertCPU
    @State private var alertMem: Double = Prefs.shared.alertMem
    @State private var alertDisk: Double = Prefs.shared.alertDisk

    @State private var launchAtLogin: Bool = LoginItem.isEnabled
    @State private var notificationsEnabled: Bool = Prefs.shared.notificationsEnabled
    @State private var language: String = Prefs.shared.language

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            SectionHeader(title: L("设置", "Settings"),
                          subtitle: L("常驻低频采样，面板打开期间才实时采集", "Low-frequency idle sampling; live mode only while panel is open"))
                .padding(.horizontal, 24)
                .padding(.top, 22)
                .padding(.bottom, 14)

            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    monitoringCard
                    alertsCard
                    generalCard
                    whitelistCard
                    aboutCard
                }
                .padding(.horizontal, 24)
                .padding(.bottom, 24)
            }
        }
    }

    // MARK: - 监控与菜单栏

    private var monitoringCard: some View {
        settingsCard(title: L("监控与菜单栏", "Monitoring & Menu Bar")) {
            HStack {
                Text(L("空闲采样间隔", "Idle Sampling Interval"))
                    .font(.system(size: 12))
                Spacer()
                Picker("", selection: $sampleInterval) {
                    Text("2s").tag(2.0)
                    Text("5s（推荐）").tag(5.0)
                    Text("10s").tag(10.0)
                    Text("15s").tag(15.0)
                }
                .pickerStyle(.segmented)
                .frame(width: 240)
                .onChange(of: sampleInterval) { v in
                    Prefs.shared.sampleInterval = v
                    NotificationCenter.default.post(name: ShellPrefs.changedNotification, object: nil)
                }
            }

            Divider()

            HStack(spacing: 14) {
                Text(L("菜单栏指标", "Menu Bar Metrics"))
                    .font(.system(size: 12))
                Spacer()
                metricToggle("CPU", $showCPU) { Prefs.shared.showCPU = $0 }
                metricToggle(L("内存", "Mem"), $showMem) { Prefs.shared.showMem = $0 }
                metricToggle(L("磁盘", "Disk"), $showDisk) { Prefs.shared.showDisk = $0 }
                metricToggle(L("上传", "Up"), $showUp) { Prefs.shared.showUp = $0 }
                metricToggle(L("下载", "Down"), $showDown) { Prefs.shared.showDown = $0 }
            }

            HStack(spacing: 18) {
                Toggle(L("显示獭图标", "Show Otter Icon"), isOn: $showIcon)
                    .toggleStyle(.checkbox)
                    .font(.system(size: 12))
                    .onChange(of: showIcon) { v in
                        Prefs.shared.menuBarShowIcon = v
                        NotificationCenter.default.post(name: ShellPrefs.changedNotification, object: nil)
                    }
                Toggle(L("高负载变色（≥85% 红）", "Color by Load (≥85% Red)"), isOn: $colorByLoad)
                    .toggleStyle(.checkbox)
                    .font(.system(size: 12))
                    .onChange(of: colorByLoad) { v in
                        Prefs.shared.colorByLoad = v
                        NotificationCenter.default.post(name: ShellPrefs.changedNotification, object: nil)
                    }
                Spacer()
            }
        }
    }

    private func metricToggle(_ label: String, _ binding: Binding<Bool>, save: @escaping (Bool) -> Void) -> some View {
        Toggle(label, isOn: binding)
            .toggleStyle(.checkbox)
            .font(.system(size: 11.5))
            .onChange(of: binding.wrappedValue) { v in
                save(v)
                NotificationCenter.default.post(name: ShellPrefs.changedNotification, object: nil)
            }
    }

    // MARK: - 阈值告警

    private var alertsCard: some View {
        settingsCard(title: L("阈值告警", "Alerts")) {
            Toggle(L("资源持续过高时发送系统通知", "Notify when resource usage stays high"), isOn: $alertsEnabled)
                .font(.system(size: 12))
                .onChange(of: alertsEnabled) { Prefs.shared.alertsEnabled = $0 }

            if alertsEnabled {
                thresholdRow("CPU", value: $alertCPU) { Prefs.shared.alertCPU = $0 }
                thresholdRow(L("内存", "Memory"), value: $alertMem) { Prefs.shared.alertMem = $0 }
                thresholdRow(L("磁盘", "Disk"), value: $alertDisk) { Prefs.shared.alertDisk = $0 }
            }
        }
    }

    private func thresholdRow(_ label: String, value: Binding<Double>, save: @escaping (Double) -> Void) -> some View {
        HStack(spacing: 10) {
            Text(label).font(.system(size: 11.5)).frame(width: 48, alignment: .leading)
            Slider(value: value, in: 60...98, step: 1)
                .onChange(of: value.wrappedValue) { save($0) }
            Text("\(Int(value.wrappedValue))%")
                .font(.system(size: 11, design: .monospaced))
                .frame(width: 36, alignment: .trailing)
        }
    }

    // MARK: - 通用

    private var generalCard: some View {
        settingsCard(title: L("通用", "General")) {
            Toggle(L("登录时自动启动", "Launch at Login"), isOn: $launchAtLogin)
                .font(.system(size: 12))
                .onChange(of: launchAtLogin) { v in
                    Prefs.shared.launchAtLogin = v
                    LoginItem.setEnabled(v)
                }

            Toggle(L("启用系统通知", "Enable Notifications"), isOn: $notificationsEnabled)
                .font(.system(size: 12))
                .onChange(of: notificationsEnabled) { Prefs.shared.notificationsEnabled = $0 }

            HStack {
                Text(L("界面语言", "Language")).font(.system(size: 12))
                Spacer()
                Picker("", selection: $language) {
                    Text(L("跟随系统", "System")).tag("system")
                    Text("中文").tag("zh")
                    Text("English").tag("en")
                }
                .pickerStyle(.segmented)
                .frame(width: 210)
                .onChange(of: language) { v in
                    Prefs.shared.language = v
                    NotificationCenter.default.post(name: ShellPrefs.changedNotification, object: nil)
                }
            }
        }
    }

    // MARK: - 清理白名单

    private var whitelistCard: some View {
        settingsCard(title: L("清理白名单（永不删除）", "Clean Whitelist")) {
            if whitelist.paths.isEmpty {
                Text(L("暂无保护路径", "No protected paths"))
                    .font(.system(size: 11.5))
                    .foregroundStyle(.secondary)
            } else {
                ForEach(whitelist.paths, id: \.self) { path in
                    HStack {
                        Text(path)
                            .font(.system(size: 11, design: .monospaced))
                            .lineLimit(1)
                            .truncationMode(.middle)
                        Spacer()
                        Button { whitelist.remove(path) } label: {
                            Image(systemName: "trash").font(.system(size: 11))
                        }
                        .buttonStyle(.plain)
                        .foregroundStyle(.secondary)
                    }
                }
            }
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
        }
    }

    // MARK: - 关于

    private var aboutCard: some View {
        let v = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "?"
        return settingsCard(title: L("关于", "About")) {
            HStack {
                Text("Otter v\(v) · " + L("本地原生运行，无网络请求", "Local native app, zero network"))
                    .font(.system(size: 11.5))
                    .foregroundStyle(.secondary)
                Spacer()
            }
        }
    }

    private func settingsCard<Content: View>(title: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(title)
                .font(.system(size: 12.5, weight: .semibold))
            content()
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(Color.primary.opacity(0.045)))
    }
}
