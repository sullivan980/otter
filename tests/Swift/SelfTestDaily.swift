import AppKit
import Foundation

// MARK: - OTTER_SELFTEST=daily
//
// P7「海獭日报 + 菜单栏表情态」fixture：
//   1. 合成 30 天 DiskTrend 快照（昨日 +1.2GB，TOP1 = Xcode）与 24h 哨兵日志；
//   2. 断言双语三行槽位填充、缺素材降级、风平浪静、平稳预测；
//   3. 20h 节流边界（19h59m 不发 / 20h 发）；
//   4. 哨兵日志 200 条环形截断、落盘、损坏自愈；
//   5. 日报历史最近 7 条；
//   6. 表情态 calm → alert → sleep 切换 + 三态离屏渲染非空白且互不相同。
//
// 全部 fixture 只写 /tmp；不读用户偏好、不发通知、不碰真实日志。

private struct DailySelfTestResult {
    var checks: [String: Bool] = [:]
    var info: [String: Any] = [:]
    var ok: Bool { checks.values.allSatisfy { $0 } }
}

func runSelfTestDaily() {
    let fm = FileManager.default
    let root = "/tmp/otter-daily-selftest"
    try? fm.removeItem(atPath: root)
    try? fm.createDirectory(atPath: root, withIntermediateDirectories: true)
    setenv("OTTER_SENTINEL_LOG_PATH", root + "/sentinel-log.json", 1)

    let gb: Int64 = 1024 * 1024 * 1024
    let now = Date(timeIntervalSince1970: 1_760_000_000)
    let day: TimeInterval = 86_400

    // 30 天快照：每天已用 +1.2GB；Xcode 目录 +1.2GB（TOP1），Caches +0.01GB。
    var snapshots: [DiskTrendSnapshot] = []
    for i in 0..<30 {
        let stamp = now.addingTimeInterval(-Double(29 - i) * day)
        let free = 100 * gb - Int64(Double(i) * 1.2 * Double(gb))
        let dirs: [(path: String, bytes: Int64)] = [
            ("~/Library/Developer/Xcode", 10 * gb + Int64(Double(i) * 1.2 * Double(gb))),
            ("~/Library/Caches", 5 * gb + Int64(Double(i) * 0.01 * Double(gb))),
            ("~/Downloads", 3 * gb),
        ]
        snapshots.append(DiskTrendSnapshot(date: stamp, freeBytes: free, purgeableBytes: 0,
                                           totalBytes: 500 * gb, dirs: dirs))
    }
    let analysis = DiskTrendStore.analyze(snapshots, now: now)
    let entries = [
        SentinelLogEntry(at: now.addingTimeInterval(-1 * 3600), kind: "proc_baseline",
                         subject: "Google Chrome", usual: 2.1, current: 18.4),
        SentinelLogEntry(at: now.addingTimeInterval(-2 * 3600), kind: "proc_baseline",
                         subject: "Google Chrome", usual: 2.0, current: 17.9),
        SentinelLogEntry(at: now.addingTimeInterval(-3 * 3600), kind: "system_baseline",
                         subject: "整机 CPU", usual: 12, current: 31),
        SentinelLogEntry(at: now.addingTimeInterval(-4 * 3600), kind: "proc_baseline",
                         subject: "Google Chrome", usual: 2.0, current: 22.1),
        SentinelLogEntry(at: now.addingTimeInterval(-5 * 3600), kind: "proc_baseline",
                         subject: "Xcode", usual: 3.4, current: 14.2),
    ]
    let context = DailyReportContext.make(snapshots: snapshots, entries: entries,
                                          analysis: analysis, now: now)

    let seed = 12_345
    let zh = DailyReportEngine.render(context, language: .zh, seed: seed)
    let en = DailyReportEngine.render(context, language: .en, seed: seed)
    let sizeText = Fmt.bytes(1.2 * Double(gb))
    let growthZhOK = zh.lines.count == 3
        && zh.body.contains(sizeText) && zh.body.contains("Xcode")
        && zh.body.contains("Google Chrome") && zh.body.contains("3")
        && (zh.body.contains("天") || zh.body.contains("撑"))
    let growthEnOK = en.lines.count == 3
        && en.body.contains(sizeText) && en.body.contains("Xcode")
        && en.body.contains("Google Chrome") && en.body.contains("3")
        && en.body.lowercased().contains("day")

    let missing = DailyReportContext.empty
    let missingZh = DailyReportEngine.render(missing, language: .zh, seed: seed)
    let missingEn = DailyReportEngine.render(missing, language: .en, seed: seed)
    let missingZhOK = missingZh.lines.count == 3
        && missingZh.body.contains("时间线")
        && (missingZh.body.contains("小本子") || missingZh.body.contains("哨兵"))
        && (missingZh.body.contains("趋势") || missingZh.body.contains("空间曲线"))
    let missingEnOK = missingEn.lines.count == 3
        && (missingEn.body.lowercased().contains("timeline") || missingEn.body.lowercased().contains("snapshots"))
        && (missingEn.body.lowercased().contains("notebook") || missingEn.body.lowercased().contains("sentinel"))
        && (missingEn.body.lowercased().contains("history") || missingEn.body.lowercased().contains("curve"))

    let calmContext = DailyReportContext(diskDelta: 0, diskTopName: nil,
                                         sentinelTotal: 0, sentinelTopName: nil,
                                         sentinelTopCount: nil,
                                         forecast: .stable(14))
    let calmZh = DailyReportEngine.render(calmContext, language: .zh, seed: seed)
    let calmOK = calmZh.lines.count == 3
        && (calmZh.body.contains("几乎没动") || calmZh.body.contains("没变") || calmZh.body.contains("没有明显"))
        && (calmZh.body.contains("风平浪静") || calmZh.body.contains("安安静静") || calmZh.body.contains("平平安安"))
        && (calmZh.body.contains("平稳") || calmZh.body.contains("没怎么变") || calmZh.body.contains("没明显"))

    let due19 = DailyReportService.isDue(lastAt: now.addingTimeInterval(-19 * 3600), now: now)
    let due19_59 = DailyReportService.isDue(lastAt: now.addingTimeInterval(-(19 * 3600 + 3540)), now: now)
    let due20 = DailyReportService.isDue(lastAt: now.addingTimeInterval(-20 * 3600), now: now)
    let dueFirst = DailyReportService.isDue(lastAt: nil, now: now)

    // 环形日志：230 条 → 200 条，保留最新；落盘 <50KB。
    let ringURL = URL(fileURLWithPath: root + "/ring.json")
    let ring = SentinelLogStore(fileURL: ringURL)
    for i in 0..<230 {
        ring.append(SentinelLogEntry(at: now.addingTimeInterval(Double(i)), kind: "cpu",
                                     subject: "proc-\(i)", usual: 90, current: 95,
                                     detail: "CPU 持续偏高（已持续 30 秒）"))
    }
    let ringEntries = ring.all()
    let ringCapOK = ringEntries.count == SentinelLogStore.maxEntries
        && ringEntries.first?.subject == "proc-30"
        && ringEntries.last?.subject == "proc-229"
    let ringBytes = ring.fileSizeBytes
    let ringSizeOK = ringBytes > 0 && ringBytes < 50 * 1024

    // 损坏自愈：写坏 JSON → 新实例应静默清空并可从下一条重建。
    let corruptURL = URL(fileURLWithPath: root + "/corrupt.json")
    try? "{\"version\":1,\"entries\":[{broken".write(to: corruptURL, atomically: true, encoding: .utf8)
    let repaired = SentinelLogStore(fileURL: corruptURL)
    let corruptPreCount = repaired.all().count
    let repairs = repaired.repairCount
    repaired.append(SentinelLogEntry(kind: "mem", subject: "内存", usual: 90, current: 93))
    let corruptRecovered = corruptPreCount == 0 && repairs == 1 && repaired.all().count == 1

    // handled 回写 + 通知 userInfo 关联（通知点开后日志从「未处置」变「已处置」）。
    let handledURL = URL(fileURLWithPath: root + "/handled.json")
    let handledStore = SentinelLogStore(fileURL: handledURL)
    let handledEntry = SentinelLogEntry(kind: "cpu", subject: "CPU", usual: 90, current: 96)
    handledStore.append(handledEntry)
    let marked = handledStore.markHandled(id: handledEntry.id)
    let reopenedHandled = SentinelLogStore(fileURL: handledURL).all().first?.handled == true
    var handledContext = AlertContext(kind: .cpu, title: "t", body: "b", section: "hud",
                                      disk: nil, cpu: nil, memory: nil)
    handledContext.logEntryID = handledEntry.id
    let userInfoLinked = handledContext.userInfo()["log_entry_id"] as? String == handledEntry.id
    let handledOK = marked && reopenedHandled && userInfoLinked

    // 日报历史：10 条 → 展示最近 7 条（最新在前）。
    let histURL = URL(fileURLWithPath: root + "/daily-reports.json")
    let history = DailyReportStore(fileURL: histURL)
    for i in 0..<10 {
        history.append(DailyReportRecord(createdAt: now.addingTimeInterval(Double(i) * day),
                                         linesZh: ["中\(i)-1", "中\(i)-2", "中\(i)-3"],
                                         linesEn: ["en\(i)-1", "en\(i)-2", "en\(i)-3"]))
    }
    let last7 = history.recent(limit: DailyReportStore.displayCount)
    let historyOK = last7.count == 7
        && last7.first?.linesZh.first == "中9-1"
        && last7.last?.linesZh.first == "中3-1"

    // 表情态：事件驱动切换 + 6h 到期 + 暂停睡觉。
    let moods = MenuBarMoodController.shared
    moods.resetForTest(now: now)
    let moodCalm = moods.mood
    let calmImage = MenuBarExpressionIcon.image(for: .calm)
    let alertImage = MenuBarExpressionIcon.image(for: .alert)
    let sleepImage = MenuBarExpressionIcon.image(for: .sleep)
    let imageOK = calmImage?.isTemplate == true && alertImage?.isTemplate == true && sleepImage?.isTemplate == true
        && calmImage?.size == NSSize(width: 18, height: 18)
        && (calmImage?.representations.contains { $0.pixelsWide == 36 && $0.pixelsHigh == 36 } ?? false)
    let pureBlack = pureBlackAlpha(calmImage) && pureBlackAlpha(alertImage) && pureBlackAlpha(sleepImage)

    moods.noteAlert(at: now)
    let moodAlert = moods.mood
    moods.setPaused(true, now: now.addingTimeInterval(10))
    let moodSleep = moods.mood
    moods.setPaused(false, now: now.addingTimeInterval(20))
    let moodAfterResume = moods.mood
    moods.refresh(now: now.addingTimeInterval(MenuBarMoodController.alertWindow + 1))
    let moodExpired = moods.mood
    moods.restoreLastAlert(now.addingTimeInterval(-2 * 3600), now: now)
    let moodRestored = moods.mood
    moods.restoreLastAlert(nil, now: now)
    let moodRestoreCleared = moods.mood
    let stateOK = moodCalm == .calm && moodAlert == .alert && moodSleep == .sleep
        && moodAfterResume == .alert && moodExpired == .calm
        && moodRestored == .alert && moodRestoreCleared == .calm

    let sigs = [MenuBarExpressionIcon.signature(for: .calm),
                MenuBarExpressionIcon.signature(for: .alert),
                MenuBarExpressionIcon.signature(for: .sleep)]
    let counts = [MenuBarExpressionIcon.nonBlankPixels(for: .calm),
                  MenuBarExpressionIcon.nonBlankPixels(for: .alert),
                  MenuBarExpressionIcon.nonBlankPixels(for: .sleep)]
    let distinct = Set(sigs).count == 3 && Set(counts).count == 3 && counts.allSatisfy { $0 > 80 }

    let snapDir = ProcessInfo.processInfo.environment["OTTER_SNAPSHOT_DIR"] ?? (root + "/expressions")
    try? fm.createDirectory(atPath: snapDir, withIntermediateDirectories: true)
    var renderCounts: [String: Int] = [:]
    var renderFiles: [String] = []
    for mood in MenuBarMood.allCases {
        let path = snapDir + "/daily-\(mood.rawValue)-render.png"
        let rendered = renderMoodImage(mood, to: path)
        renderCounts[mood.rawValue] = rendered
        renderFiles.append(path)
    }
    let renderOK = renderCounts.values.allSatisfy { $0 > 80 }

    var result = DailySelfTestResult()
    result.checks = [
        "growthZh": growthZhOK,
        "growthEn": growthEnOK,
        "missingZh": missingZhOK,
        "missingEn": missingEnOK,
        "calm": calmOK,
        "throttle19h": due19 == false,
        "throttle19h59m": due19_59 == false,
        "throttle20h": due20 == true,
        "throttleFirst": dueFirst == true,
        "ringCap": ringCapOK,
        "ringSize": ringSizeOK,
        "corruptRecovered": corruptRecovered,
        "handledPersisted": handledOK,
        "history7": historyOK,
        "imageTemplate": imageOK,
        "imagePureBlack": pureBlack,
        "moodState": stateOK,
        "moodDistinct": distinct,
        "moodRender": renderOK,
    ]
    result.info = [
        "mode": "daily",
        "ok": result.ok,
        "checks": result.checks,
        "zh": zh.body,
        "en": en.body,
        "missingZh": missingZh.body,
        "missingEn": missingEn.body,
        "calmZh": calmZh.body,
        "forecast": forecastLabel(context.forecast),
        "daysLeft": analysis?.daysToFull ?? -1,
        "ringCount": ringEntries.count,
        "ringFirst": ringEntries.first?.subject ?? "",
        "ringLast": ringEntries.last?.subject ?? "",
        "ringFileBytes": ringBytes,
        "corruptCount": corruptPreCount,
        "repairs": repairs,
        "historyCount": last7.count,
        "moods": [moodCalm.rawValue, moodAlert.rawValue, moodSleep.rawValue,
                  moodAfterResume.rawValue, moodExpired.rawValue],
        "signatures": sigs,
        "pixelCounts": counts,
        "renderCounts": renderCounts,
        "renderFiles": renderFiles,
        "imageSize": ["w": Int(calmImage?.size.width ?? 0), "h": Int(calmImage?.size.height ?? 0)],
        "ze": "零网络/零 LLM：模板合成纯字符串替换",
    ]
    emitSelfTestJSON(result.info)
}

