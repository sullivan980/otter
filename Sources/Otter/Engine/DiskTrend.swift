import Foundation
import Darwin

// MARK: - 磁盘趋势外推（P3）
//
// 每日快照（卷挂载/首次打开磁盘分区时补记）→ 90 天环形缓冲 → Theil-Sen 稳健斜率
// + 残差 MAD 噪声地板 → 7/14/30 天三窗取拟合优度最好者。
//
// 关键取舍：
//   · 必须记录 purgeable：APFS 快照/可清除空间会让「已用」口径漂移，
//     只记 statfs free 会把系统回收误判成用户增长；
//   · 只有当 |slope| > 2×噪声地板才外推天数 —— 严禁对噪声做线性外推；
//   · 单日尖峰（如 40GB 备份）不得污染斜率：Theil-Sen 的击穿点约 29%，
//     一个离群点不会改变全部点对斜率的中位数；
//   · 单文件二进制、常驻 0：只在打开磁盘分区/记录快照时读，启动不加载。
struct DiskTrendSnapshot {
    var date: Date
    var freeBytes: Int64
    var purgeableBytes: Int64
    var totalBytes: Int64
    var dirs: [(path: String, bytes: Int64)]
}

struct DiskTrendContribution {
    var path: String
    var deltaBytes: Int64
    var share: Double
}

struct DiskTrendCurvePoint {
    var date: Date
    var usedBytes: Int64
}

struct DiskTrendAnalysis {
    var windowDays: Int
    var pointCount: Int
    var slopePerDay: Double       // free 的变化率，负值=空间在减少
    var noiseFloor: Double        // bytes/day
    var r2: Double
    var stable: Bool
    var daysToFull: Double?
    var daysLow: Double?
    var daysHigh: Double?
    var usedGrowthPerDay: Double  // = max(0, -slope)
    var contributions: [DiskTrendContribution]
    var latestFree: Int64
    var latestTotal: Int64
    var latestPurgeable: Int64
    var latestDate: Date
    var firstSnapshotDate: Date
    var curve: [DiskTrendCurvePoint]
}

final class DiskTrendStore {
    static let maxSnapshots = 90
    static let safetyMarginBytes: Int64 = 5 * 1024 * 1024 * 1024
    static let topDirectoryCount = 50

    let fileURL: URL

    init(fileURL: URL? = nil) {
        self.fileURL = fileURL ?? DiskTrendStore.defaultFileURL()
    }

    static func defaultFileURL() -> URL {
        let fm = FileManager.default
        let base = fm.urls(for: .cachesDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSTemporaryDirectory())
        let bundle = Bundle.main.bundleIdentifier ?? "com.ottermac.app"
        return base.appendingPathComponent(bundle, isDirectory: true)
            .appendingPathComponent("trend", isDirectory: true)
            .appendingPathComponent("disk-trend.bin")
    }

    // MARK: - 读写

    /// 按需读（75KB 级），调用方不长期持有。
    func load() -> [DiskTrendSnapshot] {
        guard let data = try? Data(contentsOf: fileURL) else { return [] }
        return DiskTrendStore.parse(data)
    }

