import SwiftUI
import AppKit

// MARK: - 卸载分区（ViewModel）
//
// 轻量化约束（相对旧版的关键差异）：
//   · 进入分区**不自动扫描**：只展示会话内缓存的应用/体积，或空态 +「扫描」按钮；
//   · 体积在后台逐行计算、可取消、按 app 会话内缓存；「重算体积」显式重来；
//   · 图标加载后进内存，离开分区调用 `leaveSection()` 释放（旧版只增不清）；
//   · 残留扫描只在用户选中应用时执行；离开分区丢弃选中与扫描结果；
//   · 不新增任何常驻 timer / 后台任务 / 磁盘缓存。
final class UninstallViewModel: ObservableObject {
    enum SortMode: String, CaseIterable, Identifiable {
        case nameAsc, nameDesc, sizeDesc
        var id: String { rawValue }
        var label: String {
            switch self {
            case .nameAsc: return L("名称 A→Z", "Name A→Z")
            case .nameDesc: return L("名称 Z→A", "Name Z→A")
            case .sizeDesc: return L("体积大→小", "Size Largest")
            }
        }
    }

    // MARK: 应用列表

    @Published private(set) var apps: [AppItem] = []
    @Published private(set) var hasLoadedApps = false
    @Published private(set) var isLoadingApps = false
    @Published private(set) var appError: String?

    @Published var query: String = ""
    @Published var sortMode: SortMode = .nameAsc

    // MARK: 体积（后台逐行 + 会话内缓存）

    @Published private(set) var sizes: [String: Int64] = [:]
    /// 来自跨会话缓存（mtime 未变）的体积；行内标「缓存」，不当作实时计算值。
    @Published private(set) var cachedSizeIds: Set<String> = []
    @Published private(set) var isComputingSizes = false
    @Published private(set) var sizeStatus: String = ""
    /// 用户主动停止体积计算后，把「已停止计算体积」状态保留到下一次计算。
    @Published private(set) var sizeStopped = false

    // MARK: 选中应用 / 残留

    @Published private(set) var selectedAppId: String?
    @Published private(set) var scans: [String: UninstallScan] = [:]
    @Published private(set) var isScanning = false
    @Published private(set) var selectedIds: Set<String> = []
    @Published private(set) var expandedKinds: Set<String> = []
    @Published private(set) var isTrashing = false
    @Published private(set) var errorText: String?
    /// 系统原文只放在「技术细节」折叠区；主文案只用人话。
    @Published private(set) var errorDetail: String?
    @Published private(set) var noticeText: String?
    /// 最近一次卸载的逐项结果：仅在「部分失败」时保留，用于 warning 横幅与原因展开。
    @Published private(set) var trashReport: TrashReport?
    @Published var showTrashFailures = false
    /// 确认弹窗内的「应用正在运行」警示（点开确认时按 bundleId 现查，不常驻轮询）。
    @Published private(set) var runningAppWarning: String?

    // MARK: 图标（离开分区即释放）

    @Published private(set) var icons: [String: NSImage] = [:]
    private var iconEpoch = 0

    private var didAutoScan = false
    private var autoSelectPending = false
    private let sizeCache = UninstallSizeCache()

    private let sizeLock = NSLock()
    private var sizeGeneration = 0

    var serviceReady: Bool { Services.shared.uninstall != nil }
    var isBusy: Bool { isLoadingApps || isScanning || isTrashing }

    // MARK: 完全磁盘访问预检（本会话只探一次）

    @Published private(set) var fullDiskAccess: FullDiskAccessStatus = .unknown
    @Published private(set) var fdaBannerDismissed = false
    private var didProbeFDA = false

    var showsFDABanner: Bool { fullDiskAccess == .denied && !fdaBannerDismissed }

    /// 进入卸载分区 / 首次删除前调用；结果缓存在本会话，重开 App 才会再探测。
    func probeFullDiskAccessIfNeeded() {
        guard !didProbeFDA else { return }
        didProbeFDA = true
        fullDiskAccess = FullDiskAccessProbe.status()
    }

    func dismissFDABanner() {
        fdaBannerDismissed = true
    }
    var selectedApp: AppItem? { apps.first { $0.id == selectedAppId } }
    var currentScan: UninstallScan? { selectedAppId.flatMap { scans[$0] } }

    // MARK: 生命周期

    /// 首次进入卸载分区自动枚举应用（顶层只读，很轻）：首屏不再要求先点「扫描应用」。
    /// 应用列表与体积在会话内缓存；离开分区不清空，重进直接可用。
    func autoLoadIfNeeded() {
        guard !hasLoadedApps, !isLoadingApps, !isTrashing, serviceReady else { return }
        scanApps()
    }

    /// 验收钩子：OTTER_AUTO_SCAN=uninstall 时进页面自动枚举 + 选中第一个应用扫描残留。
    /// 正常使用不自动扫描，首屏保持「未扫描」引导。
    func autoScanIfRequested() {
        guard !didAutoScan,
              ProcessInfo.processInfo.environment["OTTER_AUTO_SCAN"] == "uninstall" else { return }
        didAutoScan = true
        if hasLoadedApps {
            if let first = filteredApps.first { select(first) }
        } else {
            autoSelectPending = true
            scanApps()
        }
    }

    /// 离开分区 / 窗口关闭：释放图标、取消体积任务、丢弃选中与残留扫描结果。
    /// 保留应用列表与体积缓存（会话内缓存，避免每次进页重复枚举/递归）。
    func leaveSection() {
        cancelSizePass()
        // 离开分区补最后一次写盘（节流窗口内可能还有未落盘的体积）。
        sizeCache.flushIfNeeded(force: true)
        releaseIcons()
        clearSelection()
        scans = [:]
        errorText = nil
        errorDetail = nil
        noticeText = nil
        trashReport = nil
        showTrashFailures = false
        runningAppWarning = nil
        autoSelectPending = false
    }

    func retryService() {
        objectWillChange.send()
        if serviceReady {
            scanApps()
        } else {
            appError = L("服务仍未就绪。", "Service is still not ready.")
        }
    }

    // MARK: 应用列表 / 体积

