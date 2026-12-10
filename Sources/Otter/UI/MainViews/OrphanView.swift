import AppKit
import SwiftUI

// MARK: - 卸载分区 · 疑似残留（孤儿）子视图
//
// 与「应用」子页共用一个分区入口（不新增第 5 分区）。信任模型照搬卸载：
// 显式扫描 → 全路径 + 体积 → 勾选（默认只勾高置信组）→ 二次确认 → 系统废纸篓。
// 轻量化：无常驻 timer；离开分区即释放扫描结果与勾选（OrphanViewModel.leaveSection）。

final class OrphanViewModel: ObservableObject {
    @Published private(set) var scan: OrphanScan?
    @Published private(set) var hasScanned = false
    @Published private(set) var isScanning = false
    @Published private(set) var progressText = ""
    @Published private(set) var errorText: String?
    @Published private(set) var noticeText: String?
    @Published private(set) var selectedIds: Set<String> = []
    @Published private(set) var isTrashing = false
    /// 最近一次移入废纸篓的逐项失败（≥1 项成功时仍保留，用于 warning 横幅）。
    @Published private(set) var trashReport: TrashReport?
    @Published var showTrashFailures = false
    @Published private(set) var stopped = false
    @Published private(set) var lowExpanded = true

    private let scanner = OrphanScanner()
    private var lastProgressUpdate = Date.distantPast

    var isBusy: Bool { isScanning || isTrashing }
    var highItems: [OrphanItem] { scan?.high ?? [] }
    var lowItems: [OrphanItem] { scan?.low ?? [] }

    /// 默认勾选规则（自测直接断言这条规则）：只勾高置信组，低置信度必须用户主动勾。
    static func defaultSelection(_ scan: OrphanScan) -> Set<String> {
        Set(scan.high.map { $0.id })
    }

    // MARK: 生命周期

    /// 离开分区 / 关窗：取消在途扫描并释放结果与勾选（不留常驻内存）。
    func leaveSection() {
        scanner.cancel()
        scan = nil
        hasScanned = false
        isScanning = false
        isTrashing = false
        progressText = ""
        errorText = nil
        noticeText = nil
        selectedIds = []
        trashReport = nil
        showTrashFailures = false
        stopped = false
    }

    // MARK: 扫描

    func scanOrphans() {
        guard !isScanning, !isTrashing else { return }
        isScanning = true
        stopped = false
        errorText = nil
        noticeText = nil
        trashReport = nil
        showTrashFailures = false
        progressText = L("正在反向扫描 ~/Library…", "Scanning ~/Library…")
        lastProgressUpdate = Date.distantPast
        scanner.scan(onProgress: { [weak self] count, name in
            guard let self = self else { return }
            // 进度节流：文件系统回调可能非常密集，500ms 更新一次即可。
            let now = Date()
            guard now.timeIntervalSince(self.lastProgressUpdate) > 0.5 else { return }
            self.lastProgressUpdate = now
            self.progressText = L("正在统计 \(count) 项 · \(name)", "Checked \(count) items · \(name)")
        }, completion: { [weak self] result in
            guard let self = self else { return }
            self.isScanning = false
            self.progressText = ""
            switch result {
            case .success(let scan):
                self.scan = scan
                self.hasScanned = true
                // 默认只勾选高置信组：低置信度疑似系统目录必须用户主动勾。
                self.selectedIds = Self.defaultSelection(scan)
                if scan.items.isEmpty {
                    self.noticeText = L("没有发现疑似孤儿残留。", "No suspected orphaned folders found.")
                }
            case .failure(let error):
                self.errorText = L("扫描失败：\(error.localizedDescription)", "Scan failed: \(error.localizedDescription)")
            }
        })
    }

    func cancelScan() {
        guard isScanning else { return }
        scanner.cancel()
        isScanning = false
        stopped = true
        progressText = L("已停止扫描", "Scan stopped")
    }

    // MARK: 勾选

