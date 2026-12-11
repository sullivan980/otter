import SwiftUI
import AppKit

// MARK: - 重复大文件（磁盘分区内的按需视图模型）
//
// 只做编排：真正的大小分组/指纹/整文件确认在 DedupScanner（后台队列）。
// 纯按需——只有用户点「开始查找」才会枚举；离开磁盘分区时 leaveSection()
// 取消在途扫描并清空结果，不留后台任务与常驻内存。

final class DedupViewModel: ObservableObject {
    enum Phase: Equatable {
        case idle
        case scanning
        case done
        case cancelled
        case failed
    }

    @Published private(set) var phase: Phase = .idle
    @Published private(set) var progress = DedupProgress()
    @Published private(set) var groups: [DedupGroup] = []
    @Published private(set) var stats: DedupStats?
    @Published private(set) var selected = Set<String>()
    @Published private(set) var errorText: String?
    @Published private(set) var scannedRoot = ""
    @Published private(set) var isTrashing = false
    @Published private(set) var trashNotice: String?
    @Published private(set) var trashFailures: [String] = []

    private let lock = NSLock()
    private var generationValue = 0

    // MARK: 派生值

    var selectedBytes: Int64 {
        DedupSelection.reclaimable(groups: groups, selected: selected)
    }

    var selectedCount: Int {
        groups.reduce(0) { partial, group in
            partial + group.files.filter { selected.contains($0.path) }.count
        }
    }

    var hasResults: Bool { !groups.isEmpty }

    var selectedFiles: [DedupFile] {
        groups.flatMap { group in
            group.files.filter { selected.contains($0.path) }
        }
    }

    /// 二次确认文案：逐条列明将删路径与可回收量。
    var confirmMessage: String {
        var lines: [String] = []
        lines.append(L("共 \(selectedCount) 项 · 预计可回收 \(Fmt.bytes(Double(selectedBytes)))。",
                       "\(selectedCount) item\(selectedCount == 1 ? "" : "s") · about \(Fmt.bytes(Double(selectedBytes))) reclaimable."))
        lines.append("")
        for file in selectedFiles {
            let extra = file.extraBytes > 0
                ? L("可回收 \(Fmt.bytes(Double(file.extraBytes)))", "\(Fmt.bytes(Double(file.extraBytes))) reclaimable")
                : L("0 额外占用", "0 extra")
            lines.append("• \(file.path)（\(Fmt.bytes(Double(file.allocated)))，\(extra)）")
        }
        lines.append("")
        lines.append(L("将移入系统废纸篓，可从废纸篓还原；不会永久删除。",
                       "Moved to the system Trash and restorable. Nothing is deleted permanently."))
        return lines.joined(separator: "\n")
    }

    // MARK: 扫描