/// 硬约束：纯黑 + alpha，不允许灰色/彩色像素。
private func pureBlackAlpha(_ image: NSImage?) -> Bool {
    guard let image = image else { return false }
    guard let rep = image.representations.compactMap({ $0 as? NSBitmapImageRep })
        .first(where: { $0.pixelsWide == 36 && $0.pixelsHigh == 36 }),
          let data = rep.bitmapData else { return false }
    for y in 0..<rep.pixelsHigh {
        for x in 0..<rep.pixelsWide {
            let i = y * rep.bytesPerRow + x * 4
            let alpha = data[i + 3]
            if alpha != 0 && alpha != 255 { return false }
            if alpha == 255 && (data[i] != 0 || data[i + 1] != 0 || data[i + 2] != 0) { return false }
        }
    }
    return true
}

private func forecastLabel(_ forecast: DailyReportForecast) -> String {
    switch forecast {
    case .days(let d): return "days:\(d)"
    case .stable(let w): return "stable:\(w)"
    case .unknown: return "unknown"
    case .missing: return "missing"
    }
}

/// 离屏放大 10× 渲染（浅底），返回非白像素数；同时落盘 PNG 供人工翻牌。
private func renderMoodImage(_ mood: MenuBarMood, to path: String) -> Int {
    let side = 180
    guard let rep = NSBitmapImageRep(bitmapDataPlanes: nil,
                                     pixelsWide: side, pixelsHigh: side,
                                     bitsPerSample: 8, samplesPerPixel: 4,
                                     hasAlpha: true, isPlanar: false,
                                     colorSpaceName: .deviceRGB,
                                     bytesPerRow: 0, bitsPerPixel: 0) else { return 0 }
    let hadContext = NSGraphicsContext.current
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
    NSGraphicsContext.current?.imageInterpolation = .none
    NSColor(srgbRed: 0.96, green: 0.96, blue: 0.96, alpha: 1).setFill()
    NSRect(x: 0, y: 0, width: side, height: side).fill()
    if let image = MenuBarExpressionIcon.image(for: mood) {
        image.draw(in: NSRect(x: 15, y: 15, width: 150, height: 150),
                   from: .zero, operation: .sourceOver, fraction: 1)
    }
    NSGraphicsContext.current = hadContext

    var dark = 0
    if let data = rep.bitmapData {
        let rowBytes = rep.bytesPerRow
        for y in 0..<side {
            for x in 0..<side {
                let index = y * rowBytes + x * 4
                let r = Int(data[index])
                let g = Int(data[index + 1])
                let b = Int(data[index + 2])
                if r < 120 && g < 120 && b < 120 { dark += 1 }
            }
        }
    }
    if let png = rep.representation(using: .png, properties: [:]) {
        try? png.write(to: URL(fileURLWithPath: path))
    }
    return dark
}