    func scanApps(forceSizes: Bool = false) {
        guard let service = Services.shared.uninstall else {
            appError = L("卸载服务未就绪。", "Uninstall service is not ready.")
            return
        }
        guard !isLoadingApps, !isTrashing else { return }
        isLoadingApps = true
        appError = nil
        noticeText = nil
        service.listApps { [weak self] result in
            DispatchQueue.main.async {
                guard let self = self else { return }
                self.isLoadingApps = false
                switch result {
                case .success(let list):
                    self.apps = list
                    self.hasLoadedApps = true
                    let ids = Set(list.map { $0.id })
                    self.sizes = self.sizes.filter { ids.contains($0.key) }
                    self.cachedSizeIds = self.cachedSizeIds.filter { ids.contains($0) }
                    self.scans = self.scans.filter { ids.contains($0.key) }
                    if let selected = self.selectedAppId, !ids.contains(selected) {
                        self.clearSelection()
                    }
                    self.computeSizes(force: forceSizes)
                    if self.autoSelectPending, let first = self.filteredApps.first {
                        self.autoSelectPending = false
                        self.select(first)
                    }
                case .failure(let error):
                    self.appError = L("加载应用列表失败：\(error.localizedDescription)",
                                      "Failed to load apps: \(error.localizedDescription)")
                }
            }
        }
    }

    /// 「重算体积」：清空本会话体积缓存后重新逐行计算。
    func refreshSizes() {
        guard !apps.isEmpty else { return }
        computeSizes(force: true)
    }

    func cancelSizePass() {
        sizeLock.lock()
        sizeGeneration += 1
        sizeLock.unlock()
        guard isComputingSizes else { return }
        isComputingSizes = false
        sizeStopped = true
        sizeStatus = L("已停止计算体积", "Size calculation stopped")
        sizeCache.flushIfNeeded(force: true)
    }

    private func computeSizes(force: Bool) {
        guard !apps.isEmpty else { return }
        sizeStopped = false
        if force {
            // 显式「重算体积」：不吃缓存，全部按实时值重算。
            sizes = [:]
            cachedSizeIds = []
        }

        var pending: [AppItem] = []
        for app in apps where sizes[app.id] == nil {
            // 命中：路径存在且 mtime 未变 → 直接用缓存值（UI 行内标「缓存」）。
            if !force, let cached = sizeCache.cachedSize(atPath: app.path) {
                sizes[app.id] = cached
                cachedSizeIds.insert(app.id)
            } else {
                pending.append(app)
            }
        }
        guard !pending.isEmpty else {
            isComputingSizes = false
            sizeStatus = L("体积已就绪", "Sizes ready")
            return
        }

        sizeLock.lock()
        sizeGeneration += 1
        let generation = sizeGeneration
        sizeLock.unlock()

        isComputingSizes = true
        sizeStatus = L("正在后台计算体积 0/\(pending.count)", "Computing sizes 0/\(pending.count)")
        DispatchQueue.global(qos: .utility).async { [weak self] in
            for (index, app) in pending.enumerated() {
                guard let self = self, self.sizeIsCurrent(generation) else { return }
                // 每个应用单独一个 autorelease pool：递归枚举整个 .app 会产生大量 Foundation
                // 临时对象，后台队列没有池时会攒到线程空闲，造成扫描后 footprint 高位滞留。
                let bytes = autoreleasepool {
                    UninstallService.allocatedSize(at: app.path,
                                                   isCancelled: { [weak self] in
                                                       self?.sizeIsCurrent(generation) != true
                                                   })
                }
                DispatchQueue.main.async { [weak self] in
                    guard let self = self, self.sizeIsCurrent(generation) else { return }
                    self.sizes[app.id] = bytes
                    self.cachedSizeIds.remove(app.id)
                    // 合并写盘：回填过程中最多每 5s 一次；离开/停止时 force 补写。
                    self.sizeCache.store(path: app.path, size: bytes)
                    self.sizeCache.flushIfNeeded()
                    self.sizeStatus = L("正在后台计算体积 \(index + 1)/\(pending.count)",
                                        "Computing sizes \(index + 1)/\(pending.count)")
                }
            }
            DispatchQueue.main.async { [weak self] in
                guard let self = self, self.sizeIsCurrent(generation) else { return }
                self.isComputingSizes = false
                self.sizeCache.flushIfNeeded(force: true)
                self.sizeStatus = L("体积计算完成", "Sizes ready")
            }
        }
    }

    private func sizeIsCurrent(_ generation: Int) -> Bool {
        sizeLock.lock()
        defer { sizeLock.unlock() }
        return generation == sizeGeneration
    }

    // MARK: 筛选 / 排序

    var filteredApps: [AppItem] {
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        var list = q.isEmpty ? apps : apps.filter {
            $0.name.lowercased().contains(q) || $0.path.lowercased().contains(q)
                || ($0.bundleId ?? "").lowercased().contains(q)
        }
        switch sortMode {
        case .nameAsc:
            list.sort { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        case .nameDesc:
            list.sort { $0.name.localizedStandardCompare($1.name) == .orderedDescending }
        case .sizeDesc:
            list.sort { (sizes[$0.id] ?? -1) > (sizes[$1.id] ?? -1) }
        }
        return list
    }

    // MARK: 图标

    func icon(for app: AppItem) -> NSImage? { icons[app.path] }

    func loadIconIfNeeded(_ app: AppItem) {
        guard icons[app.path] == nil else { return }
        let path = app.path
        let epoch = iconEpoch
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let image = NSWorkspace.shared.icon(forFile: path)
            DispatchQueue.main.async {
                // 离开分区后 epoch 已变：迟到的图标不再写回，避免缓存「复活」。
                guard let self = self, self.iconEpoch == epoch else { return }
                self.icons[path] = image
            }
        }
    }

    /// 释放图标缓存（离开分区 / 关窗）。epoch 自增使在途加载作废。
    func releaseIcons() {
        iconEpoch += 1
        icons.removeAll(keepingCapacity: false)
    }

    // MARK: 选中应用 / 扫描残留