    func start(root: String) {
        let expanded = (root as NSString).expandingTildeInPath
        guard !expanded.isEmpty else { return }
        let generation = nextGeneration()
        scannedRoot = expanded
        phase = .scanning
        progress = DedupProgress()
        groups = []
        stats = nil
        selected = []
        errorText = nil
        trashNotice = nil
        trashFailures = []
        // 截图/验收钩子：放慢进度回调，便于抓「扫描中」一帧；默认 0，不影响生产。
        let holdMs = Int(ProcessInfo.processInfo.environment["OTTER_DEDUP_HOLD_MS"] ?? "") ?? 0
        let holdStage = ProcessInfo.processInfo.environment["OTTER_DEDUP_HOLD_STAGE"] ?? ""

        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self = self else { return }
            let result = DedupScanner.scan(root: expanded,
                                           isCancelled: { !self.isCurrent(generation) },
                                           onProgress: { progress in
                if holdMs > 0, holdStage.isEmpty || progress.stage.rawValue == holdStage {
                    Thread.sleep(forTimeInterval: Double(holdMs) / 1000.0)
                }
                DispatchQueue.main.async {
                    guard self.isCurrent(generation) else { return }
                    self.progress = progress
                }
            })
            DispatchQueue.main.async {
                guard self.isCurrent(generation) else { return }
                self.stats = result.stats
                self.errorText = result.error
                if result.cancelled || result.stats.timedOut {
                    self.phase = .cancelled
                    self.groups = []
                    self.selected = []
                    return
                }
                self.groups = result.groups
                self.selected = DedupSelection.recommended(groups: result.groups)
                if result.error != nil && result.groups.isEmpty {
                    self.phase = .failed
                } else {
                    self.phase = .done
                }
            }
        }
    }

    func cancel() {
        _ = nextGeneration()
        guard phase == .scanning else { return }
        phase = .cancelled
        groups = []
        selected = []
        progress.stage = .done
    }

    /// 离开分区：作废在途扫描 + 释放结果（下一次进入是干净的 idle）。
    func leaveSection() {
        _ = nextGeneration()
        phase = .idle
        progress = DedupProgress()
        groups = []
        stats = nil
        selected = []
        errorText = nil
        scannedRoot = ""
        isTrashing = false
        trashNotice = nil
        trashFailures = []
    }

    func reset() {
        leaveSection()
    }

    func resetIfRootChanged(_ path: String) {
        guard phase != .idle, scannedRoot != path else { return }
        leaveSection()
    }

    // MARK: 勾选

    func toggle(_ path: String) {
        if selected.contains(path) {
            selected.remove(path)
        } else {
            selected.insert(path)
        }
    }

    func selectAll() {
        selected = Set(groups.flatMap { $0.files.map { $0.path } })
    }

    func resetSelection() {
        selected = DedupSelection.recommended(groups: groups)
    }

    // MARK: 处置（永远需要二次确认）

    func trashSelected() {
        guard phase == .done, !isTrashing else { return }
        let paths = selectedFiles.map { $0.path }
        guard !paths.isEmpty else { return }
        isTrashing = true
        trashNotice = nil
        trashFailures = []
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let outcome = FileTrash.moveToTrashDetailed(paths)
            DispatchQueue.main.async {
                guard let self = self else { return }
                self.isTrashing = false
                self.trashFailures = outcome.failures.map { "\($0.path)：\($0.reason)" }
                if !outcome.movedPaths.isEmpty {
                    // 硬链接可能有多条路径指向同一 inode：按勾选数学重算实际回收，
                    // 不能用 FileTrash 的「逐路径 allocated 相加」（会重复计算）。
                    let movedBytes = DedupSelection.reclaimable(groups: self.groups,
                                                               selected: Set(outcome.movedPaths))
                    self.trashNotice = L("已移入系统废纸篓 \(outcome.movedPaths.count) 项，可回收约 \(Fmt.bytes(Double(movedBytes)))；可从废纸篓还原。",
                                         "Moved \(outcome.movedPaths.count) item\(outcome.movedPaths.count == 1 ? "" : "s") to Trash, about \(Fmt.bytes(Double(movedBytes))) reclaimable. Restorable.")
                    self.remove(moved: Set(outcome.movedPaths))
                }
                if outcome.movedPaths.isEmpty && outcome.failures.isEmpty {
                    self.trashNotice = L("选中的项目已不存在，未做任何操作。",
                                         "The selected items no longer exist; nothing was moved.")
                }
            }
        }
    }

    private func remove(moved: Set<String>) {
        // 删掉一条硬链接后，同 inode 剩余路径的 linkCount 要同步递减；
        // 否则「组内路径数 ≥ linkCount」会被误判为仍可回收。
        var movedPerInode: [String: Int] = [:]
        for group in groups {
            for file in group.files where moved.contains(file.path) {
                movedPerInode[file.inodeKey, default: 0] += 1
            }
        }
        var rebuilt: [DedupGroup] = []
        for group in groups {
            let remaining = group.files
                .filter { !moved.contains($0.path) }
                .map { file -> DedupFile in
                    var copy = file
                    copy.linkCount = max(1, file.linkCount - (movedPerInode[file.inodeKey] ?? 0))
                    return copy
                }
            if let next = DedupGroup.make(digestKey: group.digestKey,
                                          size: group.size,
                                          files: remaining) {
                rebuilt.append(next)
            }
        }
        groups = rebuilt.sorted {
            if $0.reclaimable != $1.reclaimable { return $0.reclaimable > $1.reclaimable }
            return $0.size > $1.size
        }
        selected = DedupSelection.recommended(groups: groups)
        if var stats = stats {
            stats.duplicateGroups = groups.count
            stats.duplicateFiles = groups.reduce(0) { $0 + $1.files.count }
            stats.reclaimableBytes = groups.reduce(Int64(0)) { $0 + $1.reclaimable }
            self.stats = stats
        }
    }

    // MARK: generation

    private func nextGeneration() -> Int {
        lock.lock()
        defer { lock.unlock() }
        generationValue += 1
        return generationValue
    }

    private func isCurrent(_ generation: Int) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return generationValue == generation
    }
}

// MARK: - 视图

struct DedupPane: View {
    @ObservedObject var model: DedupViewModel
    let root: String
    @State private var confirmPresented = false

