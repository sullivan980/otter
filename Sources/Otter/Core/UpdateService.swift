import Foundation

struct UpdateInfo: Equatable {
    var version: String
    var dmgURL: URL?
    var pageURL: URL?
    var notes: String
}

enum UpdateCheck {
    case upToDate(current: String)
    case available(UpdateInfo)
    case failure(String)
}

/// 检查更新：默认读仓库根的 `update.json`（raw 地址，不限流），也兼容 GitHub Releases API 的 JSON。
/// 只有用户点「检查更新」时才发这一次请求，平时零联网。
enum UpdateService {
    /// 一次性请求专用会话：不留磁盘缓存（隐私）也不受系统 HTTP 缓存影响。
    private static let session: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 20
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        return URLSession(configuration: config)
    }()

    /// 语义版本比较：a > b 返回 1，相等 0，小于 -1。
    static func compare(_ a: String, _ b: String) -> Int {
        func parts(_ s: String) -> [Int] {
            s.trimmingCharacters(in: CharacterSet(charactersIn: "vV"))
                .split(separator: ".")
                .map { Int($0.prefix(while: { $0.isNumber })) ?? 0 }
        }
        let pa = parts(a), pb = parts(b)
        for i in 0..<max(pa.count, pb.count) {
            let x = i < pa.count ? pa[i] : 0
            let y = i < pb.count ? pb[i] : 0
            if x != y { return x > y ? 1 : -1 }
        }
        return 0
    }

    static var currentVersion: String {
        if let v = ProcessInfo.processInfo.environment["OTTER_UPDATE_CURRENT"], !v.isEmpty { return v }
        return Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0.0.0"
    }

    /// 自测用：`completionQueue` 传 nil 时直接在当前线程回调（selftest 里主队列不跑 RunLoop）。
    static func check(feedURLString: String,
                      completionQueue: DispatchQueue? = .main,
                      completion: @escaping (UpdateCheck) -> Void) {
        func finish(_ result: UpdateCheck) {
            if let queue = completionQueue {
                queue.async { completion(result) }
            } else {
                completion(result)
            }
        }

        let trimmed = feedURLString.trimmingCharacters(in: .whitespacesAndNewlines)
        let fixtureAllowed = ProcessInfo.processInfo.environment["OTTER_UPDATE_FIXTURE"] != nil
        guard !trimmed.isEmpty, let url = URL(string: trimmed), let scheme = url.scheme?.lowercased(),
              scheme == "https" || (scheme == "file" && fixtureAllowed) else {
            finish(.failure(L("更新源未配置（需要 https 地址）", "Update feed not configured (https required)")))
            return
        }

        // 自测 fixture：file:// 直接读盘（URLSession 不支持 file scheme）。
        if scheme == "file" {
            guard let data = try? Data(contentsOf: url) else {
                finish(.failure(L("检查更新失败：读不到 fixture", "Update check failed: fixture unreadable")))
                return
            }
            finish(evaluate(data))
            return
        }

        session.dataTask(with: url) { data, _, error in
            if let error = error {
                finish(.failure(L("检查更新失败：\(error.localizedDescription)",
                                  "Update check failed: \(error.localizedDescription)")))
                return
            }
            guard let data = data else {
                finish(.failure(L("检查更新失败：无响应数据", "Update check failed: empty response")))
                return
            }
            finish(evaluate(data))
        }.resume()
    }

    /// 把一份更新源 JSON 变成检查结果（自测与网络分支共用）。
    static func evaluate(_ data: Data) -> UpdateCheck {
        do {
            let info = try parse(data)
            let current = currentVersion
            return compare(info.version, current) > 0 ? .available(info) : .upToDate(current: current)
        } catch {
            return .failure(L("更新源解析失败：\(error.localizedDescription)",
                              "Update feed parse failed: \(error.localizedDescription)"))
        }
    }

    static func parse(_ data: Data) throws -> UpdateInfo {
        guard let obj = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw NSError(domain: "OtterUpdate", code: 1,
                          userInfo: [NSLocalizedDescriptionKey: L("不是 JSON 对象", "not a JSON object")])
        }
        // GitHub Releases API 形状
        if let tag = obj["tag_name"] as? String {
            let version = tag.trimmingCharacters(in: CharacterSet(charactersIn: "vV"))
            var dmg: URL?
            if let assets = obj["assets"] as? [[String: Any]] {
                for a in assets {
                    if let name = a["name"] as? String, name.lowercased().hasSuffix(".dmg"),
                       let s = a["browser_download_url"] as? String, let u = URL(string: s) {
                        dmg = u
                        break
                    }
                }
            }
            let page = (obj["html_url"] as? String).flatMap(URL.init(string:))
            return UpdateInfo(version: version, dmgURL: dmg, pageURL: page, notes: obj["body"] as? String ?? "")
        }
        // 自定义 JSON（update.json）
        guard let version = obj["version"] as? String, !version.isEmpty else {
            throw NSError(domain: "OtterUpdate", code: 2,
                          userInfo: [NSLocalizedDescriptionKey: L("缺少 version", "missing version")])
        }
        return UpdateInfo(version: version,
                          dmgURL: (obj["dmg"] as? String).flatMap(URL.init(string:)),
                          pageURL: (obj["page"] as? String).flatMap(URL.init(string:)),
                          notes: obj["notes"] as? String ?? "")
    }

    /// 下载 DMG 到临时目录（不安装，交给 UpdateInstaller 或用户自己打开）。
    static func download(_ url: URL, completion: @escaping (Result<URL, Error>) -> Void) {
        guard url.scheme?.lowercased() == "https" else {
            completion(.failure(NSError(domain: "OtterUpdate", code: 3,
                                        userInfo: [NSLocalizedDescriptionKey: L("只允许 https 下载地址", "https download only")])))
            return
        }
        session.downloadTask(with: url) { tmp, _, error in
            if let error = error {
                DispatchQueue.main.async { completion(.failure(error)) }
                return
            }
            guard let tmp = tmp else {
                DispatchQueue.main.async {
                    completion(.failure(NSError(domain: "OtterUpdate", code: 4,
                                                userInfo: [NSLocalizedDescriptionKey: L("下载失败：无文件", "download failed: no file")])))
                }
                return
            }
            let dest = FileManager.default.temporaryDirectory.appendingPathComponent("Otter-update.dmg")
            try? FileManager.default.removeItem(at: dest)
            do {
                try FileManager.default.copyItem(at: tmp, to: dest)
                DispatchQueue.main.async { completion(.success(dest)) }
            } catch {
                DispatchQueue.main.async { completion(.failure(error)) }
            }
        }.resume()
    }
}
