import SwiftUI
import AppKit

/// 极简设置页：分组卡片 + 统一行高 + 右侧控件，深浅色自动适配。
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

            ScrollView {
                VStack(alignment: .leading, spacing: DS.xl) {
                    monitoringGroup
                    alertsGroup
                    generalGroup
                    whitelistGroup
                    aboutGroup
                }
                .padding(.horizontal, DS.pageInset)
                .padding(.bottom, DS.xl)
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

            settingRow(L("显示獭图标", "Show Otter Icon")) {
                Toggle("", isOn: $showIcon)
                    .toggleStyle(.checkbox)
                    .labelsHidden()
                    .onChange(of: showIcon) { v in
                        Prefs.shared.menuBarShowIcon = v
                        NotificationCenter.default.post(name: ShellPrefs.changedNotification, object: nil)
                    }
            }

            rowSeparator

            settingRow(L("高负载变色（≥85% 红）", "Color by Load (≥85% Red)")) {
                Toggle("", isOn: $colorByLoad)
                    .toggleStyle(.checkbox)
                    .labelsHidden()
                    .onChange(of: colorByLoad) { v in
                        Prefs.shared.colorByLoad = v
                        NotificationCenter.default.post(name: ShellPrefs.changedNotification, object: nil)
                    }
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

    // MARK: - 阈值告警

    private var alertsGroup: some View {
        settingsGroup(L("阈值告警", "Alerts")) {
            settingRow(L("资源持续过高时发送系统通知", "Notify when resource usage stays high")) {
                Toggle("", isOn: $alertsEnabled)
                    .toggleStyle(.checkbox)
                    .labelsHidden()
                    .onChange(of: alertsEnabled) { Prefs.shared.alertsEnabled = $0 }
            }
            if alertsEnabled {
                rowSeparator
                thresholdRow("CPU", value: $alertCPU) { Prefs.shared.alertCPU = $0 }
                rowSeparator
                thresholdRow(L("内存", "Memory"), value: $alertMem) { Prefs.shared.alertMem = $0 }
                rowSeparator
                thresholdRow(L("磁盘", "Disk"), value: $alertDisk) { Prefs.shared.alertDisk = $0 }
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
            settingRow(L("登录时自动启动", "Launch at Login")) {
                Toggle("", isOn: $launchAtLogin)
                    .toggleStyle(.checkbox)
                    .labelsHidden()
                    .onChange(of: launchAtLogin) { v in
                        Prefs.shared.launchAtLogin = v
                        LoginItem.setEnabled(v)
                    }
            }
            rowSeparator
            settingRow(L("启用系统通知", "Enable Notifications")) {
                Toggle("", isOn: $notificationsEnabled)
                    .toggleStyle(.checkbox)
                    .labelsHidden()
                    .onChange(of: notificationsEnabled) { Prefs.shared.notificationsEnabled = $0 }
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

    // MARK: - 关于

    private var aboutGroup: some View {
        let v = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "?"
        return settingsGroup(L("关于", "About")) {
            HStack(spacing: DS.sm) {
                Image(systemName: "checkmark.seal")
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                Text("Otter v\(v) · " + L("本地原生运行，无网络请求", "Local native app, zero network"))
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