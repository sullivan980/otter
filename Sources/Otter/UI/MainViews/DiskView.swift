import SwiftUI
import AppKit
import Foundation

// MARK: - 磁盘分区（只读扫描）
//
// 选择目录 → 后台只读遍历 → 按大小列出大目录/大文件 → 面包屑下钻/返回。
// 严格只读：不提供任何删除/移动入口，避免误操作。
struct DiskEntry: Identifiable, Hashable {
    let id: String
    let name: String
    let path: String
    let isDir: Bool
    let bytes: Int64
}

final class DiskViewModel: ObservableObject {
    enum ViewMode: String, CaseIterable, Identifiable {
        case items
        case largeFiles
        var id: String { rawValue }
        var title: String {
            switch self {
            case .items: return L("项目", "Items")
            case .largeFiles: return L("大文件", "Large Files")
            }
        }
    }

    @Published private(set) var scannedPath: String = ""
    @Published private(set) var breadcrumb: [String] = []
    @Published private(set) var isScanning = false
    /// 是否至少完成过一次扫描：用于区分「未扫描」与「扫描后为空」的首屏文案。
    @Published private(set) var hasScanned = false
    @Published private(set) var progressText = ""
    @Published private(set) var entries: [DiskEntry] = []
    @Published private(set) var largeFiles: [DiskEntry] = []
    @Published private(set) var totalBytes: Int64 = 0
    @Published private(set) var totalFiles = 0
    @Published private(set) var truncated = false
    @Published private(set) var errorText: String?
    /// 用户点了「停止」：与「扫描后为空」区分开，给一次性停止态提示。
    @Published private(set) var stopped = false
    @Published var viewMode: ViewMode = .items
    @Published var largeFileThreshold: Int64 = 20 * 1024 * 1024

    /// 上限：避免扫全盘时无限跑（按“文件数”截断，并显式提示结果不完整）。
    let maxFiles = 400_000
    private let lock = NSLock()
    private var generationValue = 0
    private var didAutoStart = false

    init() {
        let env = ProcessInfo.processInfo.environment["OTTER_DISK_PATH"]
        let start = env?.isEmpty == false ? env! : NSHomeDirectory()
        scannedPath = start
        breadcrumb = [start]
    }

    // MARK: 控件动作

    func autoStartIfNeeded() {
        guard !didAutoStart else { return }
        didAutoStart = true
        let env = ProcessInfo.processInfo.environment["OTTER_DISK_PATH"]
        if let path = env, !path.isEmpty {
            scan(path)
        }
    }

