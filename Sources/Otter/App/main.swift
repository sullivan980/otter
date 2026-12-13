import AppKit

/// 进程启动时刻：供 OTTER_BOOT_LOG 打点（启动到菜单栏就绪的耗时，NF-06）。
let otterLaunchDate = Date()

// 支持命令行快照：
//   Otter --snapshot        输出 JSON
//   Otter --snapshot-text   输出一行中文
//   Otter --open clean      打开指定分区
let cliArgs = CommandLine.arguments
if cliArgs.contains("--snapshot") || cliArgs.contains("--snapshot-text") {
    let sampler = RealMetricsSampler()
    _ = sampler.sample(includeProcesses: false, includeNetwork: true)
    usleep(600_000)
    let m = sampler.sample(includeProcesses: false, includeNetwork: true)
    if cliArgs.contains("--snapshot-text") {
        print(L("CPU \(Fmt.percent(m.cpuPercent)) · 内存 \(Fmt.percent(m.memUsedPercent)) · 磁盘 \(Fmt.percent(m.diskUsedPercent)) · ↑\(Fmt.rate(m.upBytesPerSec)) ↓\(Fmt.rate(m.downBytesPerSec))",
                "CPU \(Fmt.percent(m.cpuPercent)) · Memory \(Fmt.percent(m.memUsedPercent)) · Disk \(Fmt.percent(m.diskUsedPercent)) · ↑\(Fmt.rate(m.upBytesPerSec)) ↓\(Fmt.rate(m.downBytesPerSec))"))
    } else {
        let dict: [String: Any] = [
            "cpu": m.cpuPercent, "memory": m.memUsedPercent, "disk": m.diskUsedPercent,
            "upBytesPerSec": m.upBytesPerSec, "downBytesPerSec": m.downBytesPerSec,
            "cores": m.coreCount
        ]
        if let data = try? JSONSerialization.data(withJSONObject: dict, options: [.sortedKeys]),
           let text = String(data: data, encoding: .utf8) { print(text) }
    }
    exit(0)
}
// 更新检查的命令行探针（给验收/CI 用）：只查一次更新源，打印 JSON 后退出。
if cliArgs.contains("--check-update") {
    let semaphore = DispatchSemaphore(value: 0)
    var payload: [String: Any] = ["ok": false, "status": "timeout"]
    UpdateService.check(feedURLString: Prefs.shared.updateFeedURL, completionQueue: nil) { result in
        switch result {
        case .upToDate(let current):
            payload = ["ok": true, "status": "upToDate", "current": current]
        case .available(let info):
            payload = ["ok": true, "status": "available", "version": info.version,
                       "dmg": info.dmgURL?.absoluteString ?? "", "page": info.pageURL?.absoluteString ?? ""]
        case .failure(let message):
            payload = ["ok": false, "status": "failure", "error": message]
        }
        semaphore.signal()
    }
    _ = semaphore.wait(timeout: .now() + 20)
    if let data = try? JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys]),
       let text = String(data: data, encoding: .utf8) {
        print(text)
    }
    exit(0)
}

if let idx = cliArgs.firstIndex(of: "--open"), idx + 1 < cliArgs.count {
    if let url = URL(string: "otter://\(cliArgs[idx + 1])") {
        NSWorkspace.shared.open(url)
    }
    exit(0)
}

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.accessory)
app.run()