    var body: some View {
        VStack(spacing: DS.md) {
            headerCard
            if model.phase == .scanning { scanningCard }
            if let error = model.errorText, model.phase != .scanning {
                StatusBanner(kind: .warning, title: L("部分目录不可读", "Some folders are unreadable"),
                             message: error)
            }
            if let notice = model.trashNotice {
                StatusBanner(kind: .success, title: notice)
            }
            if !model.trashFailures.isEmpty {
                StatusBanner(kind: .warning,
                             title: L("\(model.trashFailures.count) 项未能移入废纸篓",
                                      "\(model.trashFailures.count) item\(model.trashFailures.count == 1 ? "" : "s") could not be moved"),
                             message: model.trashFailures.prefix(6).joined(separator: "\n"))
            }
            content
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            if model.phase == .done && model.hasResults {
                bottomBar
            }
        }
        .onAppear(perform: handleAppear)
        .onReceive(model.$phase) { phase in
            // 截图/验收钩子：扫描完成后自动弹确认框，抓「确认将删路径」一帧。
            if phase == .done, !model.groups.isEmpty,
               ProcessInfo.processInfo.environment["OTTER_DEDUP_SHOW_CONFIRM"] == "1" {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.7) {
                    if !model.selected.isEmpty { confirmPresented = true }
                }
            }
        }
        .alert(L("确认移入废纸篓？", "Move to Trash?"), isPresented: $confirmPresented) {
            Button(L("取消", "Cancel"), role: .cancel) {}
            Button(L("移入废纸篓", "Move to Trash"), role: .destructive) {
                model.trashSelected()
            }
        } message: {
            Text(model.confirmMessage)
        }
    }

    private func handleAppear() {
        guard model.phase == .idle else { return }
        let env = ProcessInfo.processInfo.environment
        if env["OTTER_DEDUP_AUTO"] == "1" || env["OTTER_AUTO_SCAN"] == "dedup" {
            model.start(root: root)
        }
    }

    // MARK: 入口卡片

    private var headerCard: some View {
        PanelCard(padding: DS.md) {
            VStack(alignment: .leading, spacing: DS.sm) {
                HStack(alignment: .top, spacing: DS.md) {
                    Image(systemName: "doc.on.doc.fill")
                        .font(.system(size: 18))
                        .foregroundStyle(Color.accentColor)
                        .frame(width: 24)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(L("重复大文件（三级漏斗）", "Duplicate Large Files (3-stage funnel)"))
                            .font(.callout.weight(.semibold))
                        Text(L("只比较 >1MB 的文件：先按大小分组，再比首尾 4KB 指纹，最后整文件 SHA256 确认。只读扫描，默认保留 mtime 最新者；删除永远需要你二次确认。",
                               "Only files over 1MB: group by size, fingerprint the first/last 4KB, then confirm with a full SHA256. Read-only; the newest mtime is kept by default and deleting always needs your confirmation."))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    Spacer(minLength: DS.sm)
                    if model.phase == .scanning {
                        Button(L("取消", "Cancel")) { model.cancel() }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                    } else {
                        Button(model.phase == .idle ? L("开始查找", "Find Duplicates") : L("重新查找", "Scan Again")) {
                            model.start(root: root)
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                        .disabled(root.isEmpty)
                    }
                }
                if model.phase == .done, let stats = model.stats {
                    Rectangle().fill(DS.divider).frame(height: DS.hairline)
                    HStack(alignment: .bottom, spacing: DS.xl) {
                        StatChip(title: L("候选文件", "Candidates"), value: "\(stats.candidateFiles)")
                        StatChip(title: L("S2 读取", "S2 read"), value: Fmt.bytes(Double(stats.s2BytesRead)))
                        StatChip(title: L("S3 读取", "S3 read"), value: Fmt.bytes(Double(stats.s3BytesRead)))
                        StatChip(title: L("重复组", "Groups"), value: "\(model.groups.count)")
                        StatChip(title: L("可回收", "Reclaimable"),
                                 value: Fmt.bytes(Double(stats.reclaimableBytes)),
                                 tint: Color(nsColor: .systemGreen))
                        Spacer(minLength: 0)
                        Text(L("耗时 \(stats.elapsedMs) ms · 跳过 iCloud 占位 \(stats.skippedUbiquitous) · 读失败 \(stats.skippedUnreadable)",
                               "\(stats.elapsedMs) ms · \(stats.skippedUbiquitous) iCloud placeholders skipped · \(stats.skippedUnreadable) read failures"))
                            .font(.caption2)
                            .foregroundStyle(.tertiary)
                            .lineLimit(1)
                    }
                }
            }
        }
    }

    // MARK: 扫描中

    private var scanningCard: some View {
        PanelCard(padding: DS.md) {
            VStack(alignment: .leading, spacing: DS.sm) {
                HStack(spacing: DS.md) {
                    ProgressView().controlSize(.small)
                    Text(stageTitle)
                        .font(.callout.weight(.medium))
                    Spacer()
                    if model.progress.stage != .enumerating, model.progress.stageTotal > 0 {
                        ProgressView(value: Double(model.progress.stageDone),
                                     total: Double(max(1, model.progress.stageTotal)))
                            .frame(width: 160)
                    }
                }
                Text(progressDetail)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
                    .truncationMode(.middle)
            }
        }
    }

    private var stageTitle: String {
        switch model.progress.stage {
        case .enumerating: return L("S1 大小分组", "S1 · Size grouping")
        case .fingerprint: return L("S2 首尾指纹", "S2 · Head/tail fingerprint")
        case .verifying: return L("S3 全量确认", "S3 · Full-file verification")
        case .done: return L("扫描完成", "Scan complete")
        }
    }

    private var progressDetail: String {
        let p = model.progress
        let head = L("已扫 \(p.scannedFiles) 个文件 · 候选 \(p.candidateFiles) · 已读 \(Fmt.bytes(Double(p.readBytes)))",
                     "Scanned \(p.scannedFiles) files · \(p.candidateFiles) candidates · \(Fmt.bytes(Double(p.readBytes))) read")
        if p.stage == .enumerating || p.stage == .done { return head }
        let phase = L("阶段 \(p.stageDone)/\(p.stageTotal)", "stage \(p.stageDone)/\(p.stageTotal)")
        let path = p.currentPath.isEmpty ? "" : " · " + (p.currentPath as NSString).lastPathComponent
        return head + " · " + phase + path
    }

    // MARK: 结果

    @ViewBuilder
    private var content: some View {
        switch model.phase {
        case .idle:
            EmptyStateView(icon: "doc.on.doc",
                           title: L("按需查找重复大文件", "Find Duplicate Large Files On Demand"),
                           message: L("点击「开始查找」后才会读取文件内容；平时零常驻、不进启动路径。只处理大于 1MB 的普通文件，硬链接/稀疏文件/iCloud 占位文件都有专门处理。",
                                      "Nothing is read until you press Find Duplicates. No background work at rest. Only regular files over 1MB; hard links, sparse files and iCloud placeholders are handled explicitly."),
                           actionTitle: L("开始查找", "Find Duplicates")) {
                model.start(root: root)
            }
            .frame(maxHeight: .infinity)
        case .scanning:
            EmptyStateView(icon: "hourglass",
                           title: L("正在按需扫描…", "Scanning on demand…"),
                           message: L("可继续使用其他分区；点上方「取消」随时停止，不会保留半份结果。",
                                      "You can keep using other sections. Cancel anytime; no partial results are kept."))
                .frame(maxHeight: .infinity)
        case .cancelled:
            EmptyStateView(icon: "stop.circle",
                           title: L("扫描已取消", "Scan Cancelled"),
                           message: L("已停止且未保留部分结果。可重新查找或换一个目录。",
                                      "Stopped without keeping partial results. Try again or pick another folder."),
                           actionTitle: L("重新查找", "Scan Again")) {
                model.start(root: root)
            }
            .frame(maxHeight: .infinity)
        case .failed:
            EmptyStateView(icon: "exclamationmark.triangle",
                           title: L("查找未完成", "Scan Not Completed"),
                           message: model.errorText ?? L("请重试或换一个目录。", "Try again or pick another folder."),
                           actionTitle: L("重新查找", "Scan Again")) {
                model.start(root: root)
            }
            .frame(maxHeight: .infinity)
        case .done:
            if model.groups.isEmpty {
                EmptyStateView(icon: "checkmark.circle",
                               title: L("没有发现重复大文件", "No Duplicate Large Files"),
                               message: L("已按三级漏斗确认：没有 >1MB 且内容完全相同的副本。可换一个目录再查。",
                                          "The 3-stage funnel found no byte-identical copies over 1MB. Try another folder."),
                               actionTitle: L("重新查找", "Scan Again")) {
                    model.start(root: root)
                }
                .frame(maxHeight: .infinity)
            } else {
                groupList
            }
        }
    }

    private var groupList: some View {
        ScrollView {
            LazyVStack(spacing: DS.md) {
                ForEach(model.groups) { group in
                    groupCard(group)
                }
            }
            .padding(.bottom, DS.xs)
        }
        .frame(maxHeight: .infinity)
    }

    private func groupCard(_ group: DedupGroup) -> some View {
        VStack(spacing: 0) {
            HStack(spacing: DS.sm) {
                Image(systemName: "square.on.square")
                    .font(.system(size: 11))
                    .foregroundStyle(Color.accentColor)
                Text(L("\(group.files.count) 个副本 · 每个 \(Fmt.bytes(Double(group.size)))",
                       "\(group.files.count) copies · \(Fmt.bytes(Double(group.size))) each"))
                    .font(.callout.weight(.medium))
                    .monospacedDigit()
                if group.distinctInodes < group.files.count {
                    badge(L("含硬链接", "hard links"), tint: .secondary)
                }
                Spacer()
                Text(L("可回收 \(Fmt.bytes(Double(group.reclaimable)))",
                       "\(Fmt.bytes(Double(group.reclaimable))) reclaimable"))
                    .font(.callout.weight(.semibold))
                    .monospacedDigit()
                    .foregroundStyle(Color(nsColor: .systemGreen))
            }
            .padding(.horizontal, DS.md)
            .padding(.vertical, DS.sm)

            ForEach(Array(group.files.enumerated()), id: \.element.id) { index, file in
                if index > 0 {
                    Rectangle().fill(DS.divider).frame(height: DS.hairline)
                }
                fileRow(group: group, file: file)
            }
        }
        .cardSurface(padding: nil)
    }

    private func fileRow(group: DedupGroup, file: DedupFile) -> some View {
        let isKept = file.path == group.keepPath
        return HStack(spacing: DS.sm) {
            Toggle("", isOn: Binding(
                get: { model.selected.contains(file.path) },
                set: { _ in model.toggle(file.path) }
            ))
            .labelsHidden()
            .toggleStyle(.checkbox)
            .disabled(model.isTrashing)

            Image(systemName: "doc.fill")
                .font(.system(size: 11))
                .foregroundStyle(.secondary)

            VStack(alignment: .leading, spacing: 1) {
                Text((file.path as NSString).lastPathComponent)
                    .font(.callout)
                    .lineLimit(1)
                Text(file.path)
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .help(file.path)
            }
            Spacer(minLength: DS.sm)

            VStack(alignment: .trailing, spacing: 1) {
                Text(Fmt.bytes(Double(file.allocated)))
                    .font(.system(size: 12, weight: .medium))
                    .monospacedDigit()
                Text(DedupDate.text(file.mtime))
                    .font(.system(size: 10))
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
            }
            .frame(width: 110, alignment: .trailing)

            Group {
                if isKept {
                    badge(L("推荐保留", "Keep"), tint: Color.accentColor)
                } else if file.extraBytes == 0 {
                    badge(L("硬链接 · 0 额外", "Hard link · 0 extra"), tint: .secondary)
                } else {
                    badge(L("可回收 \(Fmt.bytes(Double(file.extraBytes)))",
                            "\(Fmt.bytes(Double(file.extraBytes))) free"),
                          tint: Color(nsColor: .systemGreen))
                }
            }
            .frame(width: 128, alignment: .leading)
        }
        .padding(.horizontal, DS.md)
        .padding(.vertical, DS.xs)
        .frame(minHeight: 40)
        .contextMenu {
            Button(L("在 Finder 中显示", "Reveal in Finder")) {
                NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: file.path)])
            }
        }
    }

    private func badge(_ text: String, tint: Color) -> some View {
        Text(text)
            .font(.system(size: 9.5, weight: .medium))
            .foregroundStyle(tint)
            .padding(.horizontal, 6)
            .padding(.vertical, 1.5)
            .background(tint.opacity(0.12), in: Capsule())
            .lineLimit(1)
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
                Text(L("已选 \(model.selectedCount) 项", "\(model.selectedCount) selected")
                     + " · " + Fmt.bytes(Double(model.selectedBytes)))
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
                    .lineLimit(1)
            }
            Spacer(minLength: DS.sm)
            Button(L("恢复推荐", "Recommended")) { model.resetSelection() }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .disabled(model.isTrashing)
            Button(L("全选", "Select All")) { model.selectAll() }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .disabled(model.isTrashing)
            Button(L("移入废纸篓…", "Move to Trash…")) {
                confirmPresented = true
            }
            .buttonStyle(.borderedProminent)
            .tint(Color(nsColor: .systemRed))
            .disabled(model.selected.isEmpty || model.isTrashing)
            .fixedSize()
        }
    }
}

private enum DedupDate {
    private static let formatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd HH:mm"
        return formatter
    }()

    static func text(_ date: Date) -> String {
        formatter.string(from: date)
    }
}