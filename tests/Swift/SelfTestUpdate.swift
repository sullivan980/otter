import Foundation

// MARK: - OTTER_SELFTEST=update
//
// 「检查更新 / 下载安装」纯逻辑 fixture：版本比较、update.json 解析、远端版本判定、
// 下载地址白名单。不联网（fixture 用 file:// + OTTER_UPDATE_FIXTURE）、不动真实 .app。

func runSelfTestUpdate() {
    let fm = FileManager.default
    let root = "/tmp/otter-update-selftest"
    try? fm.removeItem(atPath: root)
    try? fm.createDirectory(atPath: root, withIntermediateDirectories: true)

    var checks: [String: Bool] = [:]
    var info: [String: Any] = [:]

    // 1. 语义版本比较
    checks["compare_minor"] = UpdateService.compare("0.32.0", "0.31.9") == 1
    checks["compare_patch"] = UpdateService.compare("v0.31.1", "0.31.0") == 1
    checks["compare_equal"] = UpdateService.compare("0.31", "0.31.0") == 0
    checks["compare_older"] = UpdateService.compare("0.9.9", "0.31.0") == -1
    checks["compare_multi_digit"] = UpdateService.compare("1.2.10", "1.2.9") == 1
    checks["compare_v_prefix"] = UpdateService.compare("v1.0.0", "V1.0.0") == 0

    // 2. update.json 解析
    let feed = """
    {"version":"9.9.9","dmg":"https://example.com/Otter.dmg",
     "page":"https://example.com/releases/tag/v9.9.9","notes":"测试说明"}
    """
    let feedPath = root + "/update.json"
    try? feed.write(toFile: feedPath, atomically: true, encoding: .utf8)
    if let data = feed.data(using: .utf8), let parsed = try? UpdateService.parse(data) {
        checks["parse_version"] = parsed.version == "9.9.9"
        checks["parse_dmg"] = parsed.dmgURL?.absoluteString == "https://example.com/Otter.dmg"
        checks["parse_page"] = parsed.pageURL?.absoluteString == "https://example.com/releases/tag/v9.9.9"
        checks["parse_notes"] = parsed.notes == "测试说明"
        info["fixture_version"] = parsed.version
    } else {
        checks["parse_version"] = false
        checks["parse_dmg"] = false
        checks["parse_page"] = false
        checks["parse_notes"] = false
    }

    // 3. GitHub Releases API 形状兼容
    let api = """
    {"tag_name":"v1.4.0","html_url":"https://github.com/x/y/releases/tag/v1.4.0",
     "body":"notes","assets":[{"name":"Otter.dmg","browser_download_url":"https://github.com/x/y/releases/download/v1.4.0/Otter.dmg"}]}
    """
    if let data = api.data(using: .utf8), let parsed = try? UpdateService.parse(data) {
        checks["parse_api_version"] = parsed.version == "1.4.0"
        checks["parse_api_asset"] = parsed.dmgURL?.lastPathComponent == "Otter.dmg"
    } else {
        checks["parse_api_version"] = false
        checks["parse_api_asset"] = false
    }

    // 4. 缺 version 必须报错，不能被当成「已是最新」
    checks["parse_rejects_missing_version"] = (try? UpdateService.parse(Data("{\"dmg\":\"https://a/b.dmg\"}".utf8))) == nil
    checks["parse_rejects_non_json"] = (try? UpdateService.parse(Data("not json".utf8))) == nil

    // 5. 远端更新判定（file:// fixture）
    setenv("OTTER_UPDATE_FIXTURE", "1", 1)
    setenv("OTTER_UPDATE_CURRENT", "0.31.0", 1)
    checks["current_version_override"] = UpdateService.currentVersion == "0.31.0"

    func checkFeed(_ file: String) -> UpdateCheck? {
        waitForAsync(timeout: 5) { (done: @escaping (UpdateCheck) -> Void) in
            UpdateService.check(feedURLString: file, completionQueue: nil, completion: done)
        }
    }

    func fileURL(_ path: String) -> String { "file://" + path }

    if case .available(let item)? = checkFeed(fileURL(feedPath)) {
        checks["feed_reports_available"] = item.version == "9.9.9"
    } else {
        checks["feed_reports_available"] = false
    }

    let oldFeed = root + "/old.json"
    try? "{\"version\":\"0.30.0\"}".write(toFile: oldFeed, atomically: true, encoding: .utf8)
    if case .upToDate(let current)? = checkFeed(fileURL(oldFeed)) {
        checks["feed_reports_uptodate"] = current == "0.31.0"
    } else {
        checks["feed_reports_uptodate"] = false
    }

    let brokenFeed = root + "/broken.json"
    try? "{}".write(toFile: brokenFeed, atomically: true, encoding: .utf8)
    if case .failure? = checkFeed(fileURL(brokenFeed)) {
        checks["feed_reports_failure"] = true
    } else {
        checks["feed_reports_failure"] = false
    }

    // 6. 下载地址只认 https
    var rejectedHTTP = false
    if let url = URL(string: "http://example.com/Otter.dmg") {
        let result = waitForAsync(timeout: 5) { (done: @escaping (Result<URL, Error>) -> Void) in
            UpdateService.download(url, completion: done)
        }
        rejectedHTTP = result?.isFailure == true
    }
    checks["download_rejects_http"] = rejectedHTTP

    // 7. 自动安装只允许 GitHub 域名（防任意地址替换应用）
    checks["trusted_github"] = UpdateInstaller.isTrustedDMG(URL(string: "https://github.com/a/b.dmg")!)
    checks["trusted_objects"] = UpdateInstaller.isTrustedDMG(URL(string: "https://objects.githubusercontent.com/a/b.dmg")!)
    checks["trusted_raw"] = UpdateInstaller.isTrustedDMG(URL(string: "https://raw.githubusercontent.com/a/b.dmg")!)
    checks["reject_other_host"] = !UpdateInstaller.isTrustedDMG(URL(string: "https://evil.example.com/b.dmg")!)

    info["checks_total"] = checks.count
    info["checks_failed"] = checks.values.filter { !$0 }.count
    emitSelfTestJSON(["mode": "update",
                      "ok": checks.values.allSatisfy { $0 },
                      "checks": checks,
                      "info": info])
}

private extension Result {
    var isFailure: Bool {
        if case .failure = self { return true }
        return false
    }
}
