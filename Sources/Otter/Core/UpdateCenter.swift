import AppKit
import Combine

/// 「检查更新 / 下载安装」的唯一入口：菜单栏与设置页共用同一份状态。
/// 只在用户显式点击时联网，不做后台轮询（保持零常驻请求）。
final class UpdateCenter: ObservableObject {
    static let shared = UpdateCenter()

    enum Phase: Equatable {
        case idle
        case checking
        case upToDate(String)
        case available(UpdateInfo)
        case downloading
        case installing
        case failed(String)
    }

    @Published private(set) var phase: Phase = .idle
    private var pending: ((UpdateCheck) -> Void)?

    var currentVersion: String { UpdateService.currentVersion }

    var isBusy: Bool {
        switch phase {
        case .checking, .downloading, .installing: return true
        default: return false
        }
    }

    /// 检查更新。`completion` 用于菜单栏那种「点完要弹一个框」的场景；设置页只读 `phase`。
    func check(completion: ((UpdateCheck) -> Void)? = nil) {
        guard !isBusy else { return }
        phase = .checking
        pending = completion
        UpdateService.check(feedURLString: Prefs.shared.updateFeedURL) { [weak self] result in
            guard let self = self else { return }
            switch result {
            case .upToDate(let current):
                self.phase = .upToDate(current)
            case .available(let info):
                self.phase = .available(info)
            case .failure(let message):
                self.phase = .failed(message)
            }
            let callback = self.pending
            self.pending = nil
            callback?(result)
        }
    }

    /// 下载 → 校验版本 → 退出后替换 → 重启。成功后会主动退出当前进程。
    func install(_ info: UpdateInfo) {
        guard !isBusy else { return }
        guard let dmg = info.dmgURL else {
            phase = .failed(L("更新源没有给出 DMG 地址", "Update feed has no DMG URL"))
            return
        }
        phase = .downloading
        UpdateService.download(dmg) { [weak self] result in
            guard let self = self else { return }
            switch result {
            case .failure(let error):
                self.phase = .failed(error.localizedDescription)
            case .success(let file):
                self.phase = .installing
                UpdateInstaller.installDownloaded(dmgURL: file, expectedVersion: info.version) { installResult in
                    DispatchQueue.main.async {
                        switch installResult {
                        case .failure(let error):
                            self.phase = .failed(error.localizedDescription)
                        case .success:
                            // helper 在旧进程退出后替换 .app 并重新打开。
                            DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
                                NSApp.terminate(nil)
                            }
                        }
                    }
                }
            }
        }
    }

    /// 放弃当前结果（设置页「稍后」用）。
    func reset() {
        guard !isBusy else { return }
        phase = .idle
    }
}