    func isSelected(_ item: OrphanItem) -> Bool { selectedIds.contains(item.id) }

    func toggle(_ item: OrphanItem) {
        if selectedIds.contains(item.id) { selectedIds.remove(item.id) } else { selectedIds.insert(item.id) }
    }

    func items(_ confidence: OrphanConfidence) -> [OrphanItem] {
        confidence == .high ? highItems : lowItems
    }

    func isGroupSelected(_ confidence: OrphanConfidence) -> Bool {
        let list = items(confidence)
        guard !list.isEmpty else { return false }
        return list.allSatisfy { selectedIds.contains($0.id) }
    }

    func toggleGroup(_ confidence: OrphanConfidence) {
        let list = items(confidence)
        guard !list.isEmpty else { return }
        let all = isGroupSelected(confidence)
        for item in list {
            if all { selectedIds.remove(item.id) } else { selectedIds.insert(item.id) }
        }
    }

    func toggleLowExpanded() { lowExpanded.toggle() }

    func selectedItems() -> [OrphanItem] {
        guard let scan = scan else { return [] }
        return scan.items.filter { selectedIds.contains($0.id) }
    }

    func selectedBytes() -> Int64 {
        selectedItems().reduce(Int64(0)) { $0 + $1.bytes }
    }

    var selectedLowCount: Int {
        selectedItems().filter { $0.confidence == .low }.count
    }

    var confirmMessage: String {
        let picked = selectedItems()
        let total = Fmt.bytes(Double(picked.reduce(Int64(0)) { $0 + $1.bytes }))
        var text = L("将把 \(LC(picked.count, "项疑似残留", "suspected item", "suspected items"))（共 \(total)）移入系统废纸篓，可在废纸篓还原。",
                     "Move \(LC(picked.count, "项疑似残留", "suspected item", "suspected items")) (\(total)) to Trash. Restorable from Trash.")
        let low = picked.filter { $0.confidence == .low }.count
        if low > 0 {
            text += "\n\n" + L("其中 \(low) 项是低置信度（疑似系统或守护进程），删除后可能影响系统功能，请谨慎确认。",
                              "\(low) of them are low confidence (possibly system or daemon folders); removing them may affect system features.")
        }
        return text
    }

    // MARK: 执行

    func trashSelected() {
        let picked = selectedItems()
        guard !picked.isEmpty, !isTrashing else { return }
        isTrashing = true
        errorText = nil
        noticeText = nil
        trashReport = nil
        showTrashFailures = false
        let bytes = picked.reduce(Int64(0)) { $0 + $1.bytes }
        scanner.trashDetailed(picked) { [weak self] result in
            guard let self = self else { return }
            self.isTrashing = false
            switch result {
            case .success(let report):
                let fm = FileManager.default
                let remaining = (self.scan?.items ?? []).filter { fm.fileExists(atPath: $0.path) }
                let stillThere = Set(remaining.map { $0.id })
                self.scan = self.scan.map { current in
                    OrphanScan(items: remaining,
                               installedApps: current.installedApps,
                               scannedDirs: current.scannedDirs,
                               usedSystemPrefixRule: current.usedSystemPrefixRule)
                }
                // 失败项保持勾选，便于用户查看原因后重试；成功项从勾选里去掉。
                self.selectedIds = self.selectedIds.intersection(stillThere)
                if !report.failures.isEmpty { self.trashReport = report }
                if report.moved > 0 {
                    self.noticeText = L("已将 \(report.moved) 项移入系统废纸篓（共 \(Fmt.bytes(Double(bytes)))），可从废纸篓还原。",
                                        "Moved \(report.moved) items to Trash (\(Fmt.bytes(Double(bytes)))). Restorable.")
                    OperationResultCenter.shared.post(kind: report.failures.isEmpty ? .success : .warning,
                                                      title: L("残留清理完成", "Orphan Cleanup Finished"),
                                                      message: L("已移入 \(report.moved) 项，\(report.failures.count) 项失败",
                                                                 "moved \(report.moved), \(report.failures.count) failed"))
                    CleanHistoryStore.shared.add(kind: "orphans", freedBytes: 0,
                                                 trashedBytes: bytes, items: report.moved,
                                                 note: L("疑似孤儿残留", "Suspected orphans"))
                }
                if self.scan?.items.isEmpty == true {
                    self.noticeText = L("已将选中的疑似残留全部移入废纸篓，可从废纸篓还原。",
                                        "All selected suspected leftovers were moved to Trash; restorable.")
                }
            case .failure(let error):
                self.errorText = L("移入废纸篓失败：\(error.localizedDescription)",
                                   "Move to Trash failed: \(error.localizedDescription)")
            }
        }
    }
}

