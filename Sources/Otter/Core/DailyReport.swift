import Foundation

// MARK: - 海獭日报（模板规则引擎，零 LLM / 零网络）
//
// 输入全部来自现成只读数据：
//   · DiskTrend 最近两条快照的「已用 = total - free」差 + 逐目录 delta（TOP1）；
//   · SentinelLog 最近 24h 的告警摘要（最吵进程/指标 + 次数）；
//   · DiskTrend 的 days-left 外推（平稳就明确说平稳）。
// 输出固定三行；每个槽位 3 个中文/英文句式，按天号轮换，缺素材时走降级文案。
// 模板合成是纯字符串替换，单次毫秒级，不启动任何定时器或后台任务。

enum DailyReportLanguage {
    case zh
    case en

    var isEnglish: Bool { self == .en }
}

enum DailyReportForecast: Equatable {
    case days(Int)
    case stable(Int)
    case unknown
    case missing
}

struct DailyReportContext: Equatable {
    /// 最近两条快照相隔的「已用」增量；nil = 快照不够/过期，0 = 基本没变。
    var diskDelta: Int64?
    /// 增长最多的目录名（已短化）；nil = 没有正增长/缺快照。
    var diskTopName: String?
    /// 哨兵日志总条数；nil = 日志不可读（区别于 0 = 风平浪静）。
    var sentinelTotal: Int?
    var sentinelTopName: String?
    var sentinelTopCount: Int?
    var forecast: DailyReportForecast = .missing

    static let empty = DailyReportContext(diskDelta: nil, diskTopName: nil,
                                          sentinelTotal: nil, sentinelTopName: nil,
                                          sentinelTopCount: nil, forecast: .missing)

    /// 生产采集：只读本地文件，不额外扫描目录。
    static func gather(now: Date = Date()) -> DailyReportContext {
        let snapshots = DiskTrendStore().load()
        let entries = SentinelLogStore.shared.recent(hours: 24, now: now)
        let analysis = DiskTrendStore.analyze(snapshots, now: now)
        return make(snapshots: snapshots, entries: entries, analysis: analysis, now: now)
    }

    /// 自测/截图注入：显式传入快照与日志，绝不读用户文件。
    static func make(snapshots: [DiskTrendSnapshot]?,
                     entries: [SentinelLogEntry]?,
                     analysis: DiskTrendAnalysis?,
                     now: Date = Date()) -> DailyReportContext {
        var ctx = DailyReportContext.empty
        if let snapshots = snapshots, snapshots.count >= 2 {
            let sorted = snapshots.sorted { $0.date < $1.date }
            let latest = sorted[sorted.count - 1]
            let previous = sorted[sorted.count - 2]
            // 超过 48h 的旧趋势不再冒充「昨天」；日报走降级文案。
            if now.timeIntervalSince(latest.date) <= 48 * 3600 {
                let usedNow = latest.totalBytes - latest.freeBytes
                let usedBefore = previous.totalBytes - previous.freeBytes
                var delta = usedNow - usedBefore
                if latest.totalBytes == 0 || previous.totalBytes == 0 {
                    delta = previous.freeBytes - latest.freeBytes
                }
                ctx.diskDelta = delta
                if delta > 0 {
                    var base: [String: Int64] = [:]
                    for item in previous.dirs { base[item.path] = item.bytes }
                    var best: (path: String, bytes: Int64)?
                    for item in latest.dirs {
                        guard let old = base[item.path] else { continue }
                        let growth = item.bytes - old
                        if growth > 0, growth > (best?.bytes ?? 0) {
                            best = (item.path, growth)
                        }
                    }
                    if let best = best { ctx.diskTopName = shortName(best.path) }
                }
            }
        }

        if let entries = entries {
            ctx.sentinelTotal = entries.count
            if !entries.isEmpty {
                var counts: [String: Int] = [:]
                for entry in entries {
                    let name = entry.subject.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !name.isEmpty { counts[name, default: 0] += 1 }
                }
                if let top = counts.max(by: { lhs, rhs in
                    lhs.value == rhs.value ? lhs.key > rhs.key : lhs.value < rhs.value
                }) {
                    ctx.sentinelTopName = top.key
                    ctx.sentinelTopCount = top.value
                }
            }
        }

        if let analysis = analysis {
            if analysis.stable {
                ctx.forecast = .stable(analysis.windowDays)
            } else if let days = analysis.daysToFull, days.isFinite, days > 0 {
                ctx.forecast = .days(Int(days.rounded()))
            } else {
                ctx.forecast = .unknown
            }
        }
        return ctx
    }

