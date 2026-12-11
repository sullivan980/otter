import Foundation

// MARK: - 哨兵日志（日报素材 / 未来「哨兵日志页」地基）
//
// 告警只写一条很轻的记录：时间、谁（进程/指标）、平时 vs 现在、是否已处置。
// 内存中最多保留 200 条（约 <50KB），并可选落盘到
// ~/Library/Application Support/Otter/sentinel-log.json。
//
// 写入只发生在「告警真正触发」时（低频），不在采样热路径上；读取由日报在
// 当日首次采样时做一次。文件损坏/版本不符时静默清空并从下一条开始重建，
// 与 DiskTrend / DiskIndex 的「损坏自愈」约定一致，不打扰用户。

struct SentinelLogEntry: Codable, Equatable {
    /// 稳定 id：通知动作/未来处置页可用它回写 handled。
    var id: String
    /// 告警时刻（Unix 秒）。
    var at: Date
    /// proc_baseline / system_baseline / cpu / mem / disk
    var kind: String
    /// 进程名，或「CPU / 内存 / 磁盘」指标名。
    var subject: String
    /// 「平常值」：哨兵用 p95，阈值告警用阈值本身。
    var usual: Double?
    /// 当前值。
    var current: Double?
    /// usual/current 的单位，默认百分比。
    var unit: String
    /// 是否已处置（通知点开/未来日志页标记）。当前只记录，不自动改。
    var handled: Bool
    /// 一行原始告警文案（不参与日报摘要，便于未来日志页展开）。
    var detail: String

    init(id: String = UUID().uuidString,
         at: Date = Date(),
         kind: String,
         subject: String,
         usual: Double? = nil,
         current: Double? = nil,
         unit: String = "%",
         handled: Bool = false,
         detail: String = "") {
        self.id = id
        self.at = at
        self.kind = kind
        self.subject = subject
        self.usual = usual
        self.current = current
        self.unit = unit
        self.handled = handled
        self.detail = detail
    }

    var isSentinel: Bool { kind == "proc_baseline" || kind == "system_baseline" }

    /// 本机化的「平常 → 当前」一行，给未来日志页/报告复用。
    func comparisonText() -> String {
        func v(_ value: Double?) -> String {
            guard let value = value else { return "—" }
            if unit == "%" { return String(format: "%.1f%%", value) }
            return String(format: "%.1f %@", value, unit)
        }
        return "\(v(usual)) → \(v(current))"
    }
}

private struct SentinelLogFile: Codable {
    var version: Int
    var entries: [SentinelLogEntry]
}

final class SentinelLogStore {
    static let shared = SentinelLogStore()
    static let maxEntries = 200
    static let fileVersion = 1

    let fileURL: URL
    private let persist: Bool
    private let lock = NSLock()
    private var loaded = false
    private var cache: [SentinelLogEntry] = []
    private var repairs = 0
    private var lastWriteOK = true

    init(fileURL: URL? = nil, persist: Bool = true) {
        self.fileURL = fileURL ?? SentinelLogStore.defaultFileURL()
        self.persist = persist
    }

    static func defaultFileURL() -> URL {
        if let raw = ProcessInfo.processInfo.environment["OTTER_SENTINEL_LOG_PATH"], !raw.isEmpty {
            return URL(fileURLWithPath: raw)
        }
        let fm = FileManager.default
        let base = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Application Support")
        return base.appendingPathComponent("Otter", isDirectory: true)
            .appendingPathComponent("sentinel-log.json")
    }

    // MARK: - 读

    func all() -> [SentinelLogEntry] {
        lock.lock()
        defer { lock.unlock() }
        ensureLoadedLocked()
        return cache
    }

    /// 最近 hours 小时内的记录（新的在后）。
    func recent(hours: Double = 24, now: Date = Date()) -> [SentinelLogEntry] {
        let cutoff = now.addingTimeInterval(-max(0, hours) * 3600)
        return all().filter { $0.at >= cutoff && $0.at <= now.addingTimeInterval(300) }
    }

    /// 最近一条告警时刻（表情态冷启动恢复用）。
    func latestAlertDate() -> Date? {
        all().last?.at
    }

