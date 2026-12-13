import Foundation

// MARK: - 应用体积的跨会话缓存
//
// 「已知体积的复用」：应用本体体积（递归 allocatedSize）在两次会话之间很少变化，
// 把 path → (size, mtime) 落到 Caches 下，命中且 mtime 未变就直接用缓存值；
// mtime 变了才重新递归统计。缓存文件本身可随时删除，损坏/超限都按「重建」处理。
//
// 轻量化约束：
//   · 不做任何后台轮询：只有调用方读/写时才碰磁盘；
//   · 写盘节流：回填过程中最多每 5s 合并写一次，离开分区/停止时 force 补一次；
//   · 文件上限 1MB、条目上限 5000（超出按最近使用淘汰）；
//   · 读失败/JSON 损坏/超限 → 丢弃重建，绝不 crash。

/// 单条缓存：体积 + 记录时的路径 mtime（unix 秒）。
struct UninstallSizeCacheEntry: Codable {
    var size: Int64
    var mtime: Int64
}

final class UninstallSizeCache {
    static let maxEntries = 5000
    static let maxFileBytes = 1_000_000
    static let writeInterval: TimeInterval = 5

    let fileURL: URL

    private var loaded = false
    private var entries: [String: UninstallSizeCacheEntry] = [:]
    /// 会话内最近使用顺序（末尾最新）；跨会话近似按加载顺序。
    private var recency: [String] = []
    private var lastWrite = Date.distantPast
    private let lock = NSLock()

    init(fileURL: URL? = nil) {
        self.fileURL = fileURL ?? Self.defaultFileURL()
    }

    /// 可重建数据放 Caches（系统可随时清理，且不占备份体积）。
    static func defaultFileURL() -> URL {
        let fm = FileManager.default
        let base = fm.urls(for: .cachesDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSTemporaryDirectory())
        let bundle = Bundle.main.bundleIdentifier ?? "com.ottermac.app"
        return base.appendingPathComponent(bundle, isDirectory: true)
            .appendingPathComponent("sizes.json")
    }

    static func mtimeSeconds(at path: String) -> Int64? {
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: path),
              let date = attrs[.modificationDate] as? Date else { return nil }
        return Int64(date.timeIntervalSince1970)
    }

    // MARK: 读写

    /// 命中规则：缓存有记录、路径存在、mtime 未变 → 返回体积；否则 nil（需要重算）。
    func cachedSize(atPath path: String) -> Int64? {
        lock.lock()
        defer { lock.unlock() }
        loadIfNeededLocked()
        guard let entry = entries[path], let mtime = Self.mtimeSeconds(at: path), mtime == entry.mtime else {
            return nil
        }
        touchLocked(path)
        return entry.size
    }

    /// 记录一个实时计算出的体积（路径 mtime 取不到时按不缓存处理）。
    func store(path: String, size: Int64) {
        guard let mtime = Self.mtimeSeconds(at: path) else { return }
        lock.lock()
        defer { lock.unlock() }
        loadIfNeededLocked()
        entries[path] = UninstallSizeCacheEntry(size: size, mtime: mtime)
        touchLocked(path)
        trimLocked()
    }

    /// 节流写盘：回填过程中最多 5s 一次；离开分区/停止时 force。
    func flushIfNeeded(force: Bool = false, now: Date = Date()) {
        lock.lock()
        defer { lock.unlock() }
        loadIfNeededLocked()
        guard !entries.isEmpty else { return }
        if !force, now.timeIntervalSince(lastWrite) < Self.writeInterval { return }
        lastWrite = now
        saveLocked()
    }

    // MARK: 内部

    private func loadIfNeededLocked() {
        guard !loaded else { return }
        loaded = true
        let fm = FileManager.default
        guard let attrs = try? fm.attributesOfItem(atPath: fileURL.path),
              let size = attrs[.size] as? Int,
              size <= Self.maxFileBytes,
              let data = try? Data(contentsOf: fileURL),
              let decoded = try? JSONDecoder().decode([String: UninstallSizeCacheEntry].self, from: data) else {
            // 不存在 / 损坏 / 超 1MB：直接丢弃，后续按需重建（不 crash）。
            entries = [:]
            recency = []
            try? fm.removeItem(at: fileURL)
            return
        }
        entries = decoded
        recency = Array(decoded.keys)
        trimLocked()
    }

    private func touchLocked(_ path: String) {
        if let index = recency.firstIndex(of: path) {
            recency.remove(at: index)
        }
        recency.append(path)
    }

    private func trimLocked() {
        while entries.count > Self.maxEntries, let oldest = recency.first {
            recency.removeFirst()
            entries.removeValue(forKey: oldest)
        }
    }

    private func saveLocked() {
        trimLocked()
        let fm = FileManager.default
        try? fm.createDirectory(at: fileURL.deletingLastPathComponent(),
                                withIntermediateDirectories: true)
        guard var data = try? JSONEncoder().encode(entries) else { return }
        // 编码后仍超 1MB：按最近使用淘汰最旧的，直到降到上限内。
        while data.count > Self.maxFileBytes, let oldest = recency.first {
            recency.removeFirst()
            entries.removeValue(forKey: oldest)
            guard let next = try? JSONEncoder().encode(entries) else { return }
            data = next
        }
        let tmp = fileURL.appendingPathExtension("tmp-\(ProcessInfo.processInfo.processIdentifier)")
        do {
            try data.write(to: tmp, options: [.atomic])
            if fm.fileExists(atPath: fileURL.path) {
                _ = try fm.replaceItemAt(fileURL, withItemAt: tmp)
            } else {
                try fm.moveItem(at: tmp, to: fileURL)
            }
        } catch {
            try? fm.removeItem(at: tmp)
        }
    }
}
