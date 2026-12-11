import Foundation

// MARK: - 残留 / 孤儿匹配规则（D4 抽出的公共实现）
//
// 卸载分区「疑似残留」与清理分区「证据链」用的是同一套判定：
//   · 条目名 → 可比较键（去 .plist/.savedState 后缀、去 group. 前缀、去 TeamID 前缀）；
//   · 键是否映射到某个已装应用（bundleId 双向包含 / 归一化名称包含）；
//   · 系统前缀（com.apple.* / org.cups.* / 已知守护进程命名）视为「疑似系统」，不算孤儿。
//
// 抽成公共 enum 的原因：两处各写一套必然漂移（一处改 TeamID 规则、另一处忘了改）。
// 这里只做纯字符串判定，不碰文件系统，也不包含任何删除路径。

/// 已装应用的 bundleId / 名称索引（双向匹配：条目→应用、应用→条目）。
struct AppIdentities {
    private(set) var bundleIds: Set<String> = []
    private(set) var names: Set<String> = []

    init(apps: [AppItem]) {
        for app in apps {
            if let bundleId = app.bundleId, !bundleId.isEmpty {
                bundleIds.insert(bundleId.lowercased())
            }
            let normalized = ResidueMatching.normalize(app.name)
            if normalized.count >= 3 { names.insert(normalized) }
        }
        // 自身永远算「已装」：避免把 Otter 自己的缓存/偏好列为孤儿残留。
        if let own = Bundle.main.bundleIdentifier, !own.isEmpty {
            bundleIds.insert(own.lowercased())
        }
        bundleIds.insert("com.ottermac.app")
        names.insert("otter")
    }

    /// 条目键是否映射到某个已装应用。
    func matches(_ rawKey: String) -> Bool {
        let key = rawKey.lowercased()
        guard !key.isEmpty else { return false }
        if bundleIds.contains(key) { return true }
        for bundleId in bundleIds where bundleId.count >= 4 {
            if key == bundleId { return true }
            if key.hasSuffix("." + bundleId) { return true }
            if key.contains("." + bundleId + ".") { return true }
        }
        let normalized = ResidueMatching.normalize(key)
        guard normalized.count >= 3 else { return false }
        if names.contains(normalized) { return true }
        for name in names where name.count >= 4 {
            if normalized.hasSuffix(name) || normalized.hasPrefix(name) || normalized.contains(name) { return true }
        }
        return false
    }
}

enum ResidueMatching {
    /// 从条目名推导可比较的键：去后缀、去 group. 前缀、去 TeamID 前缀。
    static func candidateKeys(_ rawName: String) -> [String] {
        var keys: [String] = []
        var bases = [rawName]
        for suffix in [".plist", ".savedState", ".binarycookies", ".lockfile"] where rawName.hasSuffix(suffix) {
            bases.append(String(rawName.dropLast(suffix.count)))
        }
        for base in bases {
            var variants = [base]
            if base.hasPrefix("group.") { variants.append(String(base.dropFirst("group.".count))) }
            for variant in variants {
                if let stripped = stripTeamPrefix(variant) { variants.append(stripped) }
            }
            for variant in variants where !variant.isEmpty {
                if !keys.contains(variant) { keys.append(variant) }
            }
        }
        return keys
    }

    /// Group Containers 常见 `TEAMID.group.<bundleId>` / `TEAMID.<bundleId>`：去掉 8–10 位全大写 TeamID 前缀。
    private static func stripTeamPrefix(_ value: String) -> String? {
        guard let dot = value.firstIndex(of: ".") else { return nil }
        let head = String(value[value.startIndex..<dot])
        guard (8...10).contains(head.count), head == head.uppercased() else { return nil }
        guard head.rangeOfCharacter(from: CharacterSet(charactersIn: "0123456789").union(.uppercaseLetters)) != nil else { return nil }
        guard head.rangeOfCharacter(from: CharacterSet.uppercaseLetters) != nil else { return nil }
        return String(value[value.index(after: dot)...])
    }

    /// 系统/守护进程特征：系统前缀、已知系统目录名、系统守护进程命名。
    static func isSystemish(name: String, keys: [String], kind: String) -> Bool {
        let lowered = keys.map { $0.lowercased() }
        for key in lowered {
            if key.hasPrefix("com.apple.") || key == "com.apple" { return true }
            if key.hasPrefix("group.com.apple.") { return true }
            if key.hasPrefix("system.") || key.hasPrefix("org.swift.") { return true }
            for prefix in systemDaemonPrefixes where key.hasPrefix(prefix) { return true }
        }
        let normalizedName = normalize(name)
        if systemDirectoryNames.contains(normalizedName) { return true }
        // ByHost 这类带主机 UUID 的系统目录
        if normalizedName.hasPrefix("byhost") { return true }
        if kind == "agent", lowered.contains(where: { $0.hasPrefix("com.apple.") }) { return true }
        return false
    }

    /// 条目键 → 「所属应用」展示名（证据文案用）。
    ///
    /// 取分段最少的键（`com.example.voiceapp` 优于 `com.example.voiceapp.savedState`），
    /// 再取最后一段作为应用名；`legacy-tool-runner` 这类无点名称原样保留。
    static func inferredOwnerName(from keys: [String]) -> String {
        let candidates = keys.filter { !$0.isEmpty }
        func segments(_ value: String) -> Int { value.split(separator: ".").count }
        let best = candidates.min { lhs, rhs in
            let l = segments(lhs), r = segments(rhs)
            if l != r { return l < r }
            return lhs.count < rhs.count
        } ?? ""
        let parts = best.split(separator: ".")
        let tail = parts.last.map(String.init) ?? best
        return tail.isEmpty ? best : tail
    }

    static func normalize(_ value: String) -> String {
        let dropped = value.lowercased().filter { $0.isLetter || $0.isNumber }
        return dropped
    }

    static let systemDaemonPrefixes = [
        "org.cups.", "com.openssh.", "com.vix.", "org.postfix.", "org.apache.",
        "com.apple.", "ws.agile.", "com.oracle.java", "org.pqrs.", "com.google.keystone.system",
    ]

    static let systemDirectoryNames: Set<String> = [
        "apple", "cloudkit", "knowledged", "knowledge", "mobiledevice", "systempolicy",
        "caches", "diagnosticreports", "crashreporter", "comapple", "getkit",
        "livetext", "sirikit", "shortcuts", "trial", "rapportd",
    ]
}