    /// 最近 24h 最吵的进程/指标 + 次数；没有告警返回 nil。
    func noisiest(hours: Double = 24, now: Date = Date()) -> (subject: String, count: Int, total: Int)? {
        let rows = recent(hours: hours, now: now)
        guard !rows.isEmpty else { return nil }
        var counts: [String: Int] = [:]
        for row in rows {
            let key = row.subject.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !key.isEmpty else { continue }
            counts[key, default: 0] += 1
        }
        guard let top = counts.max(by: { lhs, rhs in
            lhs.value == rhs.value ? lhs.key > rhs.key : lhs.value < rhs.value
        }) else { return nil }
        return (top.key, top.value, rows.count)
    }

    var count: Int {
        lock.lock()
        defer { lock.unlock() }
        ensureLoadedLocked()
        return cache.count
    }

    var repairCount: Int {
        lock.lock()
        defer { lock.unlock() }
        ensureLoadedLocked()
        return repairs
    }

    var lastWriteSucceeded: Bool {
        lock.lock()
        defer { lock.unlock() }
        return lastWriteOK
    }

    var fileSizeBytes: Int {
        (try? FileManager.default.attributesOfItem(atPath: fileURL.path)[.size] as? Int) ?? 0
    }

    // MARK: - 写

    /// 追加一条；内存环形截断到 200 条。落盘失败不影响内存记录。
    /// 返回实际写入的记录（通知动作可拿 id 回写 handled）；nil 表示未写入。
    @discardableResult
    func append(_ entry: SentinelLogEntry) -> SentinelLogEntry? {
        lock.lock()
        defer { lock.unlock() }
        ensureLoadedLocked()
        cache.append(entry)
        if cache.count > SentinelLogStore.maxEntries {
            cache = Array(cache.suffix(SentinelLogStore.maxEntries))
        }
        guard persist else { return entry }
        lastWriteOK = saveLocked()
        return entry
    }

    /// 标记已处置（未来通知动作/日志页用；当前不会自动调用）。
    @discardableResult
    func markHandled(id: String) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        ensureLoadedLocked()
        guard let idx = cache.firstIndex(where: { $0.id == id }) else { return false }
        cache[idx].handled = true
        if persist { lastWriteOK = saveLocked() }
        return true
    }

    func removeAll() {
        lock.lock()
        defer { lock.unlock() }
        cache.removeAll(keepingCapacity: false)
        loaded = true
        if persist { lastWriteOK = saveLocked() }
    }

    // MARK: - 内部

    private func ensureLoadedLocked() {
        guard !loaded else { return }
        loaded = true
        guard persist, let data = try? Data(contentsOf: fileURL) else { return }
        guard let file = try? JSONDecoder().decode(SentinelLogFile.self, from: data),
              file.version == SentinelLogStore.fileVersion,
              file.entries.count <= SentinelLogStore.maxEntries * 2 else {
            // 损坏 / 版本不符 / 异常膨胀：静默自愈，下一次 append 覆盖成干净文件。
            repairs += 1
            try? FileManager.default.removeItem(at: fileURL)
            return
        }
        cache = Array(file.entries.suffix(SentinelLogStore.maxEntries))
    }

    @discardableResult
    private func saveLocked() -> Bool {
        let file = SentinelLogFile(version: SentinelLogStore.fileVersion,
                                   entries: Array(cache.suffix(SentinelLogStore.maxEntries)))
        guard let data = try? JSONEncoder().encode(file) else { return false }
        let fm = FileManager.default
        do {
            try fm.createDirectory(at: fileURL.deletingLastPathComponent(),
                                   withIntermediateDirectories: true)
            let tmp = fileURL.appendingPathExtension("tmp-\(ProcessInfo.processInfo.processIdentifier)")
            try data.write(to: tmp, options: [.atomic])
            if fm.fileExists(atPath: fileURL.path) {
                _ = try fm.replaceItemAt(fileURL, withItemAt: tmp)
            } else {
                try fm.moveItem(at: tmp, to: fileURL)
            }
            return true
        } catch {
            return false
        }
    }
}
