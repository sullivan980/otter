import Foundation

/// 只保留本次预览过的普通文件。临时目录本身绝不加入通用清理白名单。
struct AITemporaryFiles {
    static let id = "ai_temp"
    // 卸载后仍可按临时文件前缀和工具目录识别，不依赖已安装应用清单。
    private static let tools = [
        "dsh": "DSH", "cursor": "Cursor", "workbuddy": "WorkBuddy", "codebuddy": "CodeBuddy",
        "claude": "Claude", "codex": "Codex", "gemini": "Gemini", "antigravity": "Antigravity",
        "opencode": "OpenCode", "trae": "Trae", "windsurf": "Windsurf", "codeium": "Codeium",
        "copilot": "Copilot", "qoder": "Qoder", "kiro": "Kiro", "cline": "Cline",
        "qwen": "Qwen", "kimi": "Kimi", "openclaw": "OpenClaw", "aider": "Aider"
    ]
    private struct Stamp: Equatable {
        let device: dev_t
        let inode: ino_t
        let seconds: Int
        let nanos: Int
    }
    private var files: [String: Stamp] = [:]

    private func metadata(_ path: String, now: Date) -> (Stamp, Int, Int64)? {
        var info = stat()
        guard lstat(path, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
              info.st_uid == getuid(), info.st_nlink == 1,
              URL(fileURLWithPath: path).resolvingSymlinksInPath().path == path,
              !WhitelistStore.shared.contains(path) else { return nil }
        let days = Int((now.timeIntervalSince1970 - Double(info.st_mtimespec.tv_sec)) / 86400)
        guard days >= 7 else { return nil }
        return (Stamp(device: info.st_dev, inode: info.st_ino, seconds: info.st_ctimespec.tv_sec,
                      nanos: info.st_ctimespec.tv_nsec),
                days, info.st_blocks * 512)
    }

    func canTrash(_ path: String) -> Bool {
        guard let original = files[path] else { return false }
        return metadata(path, now: Date())?.0 == original
    }

    mutating func scan(testHome: String?, now: Date, cancelled: () -> Bool) -> CleanCategory {
        files.removeAll()
        let fm = FileManager.default
        let home = URL(fileURLWithPath: testHome ?? NSHomeDirectory()).resolvingSymlinksInPath()
        let roots = testHome == nil ? [fm.temporaryDirectory, URL(fileURLWithPath: "/tmp")]
                                    : [home.appendingPathComponent("tmp")]
        var items: [CleanItem] = []
        let scripts: Set<String> = ["py", "sh", "bash", "zsh", "js", "mjs", "cjs", "ts", "rb", "swift"]

        func children(_ dir: URL) -> [URL] {
            guard !cancelled(), dir.resolvingSymlinksInPath().path == dir.path else { return [] }
            // 保留父目录的路径写法，避免 Foundation 在 /tmp 和 /private/tmp 之间切换。
            let names = (try? fm.contentsOfDirectory(atPath: dir.path)) ?? []
            return names.compactMap { $0.hasPrefix(".") ? nil : dir.appendingPathComponent($0, isDirectory: false) }
        }
        func add(_ url: URL, tool: String, output: Bool = false) {
            guard !cancelled(), output || scripts.contains(url.pathExtension.lowercased()),
                  files[url.path] == nil, let (stamp, days, bytes) = metadata(url.path, now: now) else { return }
            files[url.path] = stamp
            let kind = output ? L("工具输出", "Tool output") : L("临时脚本", "Temporary script")
            items.append(CleanItem(id: url.path, label: "\(tool) · \(url.lastPathComponent)", bytes: bytes,
                                   confidence: .low, score: CleanConfidence.low.weight, ageDays: days,
                                   evidence: L("\(kind) · \(days) 天未修改 · \(url.path)",
                                               "\(kind) · Unchanged for \(days) days · \(url.path)")))
        }

        func scanScripts(_ directory: URL, tool: String) {
            for file in children(directory) { add(file, tool: tool) }
        }
        for root in roots {
            for url in children(root.resolvingSymlinksInPath()) {
                if cancelled() { break }
                let name = url.lastPathComponent.lowercased()
                guard let separator = name.firstIndex(where: { $0 == "-" || $0 == "_" }),
                      let tool = Self.tools[String(name[..<separator])] else { continue }
                let suffix = name[name.index(after: separator)...]
                add(url, tool: tool)
                if name.hasPrefix("dsh-spill-") {
                    for session in children(url) where session.lastPathComponent.hasPrefix("session-") {
                        for file in children(session) where file.pathExtension == "txt" {
                            add(file, tool: tool, output: true)
                        }
                    }
                } else if suffix.hasPrefix("subprocess-") || suffix.hasPrefix("agent-")
                            || suffix.hasPrefix("tmp-") || suffix.hasPrefix("temp-") {
                    scanScripts(url, tool: tool)
                }
            }
        }
        for (key, tool) in Self.tools {
            if cancelled() { break }
            let app = key == "dsh" ? "DeepSeek Harness" : tool
            for base in [".\(key)", "Library/Application Support/\(app)"] {
                for folder in ["tmp", "temp"] {
                    scanScripts(home.appendingPathComponent("\(base)/\(folder)"), tool: tool)
                }
            }
        }
        for container in children(home.appendingPathComponent("Library/Containers")) {
            let bundle = container.lastPathComponent.lowercased()
            if bundle == "com.tencent.workbuddy" || bundle.hasPrefix("com.tencent.workbuddy.") {
                scanScripts(container.appendingPathComponent("Data/tmp"), tool: "WorkBuddy")
            }
        }
        for file in children(home.appendingPathComponent(".local/share/opencode/tool-output"))
            where file.lastPathComponent.hasPrefix("tool_") && file.pathExtension.isEmpty {
            add(file, tool: "OpenCode", output: true)
        }
        for project in children(home.appendingPathComponent(".cursor/projects")) {
            for file in children(project.appendingPathComponent("agent-tools")) where file.pathExtension == "txt" {
                if UUID(uuidString: file.deletingPathExtension().lastPathComponent) != nil {
                    add(file, tool: "Cursor", output: true)
                }
            }
        }
        return CleanCategory(id: Self.id, title: L("AI 临时文件", "AI Temporary Files"),
                             bytes: items.reduce(0) { $0 + $1.bytes }, items: items)
    }
}