    func chooseDirectory() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.canCreateDirectories = false
        panel.prompt = L("扫描", "Scan")
        panel.message = L("选择要分析的目录（只读扫描，不会修改任何文件）",
                           "Choose a folder to analyze (read-only; nothing is modified)")
        if !scannedPath.isEmpty {
            panel.directoryURL = URL(fileURLWithPath: (scannedPath as NSString).expandingTildeInPath)
        }
        guard panel.runModal() == .OK, let url = panel.url else { return }
        breadcrumb = [url.standardizedFileURL.path]
        scan(url.path)
    }

    func setQuick(_ path: String) {
        let expanded = (path as NSString).expandingTildeInPath
        breadcrumb = [expanded]
        scan(expanded)
    }

    func rescan() {
        guard !scannedPath.isEmpty else { return }
        scan(scannedPath)
    }

    func drill(_ entry: DiskEntry) {
        guard entry.isDir else { return }
        breadcrumb.append(entry.path)
        scan(entry.path)
    }

    func goUp() {
        if breadcrumb.count > 1 {
            breadcrumb.removeLast()
            scan(breadcrumb[breadcrumb.count - 1])
        } else {
            let parent = (scannedPath as NSString).deletingLastPathComponent
            guard !parent.isEmpty, parent != scannedPath else { return }
            breadcrumb = [parent]
            scan(parent)
        }
    }

    func jump(to index: Int) {
        guard index >= 0 && index < breadcrumb.count else { return }
        breadcrumb = Array(breadcrumb.prefix(index + 1))
        scan(breadcrumb[index])
    }

    /// 当前目录的父级路径（仅用于展示）。
    var parentPath: String {
        scannedPath.isEmpty ? "" : (scannedPath as NSString).deletingLastPathComponent
    }

    // MARK: 扫描

    func scan(_ path: String) {
        let expanded = (path as NSString).expandingTildeInPath
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: expanded, isDirectory: &isDir), isDir.boolValue else {
            errorText = L("目录不存在或不可读取：\(expanded)", "Folder missing or unreadable: \(expanded)")
            return
        }
        // /tmp 等符号链接根：先解析成真实路径，否则 FileManager.enumerator 返回 /private/... 路径，
        // 与传入前缀错位，相对路径会算出伪条目（批 2 只在自测侧绕过，这里修生产路径）。
        let url = URL(fileURLWithPath: Self.canonicalPath(expanded))
        let generation = nextGeneration()
        scannedPath = url.path
        if !breadcrumb.isEmpty { breadcrumb[breadcrumb.count - 1] = url.path }
        isScanning = true
        stopped = false
        errorText = nil
        entries = []
        largeFiles = []
        totalBytes = 0
        totalFiles = 0
        truncated = false
        progressText = L("准备扫描…", "Preparing…")
        viewMode = .items
        let threshold = largeFileThreshold

        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self = self else { return }
            let result = Self.walk(url: url, limit: self.maxFiles, threshold: threshold,
                                   isCancelled: { !self.isCurrent(generation) }) { files, bytes in
                DispatchQueue.main.async {
                    guard self.isCurrent(generation), self.isScanning else { return }
                    self.totalFiles = files
                    self.totalBytes = bytes
                    self.progressText = L("已扫描 \(files) 个文件 · \(Fmt.bytes(Double(bytes)))",
                                          "Scanned \(files) files · \(Fmt.bytes(Double(bytes)))")
                }
            }
            DispatchQueue.main.async { [weak self] in
                guard let self = self, self.isCurrent(generation) else { return }
                self.isScanning = false
                self.hasScanned = true
                self.entries = result.entries
                self.largeFiles = result.largeFiles
                self.totalBytes = result.totalBytes
                self.totalFiles = result.totalFiles
                self.truncated = result.truncated
                self.errorText = result.error
                self.progressText = result.entries.isEmpty ? L("该目录为空", "Folder is empty") : L("扫描完成", "Scan complete")
            }
        }
    }

    /// 停止当前扫描：让 generation 失效（后台枚举在下个检查点退出），保留已统计的部分进度展示。
    func stop() {
        _ = nextGeneration()
        guard isScanning else { return }
        isScanning = false
        stopped = true
        progressText = L("已停止扫描", "Scan stopped")
    }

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

    // MARK: 遍历（后台线程；只读）

    private struct Agg {
        var isDir: Bool = false
        var bytes: Int64 = 0
    }

    struct WalkResult {
        var entries: [DiskEntry] = []
        var largeFiles: [DiskEntry] = []
        var totalBytes: Int64 = 0
        var totalFiles: Int = 0
        var truncated = false
        var error: String?
    }

    static func walk(url: URL,
                             limit: Int,
                             threshold: Int64 = 20 * 1024 * 1024,
                             isCancelled: () -> Bool,
                             onProgress: @escaping (Int, Int64) -> Void) -> WalkResult {
        var result = WalkResult()
        // 防御：无论调用方传的是原始路径还是链接路径，都以 realpath 作为前缀基准。
        let url = URL(fileURLWithPath: canonicalPath(url.path))
        let fm = FileManager.default
        let keys: [URLResourceKey] = [.isDirectoryKey, .isSymbolicLinkKey,
                                      .fileSizeKey, .totalFileAllocatedSizeKey, .fileAllocatedSizeKey,
                                      .fileResourceIdentifierKey, .linkCountKey]
        var firstError: String?

        guard let enumerator = fm.enumerator(at: url,
                                             includingPropertiesForKeys: keys,
                                             options: [],
                                             errorHandler: { url, error in
                                                 if firstError == nil {
                                                     firstError = L("部分目录不可读：\(url.lastPathComponent)（\(error.localizedDescription)）",
                                                                    "Some folders are unreadable: \(url.lastPathComponent) (\(error.localizedDescription))")
                                                 }
                                                 return true
                                             }) else {
            result.error = L("无法读取目录：\(url.path)", "Cannot read folder: \(url.path)")
            return result
        }

        var aggregates: [String: Agg] = [:]
        var large: [DiskEntry] = []
        var seenInodes = Set<String>()
        let rootPath = url.path
        let prefixCount = rootPath.hasSuffix("/") ? rootPath.count : rootPath.count + 1
        var totalBytes: Int64 = 0
        var fileCount = 0
        var scannedCount = 0
        var truncated = false

        while let item = enumerator.nextObject() as? URL {
            scannedCount += 1
            if scannedCount % 512 == 0 {
                if isCancelled() { return result }
                onProgress(fileCount, totalBytes)
            }
            if fileCount >= limit {
                truncated = true
                break
            }
            guard item.path.count > prefixCount else { continue }
            let relative = String(item.path.dropFirst(prefixCount))
            guard let firstComponent = relative.split(separator: "/").first.map(String.init),
                  !firstComponent.isEmpty else { continue }

            let values = try? item.resourceValues(forKeys: Set(keys))
            if values?.isSymbolicLink == true {
                enumerator.skipDescendants()
                continue
            }
            let isDir = values?.isDirectory ?? false
            var size: Int64 = 0
            if !isDir {
                // 只统计实际占用：iCloud 未下载/稀疏文件逻辑大小可能远超磁盘，
                // 用 allocated size 才能和「磁盘已用」对得上。
                size = Int64(values?.totalFileAllocatedSize ?? values?.fileAllocatedSize ?? 0)

                // 硬链接只算一次（同一个 inode 可能出现在多个路径）。
                if let linkCount = values?.linkCount, linkCount > 1,
                   let inode = values?.fileResourceIdentifier {
                    let key = String(describing: inode)
                    if seenInodes.contains(key) { continue }
                    seenInodes.insert(key)
                }
                totalBytes += size
                fileCount += 1
            }

            var agg = aggregates[firstComponent] ?? Agg(isDir: isDir, bytes: 0)
            if isDir { agg.isDir = true }
            agg.bytes += size
            aggregates[firstComponent] = agg

            if !isDir, size >= threshold, large.count < 4000 {
                large.append(DiskEntry(id: item.path, name: item.lastPathComponent,
                                       path: item.path, isDir: false, bytes: size))
            }
        }

        if isCancelled() { return result }

        result.totalBytes = totalBytes
        result.totalFiles = fileCount
        result.truncated = truncated
        result.error = firstError
        result.entries = aggregates.map { name, agg in
            let path = rootPath.hasSuffix("/") ? rootPath + name : rootPath + "/" + name
            return DiskEntry(id: path, name: name, path: path, isDir: agg.isDir, bytes: agg.bytes)
        }
        .filter { $0.bytes > 0 }
        .sorted { $0.bytes > $1.bytes }
        result.largeFiles = large.sorted { $0.bytes > $1.bytes }.prefix(200).map { $0 }
        onProgress(fileCount, totalBytes)
        return result
    }
}

