import AppKit
import SwiftUI

// MARK: - 卸载分区 · 疑似残留（孤儿）子视图
//
// 与「应用」子页共用一个分区入口（不新增第 5 分区）。信任模型照搬卸载：
// 首次进入自动扫描（之后由用户显式重扫）→ 阶段一先出分级列表、阶段二后台补体积 →
// 全路径 + 体积 → 勾选（默认只勾高置信组）→ 二次确认 → 系统废纸篓。
//
// 轻量化与诚实性：
//   · 无常驻 timer；进度只由 Scanner 的 onUpdate/onProgress 驱动；
//   · 低置信度分组默认折叠；任意分组默认最多渲染前 500 行，其余按需追加；
//   · 体积回填不重排列表；行不会在用户眼前跳；
//   · 阶段一停止 = 未收集到结果（回空态）；阶段二停止 = 保留条目与已算体积，横幅写清 N/M；
//   · 离开分区即取消在途扫描并释放结果与勾选（leaveSection）。

/// 阶段二停止时保留的进度：总条数与已完成体积的条数（横幅与界面必须一致）。
struct OrphanStopSummary: Equatable {
    let total: Int
    let sized: Int
}

final class OrphanViewModel: ObservableObject {
    /// 单组默认渲染行数 / 每次「显示其余 N 项」追加行数。
    static let revealStep = 500

    @Published private(set) var scan: OrphanScan?
    @Published private(set) var hasScanned = false
    @Published private(set) var isScanning = false
    @Published private(set) var progressText = ""
    /// 扫描失败的人话标题；系统原文放在 errorDetail 里折叠显示。
    @Published private(set) var errorText: String?
    @Published private(set) var errorDetail: String?
    @Published private(set) var noticeText: String?
    @Published private(set) var selectedIds: Set<String> = []
    @Published private(set) var isTrashing = false
    /// 最近一次移入废纸篓的逐项失败（≥1 项成功时仍保留，用于 warning 横幅）。
    @Published private(set) var trashReport: TrashReport?
    @Published var showTrashFailures = false
    @Published private(set) var stopped = false
    /// 阶段二停止后保留的 N/M；阶段一停止时保持 nil（此时没有结果）。
    @Published private(set) var stopSummary: OrphanStopSummary?
    @Published private(set) var lowExpanded = false
    /// 各组已渲染行数（默认前 500，按需追加）。
    @Published private(set) var revealedHigh = OrphanViewModel.revealStep
    @Published private(set) var revealedLow = OrphanViewModel.revealStep
    /// 本轮扫描开始时间（进度卡显示「已用 Ns」；无 timer，随进度刷新）。
    @Published private(set) var scanStartedAt: Date?

    private let scanner = OrphanScanner()
    private var lastProgressUpdate = Date.distantPast
    private var lastProgressName = ""
    private var didAutoScan = false
    /// 验收计时（OTTER_UI_TIMING=1）：列表注入时间 → 第一行渲染的耗时写进统一日志。
    private var fixtureLoadedAt: CFAbsoluteTime?
    private var firstRowLogged = false