    private static func shortName(_ path: String) -> String {
        let home = NSHomeDirectory()
        if path == home { return "~" }
        if path.hasPrefix(home + "/") {
            let rel = String(path.dropFirst(home.count + 1))
            return rel.split(separator: "/").last.map(String.init) ?? rel
        }
        return (path as NSString).lastPathComponent
    }
}

// MARK: - 模板库

struct DailyTemplate {
    let zh: String
    let en: String
    func text(_ language: DailyReportLanguage) -> String {
        language.isEnglish ? en : zh
    }
}

enum DailyReportTemplates {
    // 第 1 行 · 磁盘昨日变化（3 个句式 × 5 种素材状态）
    static let diskGrowthWithTop: [DailyTemplate] = [
        DailyTemplate(zh: "昨天你的 Mac 长了 {size}，主要是 {top} 的锅。",
                      en: "Your Mac grew by {size} yesterday — mostly {top}'s doing."),
        DailyTemplate(zh: "一天过去，磁盘又胖了 {size}；{top} 贡献最多。",
                      en: "The disk put on {size} in a day; {top} was the biggest contributor."),
        DailyTemplate(zh: "昨天的账本：多了 {size}，大半算在 {top} 头上。",
                      en: "Yesterday's ledger: +{size}, and most of it points at {top}."),
    ]
    static let diskGrowthNoTop: [DailyTemplate] = [
        DailyTemplate(zh: "昨天你的 Mac 长了 {size}，都是些零碎，没有哪个大块头。",
                      en: "Your Mac grew by {size} yesterday — small bits, no single big culprit."),
        DailyTemplate(zh: "一天过去，磁盘多了 {size}；没谁特别突出，我就记个总数。",
                      en: "The disk gained {size} over a day; nothing stood out, so I just kept the total."),
        DailyTemplate(zh: "昨天多了 {size} 的占用，零零散散，我就不点名了。",
                      en: "Usage rose by {size} yesterday, a little here and there, so no names today."),
    ]
    static let diskShrink: [DailyTemplate] = [
        DailyTemplate(zh: "昨天你的 Mac 瘦了 {size}，不错，继续保持。",
                      en: "Your Mac shed {size} yesterday — nice, keep it up."),
        DailyTemplate(zh: "一天过去，磁盘轻了 {size}，我看着都替它松口气。",
                      en: "The disk lost {size} in a day; I could almost hear it exhale."),
        DailyTemplate(zh: "昨天的账本：少了 {size}，总算不是只进不出。",
                      en: "Yesterday's ledger: -{size}. Good to see something leave for once."),
    ]
    static let diskFlat: [DailyTemplate] = [
        DailyTemplate(zh: "昨天磁盘几乎没动，我就没记流水账。",
                      en: "The disk barely moved yesterday, so I kept the ledger short."),
        DailyTemplate(zh: "一天下来，磁盘几乎没变，安安静静的。",
                      en: "A whole day passed and the disk hardly changed. Quiet."),
        DailyTemplate(zh: "昨天没有明显的胖瘦变化，我盯了一眼就放它过去了。",
                      en: "No noticeable gain or loss yesterday; I watched, then let it be."),
    ]
    static let diskMissing: [DailyTemplate] = [
        DailyTemplate(zh: "时间线还在积累中，等明天再告诉你磁盘昨天干了什么。",
                      en: "The timeline is still filling in — tomorrow I can tell you what the disk did."),
        DailyTemplate(zh: "我还不知道昨天磁盘怎么了——快照还没攒够，明天补上。",
                      en: "I don't know what the disk did yesterday yet; snapshots are still piling up."),
        DailyTemplate(zh: "昨天的事我还没记全，时间线正在慢慢长出来。",
                      en: "My notes on yesterday are incomplete; the timeline is still growing."),
    ]