// MARK: - 磁盘分区（视图）
struct DiskView: View {
    @ObservedObject var model: DiskViewModel

    private var quickPaths: [(String, String)] {
        [
            (L("主目录", "Home"), "~"), (L("下载", "Downloads"), "~/Downloads"),
            (L("文稿", "Documents"), "~/Documents"), (L("桌面", "Desktop"), "~/Desktop"),
            (L("应用程序", "Applications"), "/Applications"), (L("资源库", "Library"), "~/Library")
        ]
    }

    var body: some View {
        VStack(spacing: 0) {
            SectionHeader(title: L("磁盘", "Disk"),
                          subtitle: L("只读分析目录占用，按大小找出大文件与大目录，可逐层下钻；不会删除或移动任何文件。",
                                      "Read-only usage analysis. Find large files and folders and drill down; nothing is deleted or moved.")) {
                HStack(spacing: DS.sm) {
                    if model.isScanning {
                        ProgressView().controlSize(.small)
                    }
                    Button(L("选择目录…", "Choose…")) { model.chooseDirectory() }
                        .buttonStyle(.bordered)
                    Button(model.isScanning ? L("扫描中…", "Scanning…") : L("扫描", "Scan")) { model.rescan() }
                        .buttonStyle(.borderedProminent)
                        .disabled(model.isScanning || model.scannedPath.isEmpty)
                }
            }

            VStack(alignment: .leading, spacing: DS.md) {
                pathBar
                breadcrumbBar
                if model.isScanning {
                    scanningBanner
                }
                if let error = model.errorText {
                    StatusBanner(kind: .warning, title: error)
                }
                if model.truncated && !model.isScanning {
                    StatusBanner(kind: .info,
                                 title: L("结果可能不完整", "Results may be incomplete"),
                                 message: L("已达到 \(model.maxFiles) 个文件的扫描上限；可先进入子目录再扫描。",
                                            "Reached the \(model.maxFiles)-file limit; scan a subfolder instead."))
                }
                if model.stopped && !model.isScanning {
                    StatusBanner(kind: .info,
                                 title: L("扫描已停止", "Scan stopped"),
                                 message: L("未保留部分结果；可重新扫描或换一个目录。",
                                            "Partial results were discarded. Rescan or pick another folder."),
                                 actionTitle: L("重新扫描", "Rescan")) { model.rescan() }
                }
                if !model.entries.isEmpty && !model.isScanning {
                    summaryBar
                }
                listArea
            }
            .padding(.horizontal, DS.pageInset)
            .padding(.bottom, DS.lg)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        }
        .onAppear { model.autoStartIfNeeded() }
    }