private final class OrphanUIState: ObservableObject {
    @Published var confirmTrash = false
}

// MARK: - 视图

struct OrphanPane: View {
    @ObservedObject var model: OrphanViewModel
    @StateObject private var ui = OrphanUIState()

    var body: some View {
        VStack(spacing: 0) {
            banners
            content
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            if !model.selectedIds.isEmpty && !model.isScanning { bottomBar }
        }
        .alert(L("确认移入废纸篓？", "Move to Trash?"), isPresented: $ui.confirmTrash) {
            Button(L("取消", "Cancel"), role: .cancel) {}
            Button(L("移入废纸篓", "Move to Trash"), role: .destructive) { model.trashSelected() }
        } message: {
            Text(model.confirmMessage)
        }
    }

    // MARK: 横幅

    @ViewBuilder
    private var banners: some View {
        VStack(spacing: DS.sm) {
            if let error = model.errorText {
                StatusBanner(kind: .error, title: error,
                             actionTitle: L("重新扫描", "Rescan")) { model.scanOrphans() }
            }
            if let notice = model.noticeText {
                StatusBanner(kind: .success, title: notice)
            }
            if model.stopped && !model.isScanning {
                StatusBanner(kind: .info,
                             title: L("扫描已停止", "Scan stopped"),
                             message: L("停止前扫描出的结果已保留；可继续操作或重新扫描。",
                                        "Results collected before stopping are kept. Keep going or rescan."))
            }
            if let report = model.trashReport, !report.failures.isEmpty {
                VStack(alignment: .leading, spacing: DS.sm) {
                    StatusBanner(kind: .warning,
                                 title: L("已移入 \(report.moved) 项，\(report.failures.count) 项失败",
                                          "Moved \(report.moved), \(report.failures.count) failed"),
                                 message: model.showTrashFailures
                                    ? nil
                                    : L("未移入的项目仍在原处；展开可查看每项失败原因。",
                                        "Failed items stay where they were. Expand to see why."),
                                 actionTitle: model.showTrashFailures
                                    ? L("收起原因", "Hide reasons")
                                    : L("展开原因", "Show reasons")) {
                        model.showTrashFailures.toggle()
                    }
                    if model.showTrashFailures {
                        VStack(alignment: .leading, spacing: DS.xs) {
                            ForEach(report.failures, id: \.self) { reason in
                                Text(reason)
                                    .font(.system(size: 10.5, design: .monospaced))
                                    .foregroundStyle(.secondary)
                                    .textSelection(.enabled)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                        }
                        .padding(DS.md)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(DS.fill, in: DS.shape(DS.rowRadius))
                    }
                }
            }
        }
        .padding(.horizontal, DS.pageInset)
        .padding(.bottom, DS.md)
    }

    // MARK: 主区

    @ViewBuilder
    private var content: some View {
        if model.isScanning {
            PanelCard {
                HStack(spacing: DS.md) {
                    ProgressView().controlSize(.small)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(L("正在反向扫描 ~/Library…", "Scanning ~/Library…")).font(.callout.weight(.medium))
                        Text(model.progressText).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                    }
                    Spacer()
                    Button(L("停止", "Stop")) { model.cancelScan() }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                }
            }
            .padding(.horizontal, DS.pageInset)
        } else if !model.hasScanned {
            EmptyStateView(icon: "questionmark.folder",
                           title: L("反向查找疑似孤儿残留", "Find Suspected Orphans"),
                           message: L("扫描 ~/Library 的约定目录，列出匹配不到任何已装应用的条目。系统前缀（com.apple.* 等）单独归为低置信度，默认不勾选；结果只读，不会自动删除。",
                                      "Scan the conventional ~/Library folders for items that match no installed app. System prefixes (com.apple.* etc.) go to a low-confidence group, unchecked by default. Read-only; nothing is deleted automatically."),
                           actionTitle: L("开始扫描", "Scan Now")) { model.scanOrphans() }
                .frame(maxHeight: .infinity)
        } else if (model.scan?.items.isEmpty ?? true) {
            EmptyStateView(icon: "checkmark.circle",
                           title: L("没有发现疑似孤儿残留", "No Suspected Orphans"),
                           message: L("~/Library 的约定目录都能映射到已装应用，或已被归入受保护的系统目录。可重新扫描。",
                                      "Every conventional ~/Library folder maps to an installed app or a protected system location. You can rescan."),
                           actionTitle: L("重新扫描", "Rescan")) { model.scanOrphans() }
                .frame(maxHeight: .infinity)
        } else {
            ScrollView {
                VStack(alignment: .leading, spacing: DS.md) {
                    summaryLine
                    groupCard(.high)
                    lowGroupCard
                    Text(L("结果来自 ~/Library 的约定目录（Caches / Preferences / Application Support / Logs / Saved Application State / WebKit / HTTPStorages / Containers / Group Containers / LaunchAgents）。默认移入系统废纸篓，可从废纸篓还原。",
                           "Results come from the conventional ~/Library folders (Caches / Preferences / Application Support / Logs / Saved Application State / WebKit / HTTPStorages / Containers / Group Containers / LaunchAgents). Items go to Trash and can be restored."))
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .padding(.horizontal, DS.pageInset)
                .padding(.bottom, DS.lg)
            }
        }
    }

    private var summaryLine: some View {
        HStack(alignment: .firstTextBaseline, spacing: DS.xl) {
            StatChip(title: L("疑似残留", "Suspected"), value: "\(model.scan?.items.count ?? 0)")
            StatChip(title: L("高置信", "High"), value: "\(model.highItems.count)", tint: Color(nsColor: .systemOrange))
            StatChip(title: L("低置信", "Low"), value: "\(model.lowItems.count)", tint: .secondary)
            StatChip(title: L("合计", "Total"), value: Fmt.bytes(Double(model.scan?.totalBytes ?? 0)))
            Spacer()
            Text(L("已安装应用 \(model.scan?.installedApps ?? 0) 个 · 已扫描 \(model.scan?.scannedDirs ?? 0) 个目录",
                   "\(model.scan?.installedApps ?? 0) installed apps · \(model.scan?.scannedDirs ?? 0) folders scanned"))
                .font(.caption)
                .foregroundStyle(.tertiary)
                .lineLimit(1)
        }
    }

    private func groupCard(_ confidence: OrphanConfidence) -> some View {
        let items = model.items(confidence)
        guard !items.isEmpty else { return AnyView(EmptyView()) }
        let bytes = items.reduce(Int64(0)) { $0 + $1.bytes }
        return AnyView(
            VStack(alignment: .leading, spacing: 0) {
                HStack(spacing: DS.sm) {
                    Toggle("", isOn: Binding(
                        get: { model.isGroupSelected(confidence) },
                        set: { _ in model.toggleGroup(confidence) }
                    ))
                    .toggleStyle(.checkbox)
                    .labelsHidden()
                    Text(confidence == .high ? L("高置信度", "High confidence") : L("低置信度", "Low confidence"))
                        .font(.callout.weight(.semibold))
                    Text(LC(items.count, "项", "item", "items"))
                        .font(.caption)
                        .foregroundStyle(.tertiary)
                    Spacer(minLength: DS.sm)
                    Text(Fmt.bytes(Double(bytes)))
                        .font(.system(size: 12, weight: .semibold))
                        .monospacedDigit()
                        .foregroundStyle(model.isGroupSelected(confidence) ? Color.primary : Color.secondary)
                }
                .padding(.horizontal, DS.md)
                .padding(.vertical, 9)
                .background(DS.fill)

                Rectangle().fill(DS.divider).frame(height: DS.hairline)

                ForEach(Array(items.enumerated()), id: \.element.id) { index, item in
                    if index > 0 {
                        Rectangle().fill(DS.divider).frame(height: DS.hairline)
                    }
                    orphanRow(item)
                }
            }
            .cardSurface(padding: nil)
        )
    }

    @ViewBuilder
    private var lowGroupCard: some View {
        if !model.lowItems.isEmpty {
            VStack(alignment: .leading, spacing: DS.sm) {
                StatusBanner(kind: .warning,
                             title: L("低置信度：疑似系统或守护进程", "Low confidence: likely system or daemon folders"),
                             message: L("这些条目带系统前缀（如 com.apple.*）或属于已知系统守护进程。它们可能仍被系统进程使用，删除前请确认；默认不勾选。",
                                        "These match system prefixes (e.g. com.apple.*) or known daemon naming. System processes may still use them; confirm before deleting. Unchecked by default."))
                groupCard(.low)
            }
        }
    }

    private func orphanRow(_ item: OrphanItem) -> some View {
        HStack(spacing: DS.sm) {
            Toggle("", isOn: Binding(
                get: { model.isSelected(item) },
                set: { _ in model.toggle(item) }
            ))
            .toggleStyle(.checkbox)
            .labelsHidden()
            .padding(.leading, 10)

            VStack(alignment: .leading, spacing: 1) {
                HStack(spacing: DS.xs) {
                    UninstallKindTag(text: UninstallViewModel.kindName(item.kind),
                                     tint: UninstallViewModel.kindTint(item.kind))
                    Text((item.path as NSString).lastPathComponent)
                        .font(.callout)
                        .lineLimit(1)
                }
                Text(item.path)
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .textSelection(.enabled)
                if item.confidence == .low {
                    Text(item.evidence)
                        .font(.system(size: 9.5))
                        .foregroundStyle(.tertiary)
                        .lineLimit(1)
                }
            }
            Spacer(minLength: DS.sm)
            Text(Fmt.bytes(Double(item.bytes)))
                .font(.system(size: 11, design: .monospaced))
                .monospacedDigit()
                .foregroundStyle(.secondary)
        }
        .padding(.horizontal, DS.md)
        .padding(.vertical, 6)
        .contentShape(Rectangle())
        .onTapGesture { model.toggle(item) }
        .contextMenu {
            Button(L("在 Finder 中显示", "Reveal in Finder")) {
                NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: item.path)])
            }
        }
    }

    // MARK: 底栏

    private var bottomBar: some View {
        BottomBar {
            ViewThatFits(in: .horizontal) {
                bottomBarVariant(showSummary: true)
                bottomBarVariant(showSummary: false)
            }
        }
    }

    private func bottomBarVariant(showSummary: Bool) -> some View {
        HStack(spacing: DS.md) {
            if showSummary {
                Text(L("已选 \(model.selectedIds.count) 项", "\(model.selectedIds.count) selected")
                     + " · " + Fmt.bytes(Double(model.selectedBytes())))
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
                    .lineLimit(1)
                    .truncationMode(.tail)
            }
            Spacer(minLength: DS.sm)
            Button(L("移入废纸篓…", "Move to Trash…")) {
                ui.confirmTrash = true
            }
            .buttonStyle(.borderedProminent)
            .tint(Color(nsColor: .systemRed))
            .disabled(model.selectedIds.isEmpty || model.isTrashing || model.isScanning)
            .fixedSize()
            .layoutPriority(1)
        }
    }
}