    // 第 2 行 · 哨兵小本本（3 个句式 × 3 种素材状态）
    static let sentinelNoisy: [DailyTemplate] = [
        DailyTemplate(zh: "{top} 昨晚很吵，我没吵你，记在小本本上了（{count} 次）。",
                      en: "{top} was noisy last night. I didn't bother you; I just wrote it down ({count}×)."),
        DailyTemplate(zh: "{top} 昨天闹了 {count} 回，我都记下了，没去敲你的门。",
                      en: "{top} kicked up {count} times yesterday. I noted each one and didn't knock."),
        DailyTemplate(zh: "{top} 有点兴奋，报了 {count} 次；本子写满了，但没打扰你。",
                      en: "{top} got excited {count} times; my notebook filled up, but you weren't disturbed."),
    ]
    static let sentinelCalm: [DailyTemplate] = [
        DailyTemplate(zh: "昨天风平浪静，没谁闹脾气。",
                      en: "Yesterday was calm — nobody threw a tantrum."),
        DailyTemplate(zh: "一整天安安静静，哨兵在打盹。",
                      en: "It stayed quiet all day; the sentinel dozed off."),
        DailyTemplate(zh: "没什么值得记的，平平安安过去了一天。",
                      en: "Nothing worth noting. A peaceful day, start to finish."),
    ]
    static let sentinelMissing: [DailyTemplate] = [
        DailyTemplate(zh: "小本子还没打开，今天的哨兵记录先欠着。",
                      en: "My notebook isn't open yet; today's sentinel record is still owed."),
        DailyTemplate(zh: "哨兵日志暂时读不到，我不瞎猜。",
                      en: "The sentinel log is unreadable right now, and I won't guess."),
        DailyTemplate(zh: "昨天的哨兵记录缺席，等它回来再补。",
                      en: "Yesterday's sentinel record is missing; I'll fill it in when it returns."),
    ]

    // 第 3 行 · 磁盘天数（3 个句式 × 4 种素材状态）
    static let forecastDays: [DailyTemplate] = [
        DailyTemplate(zh: "磁盘还能撑 {days} 天，不急。",
                      en: "The disk has about {days} days left. No rush."),
        DailyTemplate(zh: "按现在的速度，大约 {days} 天后磁盘才会满，够用。",
                      en: "At this rate the disk fills in about {days} days — still enough room."),
        DailyTemplate(zh: "还剩 {days} 天的余量，先记着，别慌。",
                      en: "About {days} days of headroom left. Noted, no panic."),
    ]
    static let forecastStable: [DailyTemplate] = [
        DailyTemplate(zh: "磁盘趋势平稳，不用急着清。",
                      en: "The disk trend is stable; no need to hurry a cleanup."),
        DailyTemplate(zh: "可用空间最近没怎么变，我继续看着。",
                      en: "Free space hasn't really moved lately. I'll keep watching."),
        DailyTemplate(zh: "没有明显变瘦或变胖，暂时不用操心空间。",
                      en: "No clear gain or loss, so space isn't worth worrying about yet."),
    ]
    static let forecastUnknown: [DailyTemplate] = [
        DailyTemplate(zh: "磁盘还能剩几天，我还算不准。",
                      en: "I can't yet put a reliable number on the remaining days."),
        DailyTemplate(zh: "趋势还不够清楚，先不给你打包票。",
                      en: "The trend isn't clear enough for a promise."),
        DailyTemplate(zh: "预测暂时没把握，等数据再多一点。",
                      en: "Not confident in a forecast yet; I'll wait for more data."),
    ]
    static let forecastMissing: [DailyTemplate] = [
        DailyTemplate(zh: "磁盘趋势还没攒够，等明天再说。",
                      en: "Not enough disk history yet; let's talk tomorrow."),
        DailyTemplate(zh: "空间曲线还在积累，我暂时不预言。",
                      en: "The space curve is still filling in, so no prophecy today."),
        DailyTemplate(zh: "还没到能算天数的时候，先不吓你。",
                      en: "It's too early to count days, and I won't scare you."),
    ]
}

// MARK: - 渲染

struct DailyReportDraft: Equatable {
    var language: DailyReportLanguage
    var title: String
    var lines: [String]
    var body: String { lines.joined(separator: "\n") }
}

enum DailyReportEngine {
    static func render(_ context: DailyReportContext,
                       language: DailyReportLanguage,
                       seed: Int = 0) -> DailyReportDraft {
        let disk = diskLine(context, language: language, seed: seed, salt: 11)
        let sentinel = sentinelLine(context, language: language, seed: seed, salt: 29)
        let forecast = forecastLine(context, language: language, seed: seed, salt: 47)
        return DailyReportDraft(language: language,
                                title: language.isEnglish ? "Otter Daily" : "海獭日报",
                                lines: [disk, sentinel, forecast])
    }

    static func renderBilingual(_ context: DailyReportContext, seed: Int = 0) -> (zh: DailyReportDraft, en: DailyReportDraft) {
        (render(context, language: .zh, seed: seed),
         render(context, language: .en, seed: seed))
    }