    func select(_ app: AppItem) {
        guard !isTrashing else { return }
        if selectedAppId == app.id, scans[app.id] != nil, errorText == nil, !isScanning { return }
        selectedAppId = app.id
        selectedIds = []
        expandedKinds = []
        errorText = nil
        errorDetail = nil
        noticeText = nil
        trashReport = nil
        showTrashFailures = false
        runningAppWarning = nil
        guard let service = Services.shared.uninstall else {
            errorText = L("卸载服务未就绪。", "Uninstall service is not ready.")
            return
        }
        isScanning = true
        service.scan(app) { [weak self] result in
            DispatchQueue.main.async {
                guard let self = self, self.selectedAppId == app.id else { return }
                self.isScanning = false
                switch result {
                case .success(let scan):
                    self.scans[app.id] = scan
                    self.selectedIds = Set(scan.leftovers.map { $0.id })
                    self.expandedKinds = Set(scan.leftovers.map { $0.kind })
                    if scan.leftovers.isEmpty {
                        self.noticeText = L("未发现关联残留，只处理扫描出的项目。",
                                            "No leftovers found; only scanned items are handled.")
                    }
                case .failure(let error):
                    let raw = error.localizedDescription
                    self.errorText = FailureText.scanFailureTitle(raw)
                    self.errorDetail = raw
                    if Prefs.shared.notificationsEnabled {
                        Notifications.shared.postUninstallFailed(app: app.name,
                                                                 reason: L("扫描残留失败：\(error.localizedDescription)",
                                                                           "Leftover scan failed: \(error.localizedDescription)"))
                    }
                }
            }
        }
    }

    func rescanSelected() {
        guard let app = selectedApp else { return }
        scans[app.id] = nil
        select(app)
    }

    private func clearSelection() {
        selectedAppId = nil
        selectedIds = []
        expandedKinds = []
        isScanning = false
    }

    // MARK: 勾选

    func isSelected(_ item: LeftoverItem) -> Bool { selectedIds.contains(item.id) }

    func toggle(_ item: LeftoverItem) {
        if selectedIds.contains(item.id) { selectedIds.remove(item.id) } else { selectedIds.insert(item.id) }
    }

    func isKindAllSelected(_ kind: String) -> Bool {
        guard let items = currentScan?.leftovers.filter({ $0.kind == kind }), !items.isEmpty else { return false }
        return items.allSatisfy { selectedIds.contains($0.id) }
    }

    func toggleKind(_ kind: String) {
        guard let items = currentScan?.leftovers.filter({ $0.kind == kind }), !items.isEmpty else { return }
        let all = isKindAllSelected(kind)
        for item in items {
            if all { selectedIds.remove(item.id) } else { selectedIds.insert(item.id) }
        }
    }

    var allSelected: Bool {
        guard let scan = currentScan, !scan.leftovers.isEmpty else { return false }
        return scan.leftovers.allSatisfy { selectedIds.contains($0.id) }
    }

    func toggleAll() {
        guard let scan = currentScan else { return }
        selectedIds = allSelected ? [] : Set(scan.leftovers.map { $0.id })
    }

    func selectedBytes() -> Int64 {
        guard let scan = currentScan else { return 0 }
        return scan.leftovers.filter { selectedIds.contains($0.id) }.reduce(Int64(0)) { $0 + $1.bytes }
    }

    /// 按分类分组（固定顺序）。
    func groupedLeftovers() -> [(kind: String, items: [LeftoverItem])] {
        guard let scan = currentScan else { return [] }
        var buckets: [String: [LeftoverItem]] = [:]
        for item in scan.leftovers {
            let kind = Self.kindOrder.contains(item.kind) ? item.kind : "other"
            buckets[kind, default: []].append(item)
        }
        var result: [(String, [LeftoverItem])] = []
        for kind in Self.kindOrder {
            if let items = buckets[kind], !items.isEmpty {
                result.append((kind, items.sorted { $0.bytes > $1.bytes }))
            }
        }
        return result
    }

    func toggleExpanded(_ kind: String) {
        if expandedKinds.contains(kind) { expandedKinds.remove(kind) } else { expandedKinds.insert(kind) }
    }

    // MARK: 执行卸载

    func trashSelected() {
        guard let service = Services.shared.uninstall,
              let app = selectedApp,
              let scan = currentScan else { return }
        let items = scan.leftovers.filter { selectedIds.contains($0.id) }
        guard !items.isEmpty else { return }
        isTrashing = true
        errorText = nil
        errorDetail = nil
        noticeText = nil
        trashReport = nil
        showTrashFailures = false
        let bytes = items.reduce(Int64(0)) { $0 + $1.bytes }
        service.trashDetailed(items) { [weak self] result in
            DispatchQueue.main.async {
                guard let self = self else { return }
                self.isTrashing = false
                switch result {
                case .success(let report):
                    let moved = report.moved
                    let failures = report.failures
                    let appGone = !FileManager.default.fileExists(atPath: app.path)
                    if appGone {
                        self.apps.removeAll { $0.id == app.id }
                        self.sizes[app.id] = nil
                        self.scans[app.id] = nil
                        self.clearSelection()
                        if failures.isEmpty {
                            self.noticeText = L("已将「\(app.name)」及 \(moved) 项残留移入废纸篓，可从废纸篓还原。",
                                                "Moved \(app.name) and \(moved) leftover item\(moved == 1 ? "" : "s") to Trash. Restorable.")
                        } else {
                            // 有失败时只留 warning 横幅，避免绿色成功横幅与橙色失败横幅同时出现。
                            self.trashReport = report
                        }
                        CleanHistoryStore.shared.add(kind: "uninstall", freedBytes: 0,
                                                     trashedBytes: bytes, items: moved,
                                                     note: app.name)
                        if failures.isEmpty {
                            OperationResultCenter.shared.post(kind: .success, title: L("卸载完成", "Uninstall Complete"),
                                                              message: "\(app.name): " + L("已将 \(moved) 项移入废纸篓，可从废纸篓还原",
                                                                                           "moved \(moved) item\(moved == 1 ? "" : "s") to Trash; restorable"))
                            if Prefs.shared.notificationsEnabled {
                                Notifications.shared.postUninstallFinished(app: app.name, bytes: bytes)
                            }
                        } else {
                            OperationResultCenter.shared.post(kind: .warning, title: L("卸载完成（部分失败）", "Uninstall Finished (Partial)"),
                                                              message: "\(app.name): " + L("已移入 \(moved) 项，\(failures.count) 项失败",
                                                                                           "moved \(moved), \(failures.count) failed"))
                            if Prefs.shared.notificationsEnabled {
                                Notifications.shared.postUninstallFailed(app: app.name,
                                                                         reason: L("\(failures.count) 项未能移入废纸篓", "\(failures.count) item\(failures.count == 1 ? "" : "s") could not be moved to Trash"))
                            }
                        }
                    } else {
                        self.scans[app.id] = nil
                        self.select(app)
                        // select() 会清空 errorText，逐项失败与本体失败都要在重扫后仍然可见。
                        self.errorText = L("已移入 \(moved) 项，但应用本体未能移动（可能没有权限或正在运行）。",
                                           "Moved \(moved) items, but the app itself could not be moved (permission or still running).")
                        self.errorDetail = nil
                        if !failures.isEmpty { self.trashReport = report }
                    }
                case .failure(let error):
                    let raw = error.localizedDescription
                    self.errorText = FailureText.isPermission(raw)
                        ? L("卸载失败：没有权限", "Uninstall failed: no permission")
                        : L("卸载失败", "Uninstall failed")
                    self.errorDetail = raw
                    OperationResultCenter.shared.post(kind: .error, title: L("卸载失败", "Uninstall Failed"),
                                                      message: error.localizedDescription)
                    if Prefs.shared.notificationsEnabled {
                        Notifications.shared.postUninstallFailed(app: app.name,
                                                                 reason: L("卸载失败：\(error.localizedDescription)",
                                                                           "Uninstall failed: \(error.localizedDescription)"))
                    }
                }
            }
        }
    }