    // MARK: 路径与快捷入口

    private var pathBar: some View {
        PanelCard(padding: DS.md) {
            VStack(alignment: .leading, spacing: DS.sm) {
                HStack(spacing: DS.sm) {
                    Image(systemName: "folder.fill")
                        .font(.system(size: 12))
                        .foregroundStyle(Color.accentColor)
                    Text(model.scannedPath.isEmpty ? L("未选择目录", "No folder selected") : model.scannedPath)
                        .font(.system(size: 11.5, design: .monospaced))
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .textSelection(.enabled)
                    Spacer(minLength: DS.sm)
                    if model.isScanning {
                        Text(model.progressText)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                }
                HStack(spacing: 6) {
                    Text(L("快捷", "Quick"))
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                    ForEach(quickPaths, id: \.1) { item in
                        Button(item.0) { model.setQuick(item.1) }
                            .buttonStyle(.bordered)
                            .controlSize(.mini)
                    }
                }
            }
        }
    }

    private var breadcrumbBar: some View {
        HStack(spacing: DS.sm) {
            Button {
                model.goUp()
            } label: {
                Label(L("上一级", "Up"), systemImage: "arrow.up.left")
                    .font(.caption)
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            .disabled(model.isScanning)

            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 3) {
                    ForEach(Array(model.breadcrumb.enumerated()), id: \.offset) { index, path in
                        if index > 0 {
                            Image(systemName: "chevron.right")
                                .font(.system(size: 8, weight: .semibold))
                                .foregroundStyle(.tertiary)
                        }
                        let isLast = index == model.breadcrumb.count - 1
                        Button {
                            model.jump(to: index)
                        } label: {
                            Text(displayName(path))
                                .font(.caption)
                                .fontWeight(isLast ? .semibold : .regular)
                                .foregroundStyle(isLast ? Color.primary : Color.secondary)
                                .lineLimit(1)
                        }
                        .buttonStyle(.plain)
                        .disabled(model.isScanning)
                    }
                }
                .padding(.vertical, 2)
            }
            Spacer(minLength: DS.sm)
            if !model.parentPath.isEmpty {
                Text(L("父级：", "Parent: ") + model.parentPath)
                    .font(.system(size: 9.5, design: .monospaced))
                    .foregroundStyle(.tertiary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .frame(maxWidth: 200, alignment: .trailing)
            }
        }
    }

    private func displayName(_ path: String) -> String {
        if path == NSHomeDirectory() { return "~" }
        if path.hasPrefix(NSHomeDirectory() + "/") {
            return String(path.dropFirst(NSHomeDirectory().count + 1))
        }
        return (path as NSString).lastPathComponent.isEmpty ? path : (path as NSString).lastPathComponent
    }

    private var scanningBanner: some View {
        PanelCard(padding: DS.md) {
            HStack(spacing: DS.md) {
                ProgressView().controlSize(.small)
                VStack(alignment: .leading, spacing: 2) {
                    Text(L("正在只读扫描…", "Scanning (read-only)…")).font(.callout.weight(.medium))
                    Text(model.progressText).font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                Button(L("停止", "Stop")) { model.stop() }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
            }
        }
    }

    private var summaryBar: some View {
        HStack(alignment: .bottom, spacing: DS.xl) {
            StatChip(title: L("总计", "Total"), value: Fmt.bytes(Double(model.totalBytes)))
            StatChip(title: L("文件", "Files"), value: "\(model.totalFiles)")
            StatChip(title: L("项目", "Items"), value: "\(model.entries.count)")
            Spacer()
            Picker("", selection: $model.viewMode) {
                ForEach(DiskViewModel.ViewMode.allCases) { mode in
                    Text(mode.title).tag(mode)
                }
            }
            .pickerStyle(.segmented)
            .frame(width: 160)
            .labelsHidden()
        }
        .padding(.top, DS.xs)
    }

    // MARK: 列表

    @ViewBuilder
    private var listArea: some View {
        if model.stopped && !model.isScanning && model.entries.isEmpty {
            EmptyStateView(icon: "stop.circle",
                           title: L("扫描已停止", "Scan Stopped"),
                           message: L("扫描在完成前被停止，未保留部分结果。可重新扫描当前目录。",
                                      "The scan stopped before finishing and partial results were discarded. You can rescan this folder."),
                           actionTitle: L("重新扫描", "Rescan")) { model.rescan() }
                .frame(maxHeight: .infinity)
        } else if !model.hasScanned && !model.isScanning && model.errorText == nil {
            // 首屏：还没扫描过 —— 明确引导，不能误导成「空目录」。
            EmptyStateView(icon: "internaldrive",
                           title: L("选择目录开始分析", "Choose a folder to begin"),
                           message: L("选择目录或点击右上角「扫描」，按大小查看大文件与大目录。只读扫描，不会删除或移动任何文件。",
                                      "Choose a folder or press Scan to list large files and folders by size. Read-only; nothing is deleted or moved."),
                           actionTitle: L("扫描当前目录", "Scan This Folder")) { model.rescan() }
                .frame(maxHeight: .infinity)
        } else if !model.isScanning && model.entries.isEmpty && model.errorText == nil {
            EmptyStateView(icon: "folder",
                           title: L("该目录没有可显示的项目", "Nothing to Show"),
                           message: L("该目录为空，或没有可统计大小的项目。可返回上一级或换一个目录。",
                                      "This folder is empty or has nothing measurable. Go up a level or pick another folder."),
                           actionTitle: L("重新扫描", "Rescan")) { model.rescan() }
                .frame(maxHeight: .infinity)
        } else if model.entries.isEmpty && model.isScanning {
            EmptyStateView(icon: "hourglass",
                           title: L("正在扫描…", "Scanning…"),
                           message: L("大目录可能需要一些时间，可继续操作其他分区。",
                                      "Large folders can take a while. You can keep using other sections."))
                .frame(maxHeight: .infinity)
        } else {
            VStack(alignment: .leading, spacing: DS.sm) {
                if model.viewMode == .largeFiles {
                    HStack(spacing: DS.sm) {
                        Text(L("阈值", "Threshold")).font(.caption).foregroundStyle(.secondary)
                        Menu(Fmt.bytes(Double(model.largeFileThreshold))) {
                            ForEach([20, 100, 500, 1024], id: \.self) { mb in
                                Button("\(mb) MB") {
                                    model.largeFileThreshold = Int64(mb) * 1024 * 1024
                                    model.rescan()
                                }
                            }
                        }
                        .menuStyle(.borderlessButton)
                        .frame(width: 90)
                        Spacer()
                        Text(L("扫描时收集，修改阈值会重新扫描", "Collected during scan; changing it rescans"))
                            .font(.caption2)
                            .foregroundStyle(.tertiary)
                    }
                }
                entryList
            }
        }
    }

    private var entryList: some View {
        ScrollView {
            LazyVStack(spacing: 0) {
                let items: [DiskEntry] = model.viewMode == .items ? model.entries : model.largeFiles
                if items.isEmpty {
                    Text(L("未发现大于 \(Fmt.bytes(Double(model.largeFileThreshold))) 的单个文件",
                           "No files larger than \(Fmt.bytes(Double(model.largeFileThreshold)))"))
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, DS.xl)
                } else {
                    ForEach(Array(items.enumerated()), id: \.element.id) { index, entry in
                        if index > 0 {
                            Rectangle().fill(DS.divider).frame(height: DS.hairline)
                        }
                        entryRow(entry)
                    }
                }
            }
            .cardSurface(padding: nil)
        }
        .frame(maxHeight: .infinity)
    }

    private func entryRow(_ entry: DiskEntry) -> some View {
        let fraction = model.totalBytes > 0 ? Double(entry.bytes) / Double(model.totalBytes) : 0
        return HStack(spacing: 10) {
            Image(systemName: entry.isDir ? "folder.fill" : "doc.fill")
                .font(.system(size: 13))
                .foregroundStyle(entry.isDir ? Color.accentColor : Color.secondary)
                .frame(width: 18)
            VStack(alignment: .leading, spacing: 1) {
                Text(entry.name)
                    .font(.callout.weight(entry.isDir ? .medium : .regular))
                    .lineLimit(1)
                    .truncationMode(.middle)
                Text(entry.path)
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            Spacer(minLength: DS.sm)
            VStack(alignment: .trailing, spacing: 2) {
                Text(Fmt.bytes(Double(entry.bytes)))
                    .font(.system(size: 12, weight: .medium))
                    .monospacedDigit()
                HStack(spacing: 5) {
                    ZStack(alignment: .leading) {
                        Capsule().fill(DS.track).frame(width: 38, height: 3)
                        Capsule()
                            .fill(Color.accentColor.opacity(0.6))
                            .frame(width: max(1, 38 * CGFloat(min(max(fraction, 0), 1))), height: 3)
                    }
                    Text(String(format: "%.1f%%", fraction * 100))
                        .font(.system(size: 10))
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                        .frame(width: 36, alignment: .trailing)
                }
            }
            .frame(width: 96, alignment: .trailing)

            Button { revealInFinder(entry) } label: {
                Image(systemName: "folder")
                    .font(.system(size: 10.5, weight: .medium))
                    .foregroundStyle(.secondary)
                    .padding(4)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(L("在 Finder 中显示", "Reveal in Finder"))

            if entry.isDir {
                Image(systemName: "chevron.right")
                    .font(.system(size: 9, weight: .semibold))
                    .foregroundStyle(.tertiary)
                    .frame(width: 8)
            } else {
                Color.clear.frame(width: 8)
            }
        }
        .padding(.horizontal, DS.md)
        .padding(.vertical, DS.sm)
        .frame(minHeight: 44)
        .contentShape(Rectangle())
        .onTapGesture { if entry.isDir { model.drill(entry) } }
        .contextMenu {
            Button(L("在 Finder 中显示", "Reveal in Finder")) { revealInFinder(entry) }
        }
    }

    private func revealInFinder(_ entry: DiskEntry) {
        NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: entry.path)])
    }
}