    @discardableResult
    func save(_ snapshots: [DiskTrendSnapshot]) -> Bool {
        guard let data = DiskTrendStore.serialize(Array(snapshots.suffix(DiskTrendStore.maxSnapshots))) else {
            return false
        }
        let fm = FileManager.default
        try? fm.createDirectory(at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        let tmp = fileURL.appendingPathExtension("tmp-\(ProcessInfo.processInfo.processIdentifier)")
        do {
            try data.write(to: tmp, options: [.atomic])
            if fm.fileExists(atPath: fileURL.path) {
                _ = try fm.replaceItemAt(fileURL, withItemAt: tmp)
            } else {
                try fm.moveItem(at: tmp, to: fileURL)
            }
            return true
        } catch {
            try? fm.removeItem(atPath: tmp.path)
            return false
        }
    }

    /// 追加一条快照（自动截断到 90 天）。
    @discardableResult
    func append(_ snapshot: DiskTrendSnapshot) -> Bool {
        var snapshots = load()
        snapshots.append(snapshot)
        if snapshots.count > DiskTrendStore.maxSnapshots {
            snapshots = Array(snapshots.suffix(DiskTrendStore.maxSnapshots))
        }
        return save(snapshots)
    }

    /// 每天最多记一条（同日重复调用不写盘）；卷挂载变更由调用方 force。
    @discardableResult
    func recordIfNeeded(dirProvider: () -> [(path: String, bytes: Int64)],
                        now: Date = Date(),
                        force: Bool = false) -> Bool {
        var snapshots = load()
        if !force, let last = snapshots.last,
           Calendar.current.isDate(last.date, inSameDayAs: now) {
            return false
        }
        let snap = DiskTrendStore.currentSnapshot(date: now, dirProvider: dirProvider)
        snapshots.append(snap)
        return save(snapshots)
    }

    func analyze(now: Date = Date()) -> DiskTrendAnalysis? {
        DiskTrendStore.analyze(load(), now: now)
    }

    // MARK: - 快照采集

    /// 真实卷状态：statfs 取 free/total（与指标口径一致），purgeable 用
    /// volumeAvailableCapacityForImportantUsage − volumeAvailableCapacity 估算。
    static func currentSnapshot(date: Date = Date(),
                                dirProvider: () -> [(path: String, bytes: Int64)])
        -> DiskTrendSnapshot {
        var free: Int64 = 0
        var total: Int64 = 0
        var fs = statfs()
        if statfs("/", &fs) == 0 {
            let block = Int64(fs.f_bsize)
            total = Int64(fs.f_blocks) * block
            free = Int64(fs.f_bavail) * block
        }
        var purgeable: Int64 = 0
        let url = URL(fileURLWithPath: NSHomeDirectory())
        if let values = try? url.resourceValues(forKeys: [
            .volumeAvailableCapacityKey,
            .volumeAvailableCapacityForImportantUsageKey,
            .volumeTotalCapacityKey,
        ]) {
            let strict = Int64(values.volumeAvailableCapacity ?? 0)
            let important = values.volumeAvailableCapacityForImportantUsage ?? 0
            if important > strict { purgeable = important - strict }
            if total == 0, let t = values.volumeTotalCapacity { total = Int64(t) }
            if free == 0, strict > 0 { free = strict }
        }
        let dirs = Array(dirProvider().sorted { $0.bytes > $1.bytes }
            .prefix(DiskTrendStore.topDirectoryCount))
        return DiskTrendSnapshot(date: date, freeBytes: free, purgeableBytes: max(0, purgeable),
                                 totalBytes: total, dirs: dirs)
    }

    // MARK: - 分析（Theil-Sen + MAD + 三窗）

    static func analyze(_ snapshots: [DiskTrendSnapshot], now: Date = Date()) -> DiskTrendAnalysis? {
        guard snapshots.count >= 2 else { return nil }
        let sorted = snapshots.sorted { $0.date < $1.date }
        guard let latest = sorted.last, let first = sorted.first else { return nil }
        let day = 24.0 * 60 * 60

        var best: (window: Int, fit: Fit, points: [(x: Double, y: Double)])?
        for window in [7, 14, 30] {
            let cutoff = now.addingTimeInterval(-Double(window) * day)
            var points: [(x: Double, y: Double)] = []
            var seenDays = Set<Int>()
            for snap in sorted where snap.date >= cutoff {
                let stamp = Int(snap.date.timeIntervalSince1970 / day)
                if seenDays.contains(stamp) { continue }
                seenDays.insert(stamp)
                points.append((snap.date.timeIntervalSince1970 / day, Double(snap.freeBytes)))
            }
            guard points.count >= 3 else { continue }
            let span = (points.last?.x ?? 0) - (points.first?.x ?? 0)
            guard span >= 1 else { continue }
            guard let fit = fit(points) else { continue }
            if let current = best {
                if fit.r2 > current.fit.r2 + 0.02
                    || (abs(fit.r2 - current.fit.r2) <= 0.02 && points.count > current.points.count) {
                    best = (window, fit, points)
                }
            } else {
                best = (window, fit, points)
            }
        }
        guard let chosen = best else { return nil }

        let slope = chosen.fit.slope
        let stable = abs(slope) <= 2 * chosen.fit.noiseFloor || slope >= 0
        var days: Double? = nil
        var daysLow: Double? = nil
        var daysHigh: Double? = nil
        if !stable {
            let remaining = Double(latest.freeBytes - safetyMarginBytes)
            if remaining > 0, slope < 0 {
                days = remaining / (-slope)
                if chosen.fit.slopeHigh < 0 {
                    let low = remaining / (-chosen.fit.slopeHigh)   // 斜率绝对值更小 → 更晚
                    let high = remaining / (-chosen.fit.slopeLow)   // 绝对值更大 → 更早
                    daysLow = min(low, high)
                    daysHigh = max(low, high)
                }
            }
        }

        // 30 天用量曲线（卡片用；与拟合窗无关）。
        let cutoff30 = now.addingTimeInterval(-30 * day)
        var curve: [DiskTrendCurvePoint] = []
        for snap in sorted where snap.date >= cutoff30 {
            let used = max(0, snap.totalBytes - snap.freeBytes)
            if curve.last.map({ Int($0.date.timeIntervalSince1970 / day) == Int(snap.date.timeIntervalSince1970 / day) }) == true {
                curve[curve.count - 1] = DiskTrendCurvePoint(date: snap.date, usedBytes: used)
            } else {
                curve.append(DiskTrendCurvePoint(date: snap.date, usedBytes: used))
            }
        }

        // 归因：窗内首末快照的 per-dir delta 贡献（TOP3 增长目录）。
        let firstInWindow = sorted.filter { $0.date >= now.addingTimeInterval(-Double(chosen.window) * day) }.first ?? first
        var deltas: [(String, Int64)] = []
        var base: [String: Int64] = [:]
        for item in firstInWindow.dirs { base[item.path] = item.bytes }
        var positiveTotal: Int64 = 0
        for item in latest.dirs {
            guard let old = base[item.path] else { continue }
            let delta = item.bytes - old
            if delta > 0 {
                deltas.append((item.path, delta))
                positiveTotal += delta
            }
        }
        deltas.sort { $0.1 > $1.1 }
        let contributions = deltas.prefix(3).map { item in
            DiskTrendContribution(path: item.0, deltaBytes: item.1,
                                  share: positiveTotal > 0 ? Double(item.1) / Double(positiveTotal) : 0)
        }

        return DiskTrendAnalysis(windowDays: chosen.window,
                                 pointCount: chosen.points.count,
                                 slopePerDay: slope,
                                 noiseFloor: chosen.fit.noiseFloor,
                                 r2: chosen.fit.r2,
                                 stable: stable,
                                 daysToFull: days,
                                 daysLow: daysLow,
                                 daysHigh: daysHigh,
                                 usedGrowthPerDay: max(0, -slope),
                                 contributions: contributions,
                                 latestFree: latest.freeBytes,
                                 latestTotal: latest.totalBytes,
                                 latestPurgeable: latest.purgeableBytes,
                                 latestDate: latest.date,
                                 firstSnapshotDate: first.date,
                                 curve: curve)
    }

    struct Fit {
        var slope: Double
        var intercept: Double
        var noiseFloor: Double
        var r2: Double
        var slopeLow: Double
        var slopeHigh: Double
    }

    /// Theil-Sen：全部点对斜率取中位数；残差 MAD 作为噪声地板；秩置信区间。
    static func fit(_ raw: [(x: Double, y: Double)]) -> Fit? {
        let points = raw.sorted { $0.x < $1.x }
        let n = points.count
        guard n >= 3 else { return nil }
        var slopes: [Double] = []
        slopes.reserveCapacity(n * (n - 1) / 2)
        for i in 0..<n {
            for j in (i + 1)..<n {
                let dx = points[j].x - points[i].x
                if abs(dx) < 1e-9 { continue }
                slopes.append((points[j].y - points[i].y) / dx)
            }
        }
        guard !slopes.isEmpty else { return nil }
        slopes.sort()
        let slope = median(slopes)
        let intercept = median(points.map { $0.y - slope * $0.x })
        let residuals = points.map { $0.y - (intercept + slope * $0.x) }
        let mad = median(residuals.map { abs($0) })
        let span = max(1e-9, (points.last?.x ?? 0) - (points.first?.x ?? 0))
        let noiseFloor = 1.4826 * mad / span
        let mean = points.reduce(0.0) { $0 + $1.y } / Double(n)
        let ssRes = residuals.reduce(0.0) { $0 + $1 * $1 }
        let ssTot = points.reduce(0.0) { $0 + ($1.y - mean) * ($1.y - mean) }
        let r2: Double = ssTot > 0 ? max(-1, min(1, 1 - ssRes / ssTot)) : (abs(slope) < 1e-9 ? 1 : 0)

        let pairCount = slopes.count
        let sigma = (Double(n * (n - 1) * (2 * n + 5)) / 18.0).squareRoot()
        var rank = Int((Double(pairCount) - 1.96 * sigma) / 2)
        rank = max(1, min(pairCount / 2, rank))
        let low = slopes[rank - 1]
        let high = slopes[pairCount - rank]
        return Fit(slope: slope, intercept: intercept, noiseFloor: noiseFloor,
                   r2: r2, slopeLow: low, slopeHigh: high)
    }

    private static func median(_ values: [Double]) -> Double {
        guard !values.isEmpty else { return 0 }
        let sorted = values.sorted()
        let mid = sorted.count / 2
        if sorted.count % 2 == 0 { return (sorted[mid - 1] + sorted[mid]) / 2 }
        return sorted[mid]
    }

    // MARK: - 二进制格式
    //
    // header(64B): magic "OTTERDRT" + version + count + stringsBytes + checksum
    // snapshot: timestamp(8) free(8) purgeable(8) total(8) dirCount(2) [offset(4) bytes(8)]*
    // strings: NUL 分隔路径表

    static let magic: [UInt8] = Array("OTTERDRT".utf8)
    static let version: UInt32 = 1
    static let headerSize = 64

    private static func serialize(_ snapshots: [DiskTrendSnapshot]) -> Data? {
        var strings = Data()
        var offsets: [String: UInt32] = [:]
        var payload = Data()
        for snap in snapshots {
            var dirsData = Data()
            var count: UInt16 = 0
            for item in snap.dirs.prefix(Int(UInt16.max)) {
                if offsets[item.path] == nil {
                    offsets[item.path] = UInt32(strings.count)
                    strings.append(contentsOf: item.path.utf8)
                    strings.append(0)
                }
                dirsData.appendLE(offsets[item.path] ?? 0)
                dirsData.appendLE(UInt64(bitPattern: item.bytes))
                count += 1
            }
            payload.appendLEDouble(snap.date.timeIntervalSince1970)
            payload.appendLE(UInt64(bitPattern: snap.freeBytes))
            payload.appendLE(UInt64(bitPattern: snap.purgeableBytes))
            payload.appendLE(UInt64(bitPattern: snap.totalBytes))
            payload.appendLE(count)
            payload.append(dirsData)
        }
        let body = payload + strings
        var header = Data()
        header.append(contentsOf: magic)
        header.appendLE(version)
        header.appendLE(UInt32(snapshots.count))
        header.appendLE(UInt64(strings.count))
        header.appendLE(fnv1a(body))
        while header.count < headerSize { header.append(0) }
        return header + body
    }

    private static func parse(_ data: Data) -> [DiskTrendSnapshot] {
        guard data.count >= headerSize else { return [] }
        guard [UInt8](data[0..<8]) == magic, readU32(data, 8) == version else { return [] }
        let count = Int(readU32(data, 12))
        let stringsBytes = Int(readU64(data, 16))
        let checksum = readU64(data, 24)
        guard count >= 0, count <= maxSnapshots + 5 else { return [] }
        let body = data.subdata(in: headerSize..<data.count)
        guard fnv1a(body) == checksum else { return [] }
        guard stringsBytes <= body.count else { return [] }
        let stringsStart = body.count - stringsBytes
        let strings = body.subdata(in: stringsStart..<body.count)

        var snapshots: [DiskTrendSnapshot] = []
        var off = 0
        for _ in 0..<count {
            guard off + 34 <= stringsStart else { return [] }
            let date = Date(timeIntervalSince1970: readDouble(body, off))
            let free = Int64(bitPattern: readU64(body, off + 8))
            let purgeable = Int64(bitPattern: readU64(body, off + 16))
            let total = Int64(bitPattern: readU64(body, off + 24))
            let dirCount = Int(readU16(body, off + 32))
            off += 34
            guard off + dirCount * 12 <= stringsStart else { return [] }
            var dirs: [(path: String, bytes: Int64)] = []
            dirs.reserveCapacity(dirCount)
            for _ in 0..<dirCount {
                let offset = Int(readU32(body, off))
                let bytes = Int64(bitPattern: readU64(body, off + 4))
                off += 12
                if let path = readString(strings, offset) {
                    dirs.append((path, bytes))
                }
            }
            snapshots.append(DiskTrendSnapshot(date: date, freeBytes: free,
                                               purgeableBytes: purgeable,
                                               totalBytes: total, dirs: dirs))
        }
        return snapshots
    }

    private static func readString(_ arena: Data, _ offset: Int) -> String? {
        guard offset >= 0, offset < arena.count else { return nil }
        var end = offset
        while end < arena.count, arena[end] != 0 { end += 1 }
        return String(data: arena.subdata(in: offset..<end), encoding: .utf8)
    }

    private static func fnv1a(_ data: Data) -> UInt64 {
        var hash: UInt64 = 0xcbf29ce484222325
        data.withUnsafeBytes { raw in
            for byte in raw {
                hash ^= UInt64(byte)
                hash = hash &* 0x100000001b3
            }
        }
        return hash
    }

    private static func readU16(_ d: Data, _ off: Int) -> UInt16 {
        d.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: off, as: UInt16.self) }
    }
    private static func readU32(_ d: Data, _ off: Int) -> UInt32 {
        d.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: off, as: UInt32.self) }
    }
    private static func readU64(_ d: Data, _ off: Int) -> UInt64 {
        d.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: off, as: UInt64.self) }
    }
    private static func readDouble(_ d: Data, _ off: Int) -> Double {
        Double(bitPattern: readU64(d, off))
    }
}