    /// 点开确认弹窗前刷新「应用正在运行」警示：按 bundleId 查系统运行中的应用。
    func prepareTrashConfirmation() {
        runningAppWarning = nil
        guard let app = selectedApp, let bundleId = app.bundleId, !bundleId.isEmpty else { return }
        let running = NSWorkspace.shared.runningApplications.contains { $0.bundleIdentifier == bundleId }
        if running {
            runningAppWarning = L("「\(app.name)」正在运行，建议先退出再卸载。",
                                  "\(app.name) is running. It is recommended to quit it first.")
        }
    }

    var confirmMessage: String {
        guard let app = selectedApp else { return "" }
        let items = currentScan?.leftovers.filter { selectedIds.contains($0.id) } ?? []
        let hasAppBundle = items.contains { $0.kind == "app" }
        let leftoverCount = items.filter { $0.kind != "app" }.count
        let total = Fmt.bytes(Double(items.reduce(Int64(0)) { $0 + $1.bytes }))
        var text: String
        if hasAppBundle {
            if leftoverCount > 0 {
                text = L("将把「\(app.name)」本体及 \(LC(leftoverCount, "项关联文件", "related item", "related items"))（共 \(total)）移入系统废纸篓，可在废纸篓还原。",
                         "Move \(app.name) and \(LC(leftoverCount, "项关联文件", "related item", "related items")) (\(total)) to Trash. Restorable from Trash.")
            } else {
                text = L("将把「\(app.name)」本体（共 \(total)）移入系统废纸篓，可在废纸篓还原。",
                         "Move \(app.name) (\(total)) to Trash. Restorable from Trash.")
            }
        } else {
            text = L("将把 \(LC(leftoverCount, "项关联文件", "related item", "related items"))（共 \(total)）移入系统废纸篓，可在废纸篓还原。",
                     "Move \(LC(leftoverCount, "项关联文件", "related item", "related items")) (\(total)) to Trash. Restorable from Trash.")
        }
        if let warning = runningAppWarning {
            text += "\n\n" + warning
        }
        return text
    }

    // MARK: 分类展示元数据

    static let kindOrder = ["app", "cache", "prefs", "data", "state", "logs", "agent", "other"]

    static func kindName(_ kind: String) -> String {
        switch kind {
        case "app": return L("应用本体", "App")
        case "cache": return L("缓存", "Caches")
        case "prefs": return L("偏好设置", "Preferences")
        case "data": return L("数据", "Data")
        case "state": return L("窗口状态", "Window State")
        case "logs": return L("日志", "Logs")
        case "agent": return L("启动项", "Launch Agents")
        default: return L("其他", "Other")
        }
    }

    static func kindTint(_ kind: String) -> Color {
        switch kind {
        case "app": return .accentColor
        case "cache": return Color(nsColor: .systemOrange)
        case "prefs": return Color(nsColor: .systemBlue)
        case "data": return Color(nsColor: .systemPurple)
        case "state": return Color(nsColor: .systemTeal)
        case "logs": return Color.secondary
        case "agent": return Color(nsColor: .systemIndigo)
        default: return Color.secondary
        }
    }
}

// MARK: - 卸载分区（视图）
// 局部 UI 状态放 ObservableObject（本机无 SwiftUIMacros，不能把 @State 宏用在属性上以外的场景）。
final class UninstallUIState: ObservableObject {
    @Published var confirmTrash = false
    /// 分区内子页：应用卸载 / 疑似孤儿残留（不新增第 5 分区）。
    @Published var tab: UninstallTab = .apps
}

/// 卸载分区内的两个子页。
enum UninstallTab: String, CaseIterable, Identifiable {
    case apps
    case orphans

    var id: String { rawValue }

    var title: String {
        switch self {
        case .apps: return L("应用", "Apps")
        case .orphans: return L("疑似残留", "Orphans")
        }
    }
}

struct UninstallView: View {
    @ObservedObject var model: UninstallViewModel
    @StateObject private var ui = UninstallUIState()
    @StateObject private var orphans = OrphanViewModel()