    var isBusy: Bool { isScanning || isTrashing }
    var highItems: [OrphanItem] { scan?.high ?? [] }
    var lowItems: [OrphanItem] { scan?.low ?? [] }
    var phase: OrphanScanPhase { scan?.phase ?? .finding }
    var isSizing: Bool { isScanning && phase == .sizing }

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
        errorDetail = nil
        noticeText = nil
        selectedIds = []
        trashReport = nil
        showTrashFailures = false
        stopped = false
        stopSummary = nil
        lowExpanded = false
        revealedHigh = Self.revealStep
        revealedLow = Self.revealStep
        scanStartedAt = nil
        didAutoScan = false
        lastProgressName = ""
    }

    /// 首次进入「疑似残留」子页自动扫描一次（只在本分区会话内自动一次；
    /// 离开分区后重置，重进时再自动一次，用户不再需要先点「扫描」）。
    func autoScanIfNeeded() {
        guard !didAutoScan else { return }
        didAutoScan = true
        guard !hasScanned, !isScanning, !isTrashing else { return }
        scanOrphans()
    }

    // MARK: 扫描

    func scanOrphans() {
        guard !isScanning, !isTrashing else { return }
        isScanning = true
        stopped = false
        stopSummary = nil
        errorText = nil
        errorDetail = nil
        noticeText = nil
        trashReport = nil
        showTrashFailures = false
        lowExpanded = false
        revealedHigh = Self.revealStep
        revealedLow = Self.revealStep
        scanStartedAt = Date()
        progressText = L("正在查找候选目录…", "Finding candidate folders…")
        lastProgressUpdate = Date.distantPast
        lastProgressName = ""
        scanner.scan(onProgress: { [weak self] _, name in
            guard let self = self, self.isScanning else { return }
            // 进度节流：文件系统回调可能非常密集，200ms 更新一次即可。
            let now = Date()
            guard now.timeIntervalSince(self.lastProgressUpdate) > 0.2 else { return }
            self.lastProgressUpdate = now
            self.lastProgressName = name
        }, onUpdate: { [weak self] partial in
            guard let self = self, self.isScanning else { return }
            self.apply(partial)
        }, completion: { [weak self] result in
            guard let self = self else { return }
            // 取消后 completion 不会被投递；这里只处理真实完成。
            self.isScanning = false
            self.scanStartedAt = nil
            self.progressText = ""
            switch result {
            case .success(let scan):
                self.apply(scan)
                // 默认只勾选高置信组：低置信度疑似系统目录必须用户主动勾。
                self.selectedIds = Self.defaultSelection(scan)
                if scan.items.isEmpty {
                    self.noticeText = L("没有发现疑似孤儿残留。", "No suspected orphaned folders found.")
                }
            case .failure(let error):
                self.errorText = FailureText.scanFailureTitle(error.localizedDescription)
                self.errorDetail = error.localizedDescription
            }
        })
    }

    /// 停止语义（契约）：
    /// - 阶段一（未开始补体积）停止：丢弃半成品，明示「未收集到结果」回空态；
    /// - 阶段二停止：保留已收集条目与已算体积，横幅写「N 项中已完成 M 项」。
    func cancelScan() {
        guard isScanning else { return }
        scanner.cancel()
        isScanning = false
        stopped = true
        scanStartedAt = nil
        progressText = ""
        if let partial = scan, partial.phase == .sizing {
            hasScanned = true
            selectedIds = Self.defaultSelection(partial)
            stopSummary = OrphanStopSummary(total: partial.items.count, sized: partial.sizedCount)
        } else {
            scan = nil
            hasScanned = false
            selectedIds = []
            stopSummary = nil
        }
    }

    private func apply(_ partial: OrphanScan) {
        scan = partial
        hasScanned = true
        switch partial.phase {
        case .finding:
            progressText = L("正在查找候选 · 已发现 \(partial.items.count) 项",
                             "Finding candidates · \(partial.items.count) found")
        case .sizing:
            let suffix = lastProgressName.isEmpty ? "" : " · \(lastProgressName)"
            progressText = L("正在统计体积 \(partial.sizedCount)/\(partial.items.count)\(suffix)",
                             "Sizing \(partial.sizedCount)/\(partial.items.count)\(suffix)")
        case .done:
            progressText = ""
        }
    }

    // MARK: 验收 fixture（只显式设置环境变量时生效）
    //
    // OTTER_ORPHANS_FIXTURE=1500 时注入 1500 条合成结果（低置信 1300），
    // 不跑真实扫描、不碰真实文件目录，只用于压测千级列表首帧/滚动/全选。
    // 合成路径固定在 /tmp/otter-orphans-ui-fixture，删除测试前由脚本建同名目录即可。
    func loadAcceptanceFixture(total requested: Int) {
        guard !isScanning, !hasScanned else { return }
        let total = max(1, min(requested, 5000))
        let lowCount = min(total, 1300)
        let highCount = total - lowCount
        let kinds = ["cache", "prefs", "data", "logs", "state", "agent"]
        let root = ProcessInfo.processInfo.environment["OTTER_ORPHANS_FIXTURE_ROOT"]
            ?? "/tmp/otter-orphans-ui-fixture"
        var items: [OrphanItem] = []

        func makeItem(_ confidence: OrphanConfidence, _ index: Int) -> OrphanItem {
            let name = confidence == .high
                ? "com.otter.ac4.orphan\(index)"
                : "com.otter.ac4.systemish\(index)"
            let kind = kinds[index % kinds.count]
            let path = root + "/\(confidence.rawValue)/\(name)"
            return OrphanItem(
                id: path,
                path: path,
                kind: kind,
                bytes: Int64((index % 97 + 1) * 1024),
                confidence: confidence,
                evidence: confidence == .low
                    ? L("疑似系统或守护进程占用（系统前缀）", "Looks like a system or daemon folder (system prefix)")
                    : L("匹配不到任何已装应用", "No installed app matches this folder"),
                sized: true
            )
        }

        for index in 0..<highCount { items.append(makeItem(.high, index)) }
        for index in 0..<lowCount { items.append(makeItem(.low, index)) }

        let fixture = OrphanScan(items: items,
                                 installedApps: 17,
                                 scannedDirs: 9,
                                 usedSystemPrefixRule: true,
                                 phase: .done)
        fixtureLoadedAt = CFAbsoluteTimeGetCurrent()
        firstRowLogged = false
        scan = fixture
        hasScanned = true
        stopped = false
        stopSummary = nil
        errorText = nil
        errorDetail = nil
        noticeText = nil
        lowExpanded = false
        revealedHigh = Self.revealStep
        revealedLow = Self.revealStep
        selectedIds = Self.defaultSelection(fixture)
    }

    /// 验收钩子：首行进入渲染时打一条统一日志（仅 OTTER_UI_TIMING=1）。
    func noteFirstRowRendered() {
        guard ProcessInfo.processInfo.environment["OTTER_UI_TIMING"] == "1",
              !firstRowLogged, let started = fixtureLoadedAt else { return }
        firstRowLogged = true
        let ms = (CFAbsoluteTimeGetCurrent() - started) * 1000
        // 统一日志在部分环境下拿不到 app 的输出，验收时直接落一行文件更方便取数。
        let line = String(format: "first_row_ms=%.1f\n", ms)
        try? line.write(toFile: "/tmp/otter-ui-timing.log", atomically: true, encoding: .utf8)
        NSLog("OTTER_UITIME first_row_ms=%.1f", ms)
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

    func toggleLowExpanded() {
        lowExpanded.toggle()
    }

    /// 验收/截图钩子：直接展开低置信度分组（只在显式设置环境变量时调用）。
    func expandLowGroup() {
        lowExpanded = true
    }

    /// 验收钩子：一次选中全部条目（只在显式设置环境变量时调用）。
    func selectAllForAcceptance() {
        guard let scan = scan else { return }
        selectedIds = Set(scan.items.map { $0.id })
    }

    /// 验收钩子：注入一组 TCC 类失败结果，用于核对失败文案/技术细节/设置入口。
    /// 不执行任何真实删除。
    func showAcceptanceFailureBanner() {
        trashReport = TrashReport(moved: 497, failures: [
            "/Users/example/Library/Caches/com.example.protected：（没有访问该诊断报告的权限）",
            "Error Domain=NSCocoaErrorDomain Code=513 \"“com.example.daemon” couldn’t be moved to the Trash because you don’t have permission to access it.\"",
            "/Users/example/Library/Containers/com.example.agent：Operation not permitted",
        ])
        showTrashFailures = false
    }

    // MARK: 按需追加渲染（单组默认前 500 行）

    func revealedCount(_ confidence: OrphanConfidence) -> Int {
        let count = items(confidence).count
        let limit = confidence == .high ? revealedHigh : revealedLow
        return min(count, limit)
    }

    func revealMore(_ confidence: OrphanConfidence) {
        if confidence == .high {
            revealedHigh = min(5000, revealedHigh + Self.revealStep)
        } else {
            revealedLow = min(5000, revealedLow + Self.revealStep)
        }
    }

    // MARK: 选中统计

    func selectedItems() -> [OrphanItem] {
        guard let scan = scan else { return [] }
        return scan.items.filter { selectedIds.contains($0.id) }
    }

    func selectedBytes() -> Int64 {
        selectedItems().reduce(Int64(0)) { $0 + $1.bytes }
    }

    /// 已选但体积还没统计完的项目数（停止扫描后可能出现）。
    var selectedUnsizedCount: Int {
        selectedItems().filter { !$0.sized }.count
    }

    var hasUnsizedResults: Bool {
        !isScanning && (scan?.unsizedCount ?? 0) > 0
    }

    var confirmMessage: String {
        let picked = selectedItems()
        let total = Fmt.bytes(Double(picked.reduce(Int64(0)) { $0 + $1.bytes }))
        var text = L("将把 \(LC(picked.count, "项疑似残留", "suspected item", "suspected items"))（共 \(total)）移入系统废纸篓，可在废纸篓还原。",
                     "Move \(LC(picked.count, "项疑似残留", "suspected item", "suspected items")) (\(total)) to Trash. Restorable from Trash.")
        let unsized = picked.filter { !$0.sized }.count
        if unsized > 0 {
            text += "\n\n" + L("其中 \(unsized) 项体积未统计，显示的总量不含它们。",
                              "\(unsized) of them have no size yet; the total above does not include them.")
        }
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
        errorDetail = nil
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
                               usedSystemPrefixRule: current.usedSystemPrefixRule,
                               phase: current.phase)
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
                let raw = error.localizedDescription
                if FailureText.isPermission(raw) {
                    self.errorText = L("移入废纸篓失败：没有权限", "Move to Trash failed: no permission")
                } else {
                    self.errorText = L("移入废纸篓失败", "Move to Trash failed")
                }
                self.errorDetail = raw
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
            if showsBottomBar { bottomBar }
        }
        .onAppear {
            let env = ProcessInfo.processInfo.environment
            if let raw = env["OTTER_ORPHANS_FIXTURE"], let total = Int(raw), total > 0 {
                model.loadAcceptanceFixture(total: total)
            }
            if env["OTTER_ORPHANS_EXPAND"] == "1" {
                model.expandLowGroup()
            }
            if env["OTTER_ORPHANS_FIXTURE_SELECT_ALL"] == "1" {
                model.selectAllForAcceptance()
            }
            if env["OTTER_ORPHANS_FIXTURE_FAILURES"] == "1" {
                model.showAcceptanceFailureBanner()
            }
            if env["OTTER_ORPHANS_SHOW_CONFIRM"] == "1" {
                // 验收钩子：打开确认弹窗，仍由人/脚本点确认后才真的移入废纸篓。
                DispatchQueue.main.async { ui.confirmTrash = true }
            }
            model.autoScanIfNeeded()
        }
        .alert(L("确认移入废纸篓？", "Move to Trash?"), isPresented: $ui.confirmTrash) {
            Button(L("取消", "Cancel"), role: .cancel) {}
            Button(L("移入废纸篓", "Move to Trash"), role: .destructive) { model.trashSelected() }
        } message: {
            Text(model.confirmMessage)
        }
    }

    private var showsBottomBar: Bool {
        model.isScanning || model.isTrashing
            || (model.hasScanned && !(model.scan?.items.isEmpty ?? true))
    }

    // MARK: 横幅

    @ViewBuilder
    private var banners: some View {
        VStack(spacing: DS.sm) {
            if let error = model.errorText {
                let permission = FailureText.isPermission(model.errorDetail ?? error)
                VStack(alignment: .leading, spacing: DS.xs) {
                    StatusBanner(kind: .error,
                                 title: error,
                                 message: permission
                                     ? L("需要「完全磁盘访问权限」后重试；列表与已找到的结果仍在。",
                                         "Retry after granting Full Disk Access; the list and found results stay.")
                                     : nil,
                                 actionTitle: permission
                                     ? L("打开系统设置", "Open System Settings")
                                     : L("重新扫描", "Rescan")) {
                        if permission {
                            FailureText.openFullDiskAccessSettings()
                        } else {
                            model.scanOrphans()
                        }
                    }
                    if let detail = model.errorDetail {
                        TechnicalDetailDisclosure(text: detail)
                    }
                }
            }
            if let notice = model.noticeText {
                StatusBanner(kind: .success, title: notice)
            }
            if model.stopped && !model.isScanning {
                if let summary = model.stopSummary {
                    StatusBanner(kind: .info,
                                 title: L("扫描已停止", "Scan stopped"),
                                 message: L("\(summary.total) 项中已完成 \(summary.sized) 项体积统计；未完成体积的显示为「—」。可以继续查看、清理或继续扫描。",
                                            "\(summary.sized) of \(summary.total) sizes finished; unfinished ones show \"—\". Review, clean, or rescan."),
                                 actionTitle: L("继续扫描", "Rescan")) { model.scanOrphans() }
                } else {
                    StatusBanner(kind: .info,
                                 title: L("扫描已停止", "Scan stopped"),
                                 message: L("未收集到结果。", "Nothing was collected."),
                                 actionTitle: L("继续扫描", "Rescan")) { model.scanOrphans() }
                }
            }
            if let report = model.trashReport, !report.failures.isEmpty {
                VStack(alignment: .leading, spacing: DS.sm) {
                    StatusBanner(kind: .warning,
                                 title: L("已移入 \(report.moved) 项，\(report.failures.count) 项未能移动",
                                          "Moved \(report.moved), \(report.failures.count) failed"),
                                 message: model.showTrashFailures
                                     ? nil
                                     : L("这些项目仍在原处，未被删除。可以重试；若反复失败，多为缺少「完全磁盘访问权限」。",
                                         "These items are still in place and were not deleted. Retry; repeated failures usually mean Full Disk Access is missing."),
                                 actionTitle: model.showTrashFailures
                                     ? L("收起原因", "Hide reasons")
                                     : L("查看原因", "Show reasons")) {
                        model.showTrashFailures.toggle()
                    }
                    if model.showTrashFailures {
                        TrashFailureDetail(failures: report.failures)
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
            VStack(spacing: DS.md) {
                scanningCard
                    .padding(.horizontal, DS.pageInset)
                if let scan = model.scan, !scan.items.isEmpty {
                    resultList
                } else {
                    skeletonPreview
                }
            }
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
            resultList
        }
    }

    /// 开始扫描、还没出第一批候选前的占位。
    private var skeletonPreview: some View {
        VStack(alignment: .leading, spacing: DS.sm) {
            SkeletonList(rows: 7)
            Text(L("正在枚举 ~/Library 的约定目录…", "Enumerating the conventional ~/Library folders…"))
                .font(.caption2)
                .foregroundStyle(.tertiary)
                .padding(.horizontal, DS.pageInset)
            Spacer(minLength: 0)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.top, DS.xs)
    }

    /// 扫描中的进度卡：阶段、已用时间、体积进度、停止。
    private var scanningCard: some View {
        PanelCard {
            HStack(alignment: .top, spacing: DS.md) {
                ProgressView().controlSize(.small).padding(.top, 2)
                VStack(alignment: .leading, spacing: 5) {
                    HStack(spacing: DS.sm) {
                        Text(model.phase == .sizing
                             ? L("正在统计体积…", "Sizing folders…")
                             : L("正在查找候选目录…", "Finding candidate folders…"))
                            .font(.callout.weight(.medium))
                        Spacer(minLength: DS.sm)
                        if let started = model.scanStartedAt {
                            Text(L("已用 \(Int(Date().timeIntervalSince(started)))s",
                                   "\(Int(Date().timeIntervalSince(started)))s"))
                                .font(.caption)
                                .monospacedDigit()
                                .foregroundStyle(.tertiary)
                        }
                        Button(L("停止", "Stop")) { model.cancelScan() }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                    }
                    if model.phase == .sizing, let scan = model.scan, !scan.items.isEmpty {
                        ProgressView(value: Double(scan.sizedCount),
                                     total: Double(max(1, scan.items.count)))
                            .progressViewStyle(.linear)
                            .controlSize(.small)
                    }
                    Text(model.progressText.isEmpty
                         ? L("正在枚举 ~/Library 的约定目录…", "Enumerating the conventional ~/Library folders…")
                         : model.progressText)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Text(L("列表先出现、体积随后补齐；停止后已找到的结果会保留。",
                           "The list appears first and sizes fill in; stopping keeps what was found."))
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
    }

    private var resultList: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: DS.md) {
                summaryLine
                if !model.highItems.isEmpty {
                    groupCard(.high)
                }
                if !model.lowItems.isEmpty {
                    groupCard(.low)
                }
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

    private var summaryLine: some View {
        HStack(alignment: .firstTextBaseline, spacing: DS.xl) {
            StatChip(title: L("疑似残留", "Suspected"), value: "\(model.scan?.items.count ?? 0)")
            StatChip(title: L("高置信", "High"), value: "\(model.highItems.count)", tint: Color(nsColor: .systemOrange))
            StatChip(title: L("低置信", "Low"), value: "\(model.lowItems.count)", tint: .secondary)
            StatChip(title: L("合计", "Total"), value: Fmt.bytes(Double(model.scan?.totalBytes ?? 0)))
            Spacer()
            VStack(alignment: .trailing, spacing: 1) {
                Text(L("已安装应用 \(model.scan?.installedApps ?? 0) 个 · 已扫描 \(model.scan?.scannedDirs ?? 0) 个目录",
                       "\(model.scan?.installedApps ?? 0) installed apps · \(model.scan?.scannedDirs ?? 0) folders scanned"))
                    .font(.caption)
                    .foregroundStyle(.tertiary)
                    .lineLimit(1)
                if model.isScanning && !(model.scan?.isFullySized ?? true) {
                    Text(L("体积计算中…", "Calculating sizes…"))
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                } else if model.hasUnsizedResults {
                    Text(L("部分项目体积未统计", "Some sizes not computed yet"))
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                }
            }
        }
    }

    // MARK: 分组卡片

    private func groupCard(_ confidence: OrphanConfidence) -> some View {
        let items = model.items(confidence)
        guard !items.isEmpty else { return AnyView(EmptyView()) }
        let revealed = model.revealedCount(confidence)
        let visible = Array(items.prefix(revealed))
        let remaining = items.count - visible.count
        let isLow = confidence == .low

        return AnyView(
            VStack(alignment: .leading, spacing: 0) {
                HStack(spacing: DS.sm) {
                    Toggle("", isOn: Binding(
                        get: { model.isGroupSelected(confidence) },
                        set: { _ in model.toggleGroup(confidence) }
                    ))
                    .toggleStyle(.checkbox)
                    .labelsHidden()

                    if isLow {
                        Button {
                            model.toggleLowExpanded()
                        } label: {
                            HStack(spacing: DS.xs) {
                                Image(systemName: model.lowExpanded ? "chevron.down" : "chevron.right")
                                    .font(.system(size: 9, weight: .semibold))
                                    .foregroundStyle(.secondary)
                                    .frame(width: 12, height: 16)
                                Text(L("低置信度", "Low confidence"))
                                    .font(.callout.weight(.semibold))
                            }
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    } else {
                        Text(L("高置信度", "High confidence"))
                            .font(.callout.weight(.semibold))
                    }

                    Text(LC(items.count, "项", "item", "items"))
                        .font(.caption)
                        .foregroundStyle(.tertiary)
                    Spacer(minLength: DS.sm)
                    Text(groupBytesLabel(items))
                        .font(.system(size: 12, weight: .semibold))
                        .monospacedDigit()
                        .foregroundStyle(model.isGroupSelected(confidence) ? Color.primary : Color.secondary)
                }
                .padding(.horizontal, DS.md)
                .padding(.vertical, 9)
                .background(DS.fill)

                if isLow {
                    HStack(spacing: DS.xs) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .font(.system(size: 9))
                            .foregroundStyle(Color(nsColor: .systemOrange))
                        Text(L("疑似系统或守护进程目录，默认不勾选；勾选后请逐项确认。",
                               "Likely system or daemon folders; unchecked by default. Review before selecting."))
                            .font(.caption2)
                            .foregroundStyle(.tertiary)
                            .lineLimit(2)
                        Spacer(minLength: 0)
                    }
                    .padding(.horizontal, DS.md)
                    .padding(.bottom, 7)
                    .background(DS.fill)
                }

                if !isLow || model.lowExpanded {
                    Rectangle().fill(DS.divider).frame(height: DS.hairline)
                    // LazyVStack：任意规模只构建视口内行；默认最多前 500 行，其余按需追加。
                    LazyVStack(spacing: 0) {
                        ForEach(Array(visible.enumerated()), id: \.element.id) { index, item in
                            if index > 0 {
                                Rectangle().fill(DS.divider).frame(height: DS.hairline)
                            }
                            orphanRow(item)
                        }
                    }
                    if remaining > 0 {
                        Rectangle().fill(DS.divider).frame(height: DS.hairline)
                        revealMoreRow(confidence, remaining: remaining)
                    }
                }
            }
            .cardSurface(padding: nil)
        )
    }

    /// 组头体积：体积还在回填时显示「体积计算中…」，不显示会跳变的合计。
    private func groupBytesLabel(_ items: [OrphanItem]) -> String {
        if model.isScanning && items.contains(where: { !$0.sized }) {
            return L("体积计算中…", "Calculating size…")
        }
        let bytes = items.reduce(Int64(0)) { $0 + $1.bytes }
        return Fmt.bytes(Double(bytes))
    }

    private func revealMoreRow(_ confidence: OrphanConfidence, remaining: Int) -> some View {
        HStack {
            Spacer(minLength: 0)
            Button {
                model.revealMore(confidence)
            } label: {
                Text(L("显示其余 \(remaining) 项", "Show the remaining \(remaining) items"))
                    .font(.caption.weight(.medium))
                    .foregroundStyle(Color.accentColor)
            }
            .buttonStyle(.plain)
            Spacer(minLength: 0)
        }
        .padding(.vertical, 8)
        .contentShape(Rectangle())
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
            }
            Spacer(minLength: DS.sm)
            sizeLabel(item)
        }
        .onAppear { model.noteFirstRowRendered() }
        .padding(.horizontal, DS.md)
        .padding(.vertical, 6)
        .contentShape(Rectangle())
        .onTapGesture { model.toggle(item) }
        .contextMenu {
            Button(L("在 Finder 中显示", "Reveal in Finder")) {
                NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: item.path)])
            }
            Button(L("复制路径", "Copy Path")) {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(item.path, forType: .string)
            }
        }
    }

    @ViewBuilder
    private func sizeLabel(_ item: OrphanItem) -> some View {
        if item.sized {
            Text(Fmt.bytes(Double(item.bytes)))
                .font(.system(size: 11, design: .monospaced))
                .monospacedDigit()
                .foregroundStyle(.secondary)
        } else if model.isScanning {
            Text(L("计算中…", "Calculating…"))
                .font(.system(size: 10, weight: .medium))
                .foregroundStyle(.tertiary)
        } else {
            Text("—")
                .font(.system(size: 11, design: .monospaced))
                .foregroundStyle(.tertiary)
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
            if model.isTrashing {
                ProgressView().controlSize(.small)
                Text(L("正在移入废纸篓…", "Moving to Trash…"))
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            } else if showSummary {
                Text(summaryText)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
                    .lineLimit(1)
                    .truncationMode(.tail)
            }
            Spacer(minLength: DS.sm)
            if model.isScanning {
                Button(L("扫描中…", "Scanning…")) {}
                    .buttonStyle(.borderedProminent)
                    .disabled(true)
                    .fixedSize()
                    .layoutPriority(1)
            } else {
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

    private var summaryText: String {
        if model.isScanning {
            return L("正在扫描 · 已发现 \(model.scan?.items.count ?? 0) 项",
                     "Scanning · \(model.scan?.items.count ?? 0) found")
        }
        let unsized = model.selectedUnsizedCount
        let base = L("已选 \(model.selectedIds.count) 项", "\(model.selectedIds.count) selected")
            + " · " + Fmt.bytes(Double(model.selectedBytes()))
        return unsized > 0
            ? base + L("（另 \(unsized) 项未统计）", " (\(unsized) unsized)")
            : base
    }
}