private extension Data {
    mutating func appendLE<T: FixedWidthInteger>(_ value: T) {
        var v = value.littleEndian
        Swift.withUnsafeBytes(of: &v) { append(contentsOf: $0) }
    }
    mutating func appendLEDouble(_ value: Double) {
        appendLE(value.bitPattern)
    }
}
// MARK: - 自测（OTTER_SELFTEST=trend-fixture；只写 /tmp）

extension DiskTrendStore {
    /// 确定性伪随机（避免每次跑自测的数字漂移）。
    private struct LCG {
        var state: UInt64
        init(seed: UInt64) { state = seed &* 6364136223846793005 &+ 1442695040888963407 }
        mutating func nextUnit() -> Double {
            state = state &* 6364136223846793005 &+ 1442695040888963407
            let v = Double((state >> 11) & 0xFFFFFFFF) / Double(0xFFFFFFFF)
            return v * 2 - 1
        }
    }

    static func selfTestJSON() -> String {
        func json(_ object: [String: Any]) -> String {
            guard let data = try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]),
                  let text = String(data: data, encoding: .utf8) else {
                return "{\"mode\":\"trend-fixture\",\"ok\":false,\"error\":\"JSON 序列化失败\"}"
            }
            return text
        }
        let gb = 1024.0 * 1024 * 1024
        let base = Date(timeIntervalSince1970: 1_800_000_000)
        func stamp(_ day: Int) -> Date { base.addingTimeInterval(Double(day) * 86_400) }
        func snapshot(_ day: Int, _ free: Double, purgeable: Int64 = 0,
                      dirs: [(path: String, bytes: Int64)] = []) -> DiskTrendSnapshot {
            DiskTrendSnapshot(date: stamp(day), freeBytes: Int64(free),
                              purgeableBytes: purgeable,
                              totalBytes: Int64(460 * gb), dirs: dirs)
        }

        // 1) 已知斜率 -1GB/天 + 注入噪声：斜率误差 <10%。
        var rng = LCG(seed: 42)
        var known: [DiskTrendSnapshot] = []
        for day in 0..<30 {
            let free = (100.0 - Double(day)) * gb + rng.nextUnit() * 0.2 * gb
            known.append(snapshot(day, free))
        }
        let knownAnalysis = analyze(known, now: stamp(29))
        let knownSlope = knownAnalysis?.slopePerDay ?? 0
        let knownError = abs((knownSlope + gb) / gb) * 100

        // 2) 平稳序列（纯噪声）：必须输出「平稳」，不得给假天数。
        var flatRng = LCG(seed: 99)
        var flat: [DiskTrendSnapshot] = []
        for day in 0..<30 {
            flat.append(snapshot(day, 50 * gb + flatRng.nextUnit() * 0.5 * gb))
        }
        let flatAnalysis = analyze(flat, now: stamp(29))

        // 3) 单日 40GB 尖峰（模拟一次性备份）：Theil-Sen 斜率不被污染。
        rng = LCG(seed: 42)
        var spike: [DiskTrendSnapshot] = []
        for day in 0..<30 {
            var free = (100.0 - Double(day)) * gb + rng.nextUnit() * 0.2 * gb
            if day == 12 { free += 40 * gb }
            spike.append(snapshot(day, free))
        }
        let spikeAnalysis = analyze(spike, now: stamp(29))
        let spikeSlope = spikeAnalysis?.slopePerDay ?? 0
        let spikeError = abs((spikeSlope + gb) / gb) * 100

        // 4) 归因：per-dir delta 的贡献份额，TOP1 应为增长最快的 Library。
        var attributed: [DiskTrendSnapshot] = []
        for day in 0..<30 {
            let dirs: [(path: String, bytes: Int64)] = [
                ("~/Library", Int64(10 * gb + Double(day) * 1.0 * gb)),
                ("~/Downloads", Int64(5 * gb + Double(day) * 0.2 * gb)),
                ("~/Documents", Int64(8 * gb)),
            ]
            attributed.append(snapshot(day, 100 * gb - Double(day) * 1.2 * gb, dirs: dirs))
        }
        let attributedAnalysis = analyze(attributed, now: stamp(29))

        // 5) 二进制持久化 / 90 天环形缓冲 / purgeable 往返。
        let fileURL = URL(fileURLWithPath: "/tmp/otter-disk-trend-fixture.bin")
        try? FileManager.default.removeItem(at: fileURL)
        let store = DiskTrendStore(fileURL: fileURL)
        var many: [DiskTrendSnapshot] = []
        for day in 0..<95 {
            var dirs: [(path: String, bytes: Int64)] = []
            for i in 0..<50 {
                dirs.append(("~/Library/Developer/Subdirectory-\(i)", Int64((day + i) * 1_048_576)))
            }
            many.append(snapshot(day, 200 * gb - Double(day) * gb, purgeable: Int64(123_456_789), dirs: dirs))
        }
        let saved = store.save(many)
        let loaded = store.load()
        let fileBytes = (try? FileManager.default.attributesOfItem(atPath: fileURL.path)[.size] as? Int) ?? 0
        let capOK = saved && loaded.count == 90
        let purgeableRoundTrip = loaded.first?.purgeableBytes == 123_456_789
            && loaded.last?.purgeableBytes == 123_456_789
        let firstAfterCap = loaded.first.map { Int($0.date.timeIntervalSince(base) / 86_400) } ?? -1
        let lastAfterCap = loaded.last.map { Int($0.date.timeIntervalSince(base) / 86_400) } ?? -1

        // 6) 空态 / 单点不输出趋势；真实卷快照必带 free/total/purgeable 字段。
        let emptyNil = analyze([], now: stamp(0)) == nil
        let onePointNil = analyze([snapshot(0, 100 * gb)], now: stamp(0)) == nil
        let real = currentSnapshot(date: stamp(0), dirProvider: { [("~/Library", Int64(12 * gb))] })

        let ok = knownAnalysis != nil && knownError < 10
            && flatAnalysis != nil && flatAnalysis!.stable && flatAnalysis!.daysToFull == nil
            && spikeAnalysis != nil && spikeError < 10
            && attributedAnalysis?.contributions.first?.path == "~/Library"
            && (attributedAnalysis?.contributions.first?.share ?? 0) > 0.7
            && capOK && purgeableRoundTrip && firstAfterCap == 5 && lastAfterCap == 94
            && fileBytes > 10_000 && fileBytes < 120_000
            && emptyNil && onePointNil
            && real.totalBytes > 0 && real.freeBytes > 0 && real.purgeableBytes >= 0

        return json([
            "mode": "trend-fixture",
            "ok": ok,
            "knownFitSlope": knownSlope,
            "knownTrueSlope": -gb,
            "slopeErrorPct": knownError,
            "knownWindowDays": knownAnalysis?.windowDays ?? -1,
            "knownPointCount": knownAnalysis?.pointCount ?? -1,
            "knownStable": knownAnalysis?.stable ?? true,
            "knownDays": knownAnalysis?.daysToFull ?? -1,
            "knownDaysLow": knownAnalysis?.daysLow ?? -1,
            "knownDaysHigh": knownAnalysis?.daysHigh ?? -1,
            "flatStable": flatAnalysis?.stable ?? false,
            "flatDays": flatAnalysis?.daysToFull ?? -1,
            "flatSlopeAbs": abs(flatAnalysis?.slopePerDay ?? 0),
            "flatNoiseFloor": flatAnalysis?.noiseFloor ?? -1,
            "spikeFitSlope": spikeSlope,
            "spikeErrorPct": spikeError,
            "attributionTop": attributedAnalysis?.contributions.first?.path ?? "",
            "attributionShare": attributedAnalysis?.contributions.first?.share ?? -1,
            "attributionCount": attributedAnalysis?.contributions.count ?? -1,
            "saved": saved,
            "loadedCount": loaded.count,
            "capOK": capOK,
            "firstAfterCapDay": firstAfterCap,
            "lastAfterCapDay": lastAfterCap,
            "fileBytes": fileBytes,
            "purgeableRoundTrip": purgeableRoundTrip,
            "emptyNil": emptyNil,
            "onePointNil": onePointNil,
            "realTotal": real.totalBytes,
            "realFree": real.freeBytes,
            "realPurgeable": real.purgeableBytes,
            "realDirs": real.dirs.count,
        ])
    }
}