    private static func diskLine(_ context: DailyReportContext,
                                 language: DailyReportLanguage,
                                 seed: Int, salt: Int) -> String {
        guard let delta = context.diskDelta else {
            return fill(pick(DailyReportTemplates.diskMissing, seed: seed, salt: salt), language: language)
        }
        let size = Fmt.bytes(Double(abs(delta)))
        if delta > 0, let top = context.diskTopName, !top.isEmpty {
            return fill(pick(DailyReportTemplates.diskGrowthWithTop, seed: seed, salt: salt),
                        language: language, values: ["size": size, "top": top])
        }
        if delta > 0 {
            return fill(pick(DailyReportTemplates.diskGrowthNoTop, seed: seed, salt: salt),
                        language: language, values: ["size": size])
        }
        if delta < 0 {
            return fill(pick(DailyReportTemplates.diskShrink, seed: seed, salt: salt),
                        language: language, values: ["size": size])
        }
        return fill(pick(DailyReportTemplates.diskFlat, seed: seed, salt: salt), language: language)
    }

    private static func sentinelLine(_ context: DailyReportContext,
                                     language: DailyReportLanguage,
                                     seed: Int, salt: Int) -> String {
        guard let total = context.sentinelTotal else {
            return fill(pick(DailyReportTemplates.sentinelMissing, seed: seed, salt: salt), language: language)
        }
        if total == 0 {
            return fill(pick(DailyReportTemplates.sentinelCalm, seed: seed, salt: salt), language: language)
        }
        if let top = context.sentinelTopName, let count = context.sentinelTopCount {
            return fill(pick(DailyReportTemplates.sentinelNoisy, seed: seed, salt: salt),
                        language: language, values: ["top": top, "count": "\(count)"])
        }
        return fill(pick(DailyReportTemplates.sentinelCalm, seed: seed, salt: salt), language: language)
    }

    private static func forecastLine(_ context: DailyReportContext,
                                     language: DailyReportLanguage,
                                     seed: Int, salt: Int) -> String {
        switch context.forecast {
        case .days(let days):
            return fill(pick(DailyReportTemplates.forecastDays, seed: seed, salt: salt),
                        language: language, values: ["days": "\(max(1, days))"])
        case .stable:
            return fill(pick(DailyReportTemplates.forecastStable, seed: seed, salt: salt), language: language)
        case .unknown:
            return fill(pick(DailyReportTemplates.forecastUnknown, seed: seed, salt: salt), language: language)
        case .missing:
            return fill(pick(DailyReportTemplates.forecastMissing, seed: seed, salt: salt), language: language)
        }
    }

    private static func pick(_ list: [DailyTemplate], seed: Int, salt: Int) -> DailyTemplate {
        guard !list.isEmpty else {
            return DailyTemplate(zh: "……", en: "…")
        }
        var value = (seed &* 1_103_515_245 &+ salt &* 12_345) & 0x7fff_ffff
        value = (value >> 8) ^ value
        return list[abs(value) % list.count]
    }

    private static func fill(_ template: DailyTemplate,
                             language: DailyReportLanguage,
                             values: [String: String] = [:]) -> String {
        var text = template.text(language)
        for (key, value) in values {
            text = text.replacingOccurrences(of: "{\(key)}", with: value)
        }
        return text
    }
}

// MARK: - 历史（最近 7 条展示；磁盘最多留 30 条）

struct DailyReportRecord: Codable, Equatable, Identifiable {
    var id: String { "\(createdAt.timeIntervalSince1970)" }
    var createdAt: Date
    var linesZh: [String]
    var linesEn: [String]

    func lines(for english: Bool) -> [String] { english ? linesEn : linesZh }
    func body(for english: Bool) -> String { lines(for: english).joined(separator: "\n") }

    func title(for english: Bool) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: english ? "en_US_POSIX" : "zh_CN")
        formatter.dateFormat = english ? "MMM d" : "M月d日"
        let date = formatter.string(from: createdAt)
        return english ? "Otter Daily · \(date)" : "海獭日报 · \(date)"
    }
}

private struct DailyReportFile: Codable {
    var version: Int
    var entries: [DailyReportRecord]
}

final class DailyReportStore {
    static let shared = DailyReportStore()
    static let maxEntries = 30
    static let displayCount = 7
    static let fileVersion = 1

    let fileURL: URL
    private let lock = NSLock()
    private var loaded = false
    private var cache: [DailyReportRecord] = []
    private var repairs = 0

    init(fileURL: URL? = nil) {
        self.fileURL = fileURL ?? DailyReportStore.defaultFileURL()
    }