    var body: some View {
        VStack(spacing: 0) {
            SectionHeader(title: L("卸载", "Uninstall"), subtitle: subtitle) {
                HStack(spacing: DS.sm) {
                    if ui.tab == .apps && model.isBusy {
                        ProgressView().controlSize(.small)
                    }
                    if ui.tab == .orphans && orphans.isBusy {
                        ProgressView().controlSize(.small)
                    }
                    Picker("", selection: $ui.tab) {
                        ForEach(UninstallTab.allCases) { tab in
                            Text(tab.title).tag(tab)
                        }
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .frame(width: 168)
                    .help(L("切换「应用卸载」与「疑似残留」", "Switch between apps and suspected leftovers"))
                    if ui.tab == .apps {
                        Button(model.hasLoadedApps ? L("重新扫描", "Rescan") : L("扫描应用", "Scan Apps")) {
                            model.scanApps()
                        }
                        .buttonStyle(.borderedProminent)
                        .disabled(model.isBusy || !model.serviceReady)
                    } else {
                        Button(orphans.isScanning ? L("扫描中…", "Scanning…") : (orphans.hasScanned ? L("重新扫描", "Rescan") : L("扫描疑似残留", "Scan for Orphans"))) {
                            orphans.scanOrphans()
                        }
                        .buttonStyle(.borderedProminent)
                        .disabled(orphans.isBusy)
                    }
                }
            }

            if model.showsFDABanner {
                PermissionBanner(
                    title: L("部分目录需要完全磁盘访问才能清理",
                             "Some folders need Full Disk Access to clean"),
                    message: L("不含权限时，其他应用的容器目录会失败，失败项会留在原处。",
                               "Without it, other apps' container folders will fail and stay in place."),
                    onOpenSettings: { FailureText.openFullDiskAccessSettings() },
                    onDismiss: { model.dismissFDABanner() }
                )
                .padding(.horizontal, DS.pageInset)
                .padding(.bottom, DS.md)
            }

            if !model.serviceReady && ui.tab == .apps {
                ServiceUnavailableView(section: L("卸载", "Uninstall")) { model.retryService() }
            } else if ui.tab == .apps {
                content
            } else {
                OrphanPane(model: orphans)
            }
        }
        .onAppear {
            // 截图/验收钩子：OTTER_UNINSTALL_TAB=orphans 直接进「疑似残留」子页；
            // OTTER_AUTO_SCAN=orphans 时自动扫描一次（只在显式设置时生效）。
            let env = ProcessInfo.processInfo.environment
            if env["OTTER_UNINSTALL_TAB"] == "orphans" { ui.tab = .orphans }
            if ui.tab == .orphans, env["OTTER_AUTO_SCAN"] == "orphans",
               !orphans.hasScanned, !orphans.isScanning {
                orphans.scanOrphans()
            }
            model.probeFullDiskAccessIfNeeded()
            // 首屏即用：只在「应用」子页自动枚举，避免进「疑似残留」时同时跑体积统计。
            if ui.tab == .apps { model.autoLoadIfNeeded() }
            model.autoScanIfRequested()
        }
        .onChange(of: ui.tab) { tab in
            if tab == .apps { model.autoLoadIfNeeded() }
        }
        .onDisappear {
            model.leaveSection()
            orphans.leaveSection()
        }
        .alert(L("确认移入废纸篓？", "Move to Trash?"), isPresented: $ui.confirmTrash) {
            Button(L("取消", "Cancel"), role: .cancel) {}
            Button(L("移入废纸篓", "Move to Trash"), role: .destructive) { model.trashSelected() }
        } message: {
            Text(model.confirmMessage)
        }
    }

    private var subtitle: String {
        switch ui.tab {
        case .apps:
            return L("移除应用本体与残留文件；默认移入系统废纸篓，可随时还原。",
                     "Remove apps and leftovers. Items go to Trash by default and can be restored.")
        case .orphans:
            return L("反向查找 ~/Library 中匹配不到任何已装应用的条目；高置信度默认勾选，系统前缀单独警示。",
                     "Find ~/Library folders that match no installed app. High-confidence items are pre-selected; system prefixes are warned separately.")
        }
    }

    @ViewBuilder
    private var content: some View {
        VStack(spacing: 0) {
            if let error = model.appError {
                StatusBanner(kind: .error, title: error)
                    .padding(.horizontal, DS.pageInset)
                    .padding(.bottom, DS.md)
            }
            // 结果横幅放在列表/详情之上：卸载成功后选中态已清空，仍要能看到结果。
            if let notice = model.noticeText {
                StatusBanner(kind: .success, title: notice)
                    .padding(.horizontal, DS.pageInset)
                    .padding(.bottom, DS.md)
            }
            trashFailureBanner
            if model.isLoadingApps && model.apps.isEmpty {
                loadingApps
            } else if model.hasLoadedApps && model.apps.isEmpty {
                EmptyStateView(icon: "trash",
                               title: L("没有找到可卸载的应用", "No Apps Found"),
                               message: L("Otter 只枚举 /Applications 与 ~/Applications 顶层的 .app，没有找到应用。",
                                          "Otter only lists top-level .app bundles in /Applications and ~/Applications."),
                               actionTitle: L("重新扫描", "Rescan")) { model.scanApps() }
            } else if !model.hasLoadedApps {
                EmptyStateView(icon: "square.stack.3d.up",
                               title: L("点击扫描，列出已安装应用", "Scan to list installed apps"),
                               message: L("扫描只读取应用目录，不会删除任何东西；体积在后台逐个计算，可随时停止。",
                                          "Scanning only reads the app folders and deletes nothing. Sizes are computed in the background and can be stopped."),
                               actionTitle: L("扫描应用", "Scan Apps")) { model.scanApps() }
            } else {
                HStack(spacing: 0) {
                    appListPane
                        .frame(width: 300)
                    Rectangle().fill(DS.divider).frame(width: DS.hairline)
                    detailPane
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
        }
    }

    /// 部分失败横幅：≥1 项成功但仍有失败时显示，可展开逐项原因。
    @ViewBuilder
    private var trashFailureBanner: some View {
        if let report = model.trashReport, !report.failures.isEmpty {
            TrashFailureBanner(
                report: report,
                showDetails: $model.showTrashFailures,
                onRetry: model.selectedIds.isEmpty ? nil : { model.trashSelected() }
            )
            .padding(.horizontal, DS.pageInset)
            .padding(.bottom, DS.md)
        }
    }

    // MARK: 首屏加载

    private var loadingApps: some View {
        PanelCard {
            HStack(spacing: DS.md) {
                ProgressView().controlSize(.small)
                VStack(alignment: .leading, spacing: 2) {
                    Text(L("正在枚举应用…", "Listing apps…")).font(.callout.weight(.medium))
                    Text(L("只读取应用目录顶层，不递归、不扫描残留。", "Top-level only; no recursion, no leftover scan."))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
            }
        }
        .padding(.horizontal, DS.pageInset)
        .frame(maxHeight: .infinity, alignment: .top)
    }

    // MARK: 左侧应用列表

    private var appListPane: some View {
        Group {
            if model.isLoadingApps && model.apps.isEmpty {
                loadingAppList
            } else {
                appListBody
            }
        }
        .frame(maxHeight: .infinity, alignment: .top)
    }

    /// 首屏骨架：自动枚举应用时先占住列表，不再显示「点击扫描」。
    private var loadingAppList: some View {
        VStack(alignment: .leading, spacing: DS.sm) {
            HStack(spacing: DS.xs) {
                ProgressView().controlSize(.mini)
                Text(L("正在列出应用…", "Listing apps…"))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            .padding(.horizontal, DS.md)
            .padding(.top, DS.xs)
            SkeletonList(rows: 8)
            Spacer(minLength: 0)
        }
    }

    private var appListBody: some View {
        VStack(alignment: .leading, spacing: DS.sm) {
            UninstallSearchField(placeholder: L("搜索应用…", "Search apps…"), text: Binding(
                get: { model.query },
                set: { model.query = $0 }
            ))
            .padding(.horizontal, DS.md)

            HStack(spacing: DS.sm) {
                Text(LC(model.filteredApps.count, "个应用", "app", "apps"))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
                Spacer(minLength: DS.sm)
                if model.isComputingSizes {
                    Button(L("停止", "Stop")) { model.cancelSizePass() }
                        .buttonStyle(.plain)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Button {
                    model.refreshSizes()
                } label: {
                    Image(systemName: "arrow.clockwise")
                        .font(.system(size: 10, weight: .semibold))
                }
                .buttonStyle(.plain)
                .foregroundStyle(.secondary)
                .disabled(model.apps.isEmpty || model.isTrashing)
                .help(L("重算全部体积", "Recompute all sizes"))
                Menu {
                    ForEach(UninstallViewModel.SortMode.allCases) { mode in
                        Button(mode.label) { model.sortMode = mode }
                    }
                } label: {
                    HStack(spacing: 3) {
                        Image(systemName: "arrow.up.arrow.down").font(.system(size: 9))
                        Text(model.sortMode.label).font(.caption)
                    }
                    .foregroundStyle(.secondary)
                }
                .menuStyle(.borderlessButton)
                .fixedSize()
            }
            .padding(.horizontal, DS.md)

            if model.isComputingSizes || model.sizeStopped {
                HStack(spacing: DS.sm) {
                    Text(model.sizeStatus)
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                        .lineLimit(1)
                    if model.sizeStopped {
                        Button(L("重算", "Recompute")) { model.refreshSizes() }
                            .buttonStyle(.plain)
                            .font(.caption2)
                            .foregroundStyle(Color.accentColor)
                    }
                    Spacer(minLength: 0)
                }
                .padding(.horizontal, DS.md)
            }

            ScrollView {
                LazyVStack(spacing: 1) {
                    ForEach(model.filteredApps) { app in
                        appRow(app)
                    }
                }
                .padding(.horizontal, DS.sm)
                .padding(.bottom, DS.md)
            }
            .overlay {
                if model.filteredApps.isEmpty {
                    Text(model.query.isEmpty
                         ? L("未找到应用", "No apps")
                         : L("没有匹配的应用", "No matching apps"))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .padding(.top, DS.lg)
                        .frame(maxHeight: .infinity, alignment: .top)
                }
            }
        }
        .padding(.top, DS.xs)
    }

    private func appRow(_ app: AppItem) -> some View {
        let selected = model.selectedAppId == app.id
        return Button {
            model.select(app)
        } label: {
            HStack(spacing: DS.sm) {
                appIcon(app, size: 26)
                VStack(alignment: .leading, spacing: 1) {
                    Text(app.name)
                        .font(.callout.weight(selected ? .semibold : .regular))
                        .lineLimit(1)
                    Text(app.bundleId ?? app.path)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                Spacer(minLength: DS.xs)
                sizeLabel(app, selected: selected)
            }
            .padding(.horizontal, DS.sm)
            .padding(.vertical, 5)
            .frame(minHeight: DS.rowHeight)
            .background(
                DS.shape(DS.controlRadius)
                    .fill(selected ? Color.accentColor.opacity(0.14) : Color.clear)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onAppear { model.loadIconIfNeeded(app) }
    }

    /// 跨会话缓存命中标记：只标「缓存」，不冒充实时统计值。
    private var cachedSizeTag: some View {
        Text(L("缓存", "Cached"))
            .font(.system(size: 9, weight: .medium))
            .foregroundStyle(.tertiary)
            .padding(.horizontal, 4)
            .padding(.vertical, 1)
            .background(DS.fill, in: Capsule())
    }

    @ViewBuilder
    private func sizeLabel(_ app: AppItem, selected: Bool) -> some View {
        if let size = model.sizes[app.id] {
            HStack(spacing: DS.xs) {
                if model.cachedSizeIds.contains(app.id) { cachedSizeTag }
                Text(Fmt.bytes(Double(size)))
                    .font(.system(size: 10.5, design: .monospaced))
                    .monospacedDigit()
                    .foregroundStyle(selected ? Color.primary : Color.secondary)
            }
        } else if model.isComputingSizes {
            // 体积统计中：行内用静态占位，不在每行挂旋转指示器（整列一起转会显得吵）。
            Text("—").font(.caption2).foregroundStyle(.tertiary)
        } else {
            Text("—").font(.caption2).foregroundStyle(.tertiary)
        }
    }

    @ViewBuilder
    private func appIcon(_ app: AppItem, size: CGFloat) -> some View {
        if let image = model.icon(for: app) {
            Image(nsImage: image)
                .resizable()
                .interpolation(.high)
                .frame(width: size, height: size)
        } else {
            ZStack {
                DS.shape(size * 0.24).fill(DS.fill)
                Text(String(app.name.prefix(1)))
                    .font(.system(size: size * 0.45, weight: .semibold))
                    .foregroundStyle(.secondary)
            }
            .frame(width: size, height: size)
        }
    }

    // MARK: 右侧详情

    @ViewBuilder
    private var detailPane: some View {
        if model.isLoadingApps && model.apps.isEmpty {
            detailSkeleton
        } else if let app = model.selectedApp {
            detailForApp(app)
        } else {
            EmptyStateView(icon: "cursorarrow.click.2",
                           title: L("选择一个应用", "Select an App"),
                           message: L("从左侧选择要卸载的应用，Otter 只会扫描它的本体、缓存、偏好、日志与数据文件。",
                                      "Pick an app on the left. Otter scans only its bundle, caches, preferences, logs and data.")
            )
        }
    }

    /// 右侧详情骨架：首屏枚举应用时与左侧同时出现，避免整页空着。
    private var detailSkeleton: some View {
        VStack(alignment: .leading, spacing: DS.md) {
            PanelCard {
                HStack(alignment: .center, spacing: DS.md) {
                    RoundedRectangle(cornerRadius: 9, style: .continuous)
                        .fill(DS.track)
                        .frame(width: 40, height: 40)
                    VStack(alignment: .leading, spacing: 6) {
                        RoundedRectangle(cornerRadius: 3, style: .continuous)
                            .fill(DS.track)
                            .frame(width: 150, height: 12)
                        RoundedRectangle(cornerRadius: 3, style: .continuous)
                            .fill(DS.track.opacity(0.7))
                            .frame(width: 240, height: 8)
                    }
                    Spacer(minLength: DS.sm)
                }
            }
            .padding(.top, DS.xs)

            Text(L("正在列出已安装应用…", "Listing installed apps…"))
                .font(.caption)
                .foregroundStyle(.tertiary)
            Spacer(minLength: 0)
        }
        .padding(.horizontal, DS.pageInset)
        .frame(maxHeight: .infinity, alignment: .top)
    }

    private func detailForApp(_ app: AppItem) -> some View {
        VStack(spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: DS.md) {
                    appHeader(app)

                    if let error = model.errorText {
                        let permission = FailureText.isPermission(model.errorDetail ?? error)
                        let isScanFailure = error.hasPrefix(L("扫描失败", "Scan failed"))
                        VStack(alignment: .leading, spacing: DS.xs) {
                            StatusBanner(kind: .error,
                                         title: error,
                                         message: permission
                                            ? L("需要「完全磁盘访问权限」后重试。",
                                                "Retry after granting Full Disk Access.")
                                            : (isScanFailure ? nil
                                               : L("这些项目仍在原处，未被删除。可以重试。",
                                                   "These items are still in place and were not deleted. Retry.")),
                                         actionTitle: permission
                                            ? L("打开系统设置", "Open System Settings")
                                            : L("重新扫描", "Rescan")) {
                                if permission {
                                    FailureText.openFullDiskAccessSettings()
                                } else {
                                    model.rescanSelected()
                                }
                            }
                            if let detail = model.errorDetail {
                                TechnicalDetailDisclosure(text: detail)
                            }
                        }
                    }

                    if model.isScanning {
                        PanelCard {
                            HStack(spacing: DS.md) {
                                ProgressView().controlSize(.small)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(L("正在扫描关联文件…", "Scanning related files…"))
                                        .font(.callout.weight(.medium))
                                    Text(L("只扫描 ~/Library 的约定目录，不做全盘搜索。",
                                           "Only the conventional ~/Library locations; no full-disk search."))
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                                Spacer()
                            }
                        }
                    } else if let scan = model.currentScan {
                        if scan.leftovers.isEmpty {
                            StatusBanner(kind: .info,
                                         title: L("未发现关联残留", "No Leftovers Found"),
                                         message: L("该应用没有可清理的残留文件，Otter 不会删除列表外的任何东西。",
                                                    "No leftover files were found. Otter only touches listed items."))
                        } else {
                            leftoversSection(scan)
                        }
                    }
                }
                .padding(.horizontal, DS.pageInset)
                .padding(.bottom, DS.lg)
            }

            if model.currentScan != nil || model.isScanning || model.isTrashing {
                bottomBar
            }
        }
        .frame(maxHeight: .infinity, alignment: .top)
    }

    private func appHeader(_ app: AppItem) -> some View {
        PanelCard {
            HStack(alignment: .center, spacing: DS.md) {
                appIcon(app, size: 40)
                VStack(alignment: .leading, spacing: 2) {
                    Text(app.name)
                        .font(.title3.weight(.semibold))
                        .lineLimit(1)
                        .minimumScaleFactor(0.8)
                    Text(app.path)
                        .font(.system(size: 10.5, design: .monospaced))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .textSelection(.enabled)
                    HStack(spacing: DS.sm) {
                        if let bundleId = app.bundleId {
                            UninstallKindTag(text: bundleId, tint: Color.secondary)
                        }
                        if model.cachedSizeIds.contains(app.id) {
                            cachedSizeTag
                        }
                        if let size = model.sizes[app.id] {
                            Text(Fmt.bytes(Double(size)))
                                .font(.caption2)
                                .monospacedDigit()
                                .foregroundStyle(.secondary)
                        }
                    }
                }
                Spacer(minLength: DS.xs)
                Button {
                    model.rescanSelected()
                } label: {
                    Image(systemName: "arrow.clockwise")
                        .font(.system(size: 11, weight: .semibold))
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .disabled(model.isScanning || model.isTrashing)
                .help(L("重新扫描该应用", "Rescan this app"))
            }
        }
        .padding(.top, DS.xs)
    }

    private func leftoversSection(_ scan: UninstallScan) -> some View {
        VStack(alignment: .leading, spacing: DS.sm) {
            SubHeader(text: L("关联文件", "Related Files"),
                      trailing: LC(scan.leftovers.count, "项", "item", "items")
                        + " · " + Fmt.bytes(Double(scan.totalBytes)))
            VStack(spacing: 0) {
                ForEach(Array(model.groupedLeftovers().enumerated()), id: \.element.kind) { index, group in
                    if index > 0 {
                        Rectangle().fill(DS.divider).frame(height: DS.hairline)
                    }
                    kindCard(kind: group.kind, items: group.items)
                }
            }
            .cardSurface(padding: nil)

            Text(L("默认移入系统废纸篓，误删可从废纸篓还原；应用数据移入后不再被应用读取。",
                   "Items move to the system Trash and can be restored. App data stops being read once moved."))
                .font(.caption2)
                .foregroundStyle(.tertiary)
                .padding(.top, DS.xs)
        }
    }

    private func kindCard(kind: String, items: [LeftoverItem]) -> some View {
        let expanded = model.expandedKinds.contains(kind)
        let bytes = items.reduce(Int64(0)) { $0 + $1.bytes }
        return VStack(spacing: 0) {
            HStack(spacing: DS.sm) {
                Toggle("", isOn: Binding(
                    get: { model.isKindAllSelected(kind) },
                    set: { _ in model.toggleKind(kind) }
                ))
                .toggleStyle(.checkbox)
                .labelsHidden()

                Button {
                    model.toggleExpanded(kind)
                } label: {
                    Image(systemName: expanded ? "chevron.down" : "chevron.right")
                        .font(.system(size: 9, weight: .semibold))
                        .foregroundStyle(.secondary)
                        .frame(width: 12, height: 16)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)

                UninstallKindTag(text: UninstallViewModel.kindName(kind),
                                 tint: UninstallViewModel.kindTint(kind))
                Text(LC(items.count, "项", "item", "items"))
                    .font(.caption)
                    .foregroundStyle(.tertiary)
                Spacer(minLength: DS.sm)
                Text(Fmt.bytes(Double(bytes)))
                    .font(.system(size: 12, weight: .semibold))
                    .monospacedDigit()
                    .foregroundStyle(model.isKindAllSelected(kind) ? Color.primary : Color.secondary)
            }
            .padding(.horizontal, DS.md)
            .padding(.vertical, 9)
            .background(expanded ? DS.fill : Color.clear)
            .contentShape(Rectangle())
            .onTapGesture { model.toggleExpanded(kind) }

            if expanded {
                Rectangle().fill(DS.divider).frame(height: DS.hairline)
                VStack(spacing: 0) {
                    ForEach(items) { item in
                        HStack(spacing: DS.sm) {
                            Toggle("", isOn: Binding(
                                get: { model.isSelected(item) },
                                set: { _ in model.toggle(item) }
                            ))
                            .toggleStyle(.checkbox)
                            .labelsHidden()
                            .padding(.leading, 10)
                            VStack(alignment: .leading, spacing: 1) {
                                Text((item.path as NSString).lastPathComponent)
                                    .font(.callout)
                                    .lineLimit(1)
                                Text(item.path)
                                    .font(.system(size: 10, design: .monospaced))
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                            }
                            Spacer(minLength: DS.sm)
                            Text(Fmt.bytes(Double(item.bytes)))
                                .font(.system(size: 11, design: .monospaced))
                                .monospacedDigit()
                                .foregroundStyle(.secondary)
                        }
                        .padding(.horizontal, DS.md)
                        .padding(.vertical, 5)
                        .contentShape(Rectangle())
                        .onTapGesture { model.toggle(item) }
                    }
                }
                .padding(.vertical, DS.xs)
            }
        }
    }

    // MARK: 底栏

    private var bottomBar: some View {
        BottomBar {
            // 780×520 最小窗时详情列只剩约 270pt：按可用宽度从「全量 → 去全选 → 只留按钮」降级，
            // 保证「移入废纸篓…」永远不会被右缘裁掉。
            ViewThatFits(in: .horizontal) {
                bottomBarVariant(showDeselect: true, showSummary: true)
                bottomBarVariant(showDeselect: false, showSummary: true)
                bottomBarVariant(showDeselect: false, showSummary: false)
            }
        }
    }

    private func bottomBarVariant(showDeselect: Bool, showSummary: Bool) -> some View {
        HStack(spacing: DS.md) {
            if model.isTrashing {
                ProgressView().controlSize(.small)
                Text(L("正在移入废纸篓…", "Moving to Trash…"))
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            } else if model.isScanning {
                ProgressView().controlSize(.small)
                Text(L("正在扫描关联文件…", "Scanning related files…"))
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            } else if showSummary {
                Text(selectedSummaryText(withPrefix: showDeselect))
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .frame(minWidth: 0)
                    .layoutPriority(0)
            }
            Spacer(minLength: DS.sm)
            if showDeselect && !model.isScanning && !model.isTrashing {
                Button(model.allSelected ? L("取消全选", "Deselect All") : L("全选", "Select All")) {
                    model.toggleAll()
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .fixedSize()
                .layoutPriority(1)
            }
            Button(model.isScanning
                   ? L("扫描中…", "Scanning…")
                   : (model.isTrashing ? L("正在移入…", "Moving…") : L("移入废纸篓…", "Move to Trash…"))) {
                model.prepareTrashConfirmation()
                ui.confirmTrash = true
            }
            .buttonStyle(.borderedProminent)
            .tint(Color(nsColor: .systemRed))
            .disabled(model.selectedIds.isEmpty || model.isTrashing || model.isScanning)
            .fixedSize()
            .layoutPriority(1)
        }
    }

    /// 已选数量摘要：英文单复数正确（1 item / 2 items），避免 "1 items"。
    private func selectedSummaryText(withPrefix: Bool) -> String {
        let n = model.selectedIds.count
        let items = L("\(n) 项", n == 1 ? "\(n) item" : "\(n) items")
        let prefix = withPrefix ? L("已选 ", "Selected ") : ""
        return prefix + items + " · " + Fmt.bytes(Double(model.selectedBytes()))
    }
}

// MARK: - 局部视觉零件（卸载分区专用，不污染共享组件）

private struct UninstallSearchField: View {
    let placeholder: String
    @Binding var text: String

    var body: some View {
        HStack(spacing: DS.xs) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(.secondary)
            TextField(placeholder, text: $text)
                .textFieldStyle(.plain)
                .font(.callout)
            if !text.isEmpty {
                Button {
                    text = ""
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.system(size: 10))
                        .foregroundStyle(.tertiary)
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.horizontal, DS.sm)
        .frame(height: 26)
        .background(DS.fill, in: DS.shape(DS.controlRadius))
        .overlay(DS.shape(DS.controlRadius).strokeBorder(DS.stroke, lineWidth: DS.hairline))
    }
}

struct UninstallKindTag: View {
    let text: String
    let tint: Color

    var body: some View {
        Text(text)
            .font(.system(size: 9.5, weight: .medium))
            .foregroundStyle(tint)
            .lineLimit(1)
            .padding(.horizontal, 6)
            .padding(.vertical, 1.5)
            .background(tint.opacity(0.12), in: Capsule())
    }
}