extension DiskViewModel {
    /// 真实路径（realpath）：/tmp 等符号链接目录会被解析成 /private/tmp，
    /// 保证 walk 的前缀裁剪与 FileManager.enumerator 返回的路径一致。
    private static func canonicalPath(_ path: String) -> String {
        guard let resolved = realpath(path, nil) else { return path }
        defer { free(resolved) }
        return String(cString: resolved)
    }

    private static func encodeSelfTest(_ object: [String: Any]) -> String {
        guard let data = try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]),
              let text = String(data: data, encoding: .utf8) else {
            return "{\"mode\":\"disk\",\"ok\":false,\"error\":\"JSON 序列化失败\"}"
        }
        return text
    }

    /// 自测：fixture 覆盖稀疏文件/硬链接/符号链接，断言只按实际占用统计。
    static func fixtureSelfTestJSON() -> String {
        let fm = FileManager.default
        let root = "/tmp/otter-disk-fixture"
        try? fm.removeItem(atPath: root)
        try? fm.createDirectory(atPath: root, withIntermediateDirectories: true)
        fm.createFile(atPath: root + "/real.bin", contents: Data(count: 1_000_000))
        try? fm.linkItem(atPath: root + "/real.bin", toPath: root + "/hardlink.bin")
        // 2GB 稀疏文件：逻辑大小 2GB，实际占用接近 0（只按 allocated size 统计）。
        fm.createFile(atPath: root + "/sparse.bin", contents: Data())
        if let fh = FileHandle(forWritingAtPath: root + "/sparse.bin") {
            fh.truncateFile(atOffset: 2_000_000_000)
            fh.closeFile()
        }
        // 指向 /System 的符号链接，不应被跟随。
        try? fm.createSymbolicLink(atPath: root + "/syslink", withDestinationPath: "/System")

        // 故意传未解析的 /tmp 路径：walk 内部必须自己 realpath（生产修复点，防止前缀错位）。
        let scanRoot = URL(fileURLWithPath: root)
        let result = walk(url: scanRoot, limit: 1_000_000,
                          isCancelled: { false }, onProgress: { _, _ in })
        let real = (try? fm.attributesOfItem(atPath: root + "/real.bin")[.size] as? Int64) ?? 0
        let sparseLogical = (try? fm.attributesOfItem(atPath: root + "/sparse.bin")[.size] as? Int64) ?? 0
        let hardlinkCountedOnce = result.totalFiles == 2
        let sparseExcluded = result.totalBytes < 1_500_000
        let symlinkSkipped = !result.entries.contains { $0.name == "syslink" }
        let ok = result.error == nil && hardlinkCountedOnce && sparseExcluded && symlinkSkipped
        return encodeSelfTest([
            "mode": "disk-fixture",
            "ok": ok,
            "bytes": result.totalBytes,
            "files": result.totalFiles,
            "logicalRealFile": real,
            "logicalSparseFile": sparseLogical,
            "hardlinkCountedOnce": hardlinkCountedOnce,
            "sparseExcluded": sparseExcluded,
            "symlinkSkipped": symlinkSkipped,
            "error": result.error ?? ""
        ])
    }

    /// 自测：扫描指定目录并输出总量 + 前 10 项，用于和 du 对照。
    static func selfTestJSON(path: String) -> String {
        let url = URL(fileURLWithPath: (path as NSString).expandingTildeInPath)
        var isDir: ObjCBool = false
        let exists = FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir)
        guard exists, isDir.boolValue else {
            return encodeSelfTest([
                "mode": "disk-scan",
                "ok": false,
                "path": url.path,
                "bytes": 0,
                "files": 0,
                "truncated": false,
                "error": exists ? "目标不是目录：\(url.path)" : "目录不存在：\(url.path)"
            ])
        }
        // 故意传未解析的 /tmp 路径：walk 内部必须自己 realpath（生产修复点，防止前缀错位）。
        let scanRoot = URL(fileURLWithPath: url.path)
        let result = walk(url: scanRoot, limit: 1_000_000,
                          isCancelled: { false }, onProgress: { _, _ in })
        let top = result.entries.prefix(10).map { entry -> [String: Any] in
            ["name": entry.name, "bytes": entry.bytes, "isDir": entry.isDir]
        }
        return encodeSelfTest([
            "mode": "disk-scan",
            "ok": result.error == nil,
            "path": url.path,
            "scannedPath": canonicalPath(url.path),
            "bytes": result.totalBytes,
            "files": result.totalFiles,
            "truncated": result.truncated,
            "top": Array(top),
            "error": result.error ?? ""
        ])
    }
}