    static func defaultFileURL() -> URL {
        if let raw = ProcessInfo.processInfo.environment["OTTER_DAILY_REPORT_PATH"], !raw.isEmpty {
            return URL(fileURLWithPath: raw)
        }
        let fm = FileManager.default
        let base = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Application Support")
        return base.appendingPathComponent("Otter", isDirectory: true)
            .appendingPathComponent("daily-reports.json")
    }

    func all() -> [DailyReportRecord] {
        lock.lock()
        defer { lock.unlock() }
        ensureLoadedLocked()
        return cache
    }

    func recent(limit: Int = DailyReportStore.displayCount) -> [DailyReportRecord] {
        Array(all().suffix(max(1, limit)).reversed())
    }

    func lastCreatedAt() -> Date? {
        all().last?.createdAt
    }

    var repairCount: Int {
        lock.lock()
        defer { lock.unlock() }
        ensureLoadedLocked()
        return repairs
    }

    @discardableResult
    func append(_ record: DailyReportRecord) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        ensureLoadedLocked()
        cache.append(record)
        if cache.count > DailyReportStore.maxEntries {
            cache = Array(cache.suffix(DailyReportStore.maxEntries))
        }
        return saveLocked()
    }

    func removeAll() {
        lock.lock()
        defer { lock.unlock() }
        cache.removeAll(keepingCapacity: false)
        loaded = true
        _ = saveLocked()
    }

    private func ensureLoadedLocked() {
        guard !loaded else { return }
        loaded = true
        guard let data = try? Data(contentsOf: fileURL) else { return }
        guard let file = try? JSONDecoder().decode(DailyReportFile.self, from: data),
              file.version == DailyReportStore.fileVersion,
              file.entries.count <= DailyReportStore.maxEntries * 2 else {
            repairs += 1
            try? FileManager.default.removeItem(at: fileURL)
            return
        }
        cache = Array(file.entries.suffix(DailyReportStore.maxEntries))
    }

    private func saveLocked() -> Bool {
        let file = DailyReportFile(version: DailyReportStore.fileVersion,
                                   entries: Array(cache.suffix(DailyReportStore.maxEntries)))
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

// MARK: - 投递（当日首次采样 + 距上次 ≥20h）

extension Notification.Name {
    static let otterDailyReportChanged = Notification.Name("OtterDailyReportChanged")
}

final class DailyReportService {
    static let shared = DailyReportService()
    static let minimumInterval: TimeInterval = 20 * 3600

    private(set) var store: DailyReportStore
    private var lastAttemptDay: String?

    init(store: DailyReportStore = .shared) {
        self.store = store
    }

    /// `lastAt` 为空（第一次）或已满 20h 才允许投递。
    static func isDue(lastAt: Date?, now: Date,
                      minimumInterval: TimeInterval = DailyReportService.minimumInterval) -> Bool {
        guard let lastAt = lastAt else { return true }
        return now.timeIntervalSince(lastAt) >= minimumInterval
    }

    static func dayKey(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd"
        return formatter.string(from: date)
    }

    /// 每个自然日只尝试一次；返回新生成的日报（未到期/已关闭返回 nil）。
    @discardableResult
    func deliverIfDue(now: Date = Date(), notify: Bool = true) -> DailyReportRecord? {
        guard Prefs.shared.dailyReportEnabled else { return nil }
        let key = DailyReportService.dayKey(now)
        guard lastAttemptDay != key else { return nil }
        lastAttemptDay = key
        guard DailyReportService.isDue(lastAt: store.lastCreatedAt(), now: now) else { return nil }

        let context = DailyReportContext.gather(now: now)
        let seed = Int(now.timeIntervalSince1970 / 86_400)
        let drafts = DailyReportEngine.renderBilingual(context, seed: seed)
        let record = DailyReportRecord(createdAt: now,
                                       linesZh: drafts.zh.lines,
                                       linesEn: drafts.en.lines)
        store.append(record)

        if notify && Prefs.shared.notificationsEnabled {
            let english = L10n.isEnglish
            Notifications.shared.post(title: record.title(for: english),
                                      body: record.body(for: english),
                                      section: "disk")
        }
        NotificationCenter.default.post(name: .otterDailyReportChanged, object: nil)
        OtterLog.shared.add("日报：\(record.body(for: L10n.isEnglish))")
        return record
    }

    /// 自测用：重置「今天已尝试」的内存标记（不改历史）。
    func resetAttemptForTest() {
        lastAttemptDay = nil
    }
}
