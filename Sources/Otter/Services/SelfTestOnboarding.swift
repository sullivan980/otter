import Foundation
import UserNotifications

// MARK: - onboarding 自测（纯逻辑，不弹窗口）
//
// 覆盖：权限状态映射；首启门控（全新/升级/重装/已完成/环境跳过）；
// 「FDA+通知已授权则不弹」；安装指纹存取；深链与五步文案完整性。

func runSelfTestOnboarding() {
    var checks: [String: Bool] = [:]

    // 完全磁盘访问状态映射
    checks["fdaGranted"] = OnboardingLogic.fdaState(status: .granted, requestedAccess: false) == .granted
    checks["fdaDeniedNotRequested"] = OnboardingLogic.fdaState(status: .denied, requestedAccess: false) == .notGranted
    checks["fdaDeniedRequestedRestart"] = OnboardingLogic.fdaState(status: .denied, requestedAccess: true) == .restartNeeded
    checks["fdaUnknownTreatedOff"] = OnboardingLogic.fdaState(status: .unknown, requestedAccess: false) == .notGranted

    // 通知 / 登录项映射
    checks["notificationAuthorized"] = OnboardingLogic.notificationState(.authorized) == .granted
    checks["notificationProvisional"] = OnboardingLogic.notificationState(.provisional) == .granted
    checks["notificationDenied"] = OnboardingLogic.notificationState(.denied) == .notGranted
    checks["notificationNotDetermined"] = OnboardingLogic.notificationState(.notDetermined) == .notGranted
    checks["loginEnabled"] = OnboardingLogic.loginState(.enabled) == .granted
    checks["loginNotRegistered"] = OnboardingLogic.loginState(.notRegistered) == .notGranted
    checks["loginRequiresApproval"] = OnboardingLogic.loginState(.requiresApproval) == .notGranted

    // 状态文案
    checks["statusTextGranted"] = OnboardingLogic.statusText(.granted) == L("已开启", "On")
    checks["statusTextOff"] = OnboardingLogic.statusText(.notGranted) == L("未开启", "Off")
    checks["statusTextRestart"] = OnboardingLogic.statusText(.restartNeeded) == L("需重启生效", "Restart to apply")

    // 首启门控：全新 / 升级 / 重装 / 已完成 / 环境跳过
    let current = OnboardingInstallStamp(path: "/Applications/Otter.app", created: 100, version: "1.0.0")
    let same = OnboardingInstallStamp(path: "/Applications/Otter.app", created: 100, version: "1.0.0")
    let reinstall = OnboardingInstallStamp(path: "/Applications/Otter.app", created: 200, version: "1.0.0")
    let upgrade = OnboardingInstallStamp(path: "/Applications/Otter.app", created: 300, version: "1.1.0")

    func decision(_ stored: OnboardingInstallStamp?, _ stamp: OnboardingInstallStamp,
                  completed: Bool, legacy: Bool = false, priorInstall: Bool = false,
                  envSkip: Bool = false) -> OnboardingLaunchDecision {
        OnboardingGate.decide(stored: stored, current: stamp, completed: completed,
                              legacyCompleted: legacy, priorInstall: priorInstall, envSkip: envSkip)
    }

    let fresh = decision(nil, current, completed: false)
    checks["gateFreshShows"] = fresh.show && fresh.storeStamp && !fresh.resetCompleted
    checks["gateFreshCompletedHidden"] = !decision(nil, current, completed: true).show
    checks["gateFreshLegacyHidden"] = !decision(nil, current, completed: false, legacy: true).show
    checks["gatePriorInstallHidden"] = !decision(nil, current, completed: false, priorInstall: true).show
    checks["gateUpgradeHidden"] = {
        let d = decision(same, upgrade, completed: true)
        return !d.show && d.storeStamp && !d.resetCompleted
    }()
    checks["gateUpgradeKeepsCompleted"] = {
        let d = decision(same, upgrade, completed: true)
        return !d.show
    }()
    checks["gateReinstallShows"] = {
        let d = decision(same, reinstall, completed: true)
        return d.show && d.resetCompleted && d.storeStamp
    }()
    checks["gateSameInstallDoneHidden"] = !decision(same, current, completed: true).show
    checks["gateSameInstallNotDoneShows"] = decision(same, current, completed: false).show
    checks["gateEnvSkipHidden"] = {
        let d = decision(nil, current, completed: false, envSkip: true)
        return !d.show && !d.storeStamp
    }()

    // 已授权则不弹
    checks["autoCompleteBoth"] = OnboardingGate.shouldAutoComplete(fdaGranted: true, notificationsGranted: true)
    checks["autoCompleteNeedsBothFdaOnly"] = !OnboardingGate.shouldAutoComplete(fdaGranted: true, notificationsGranted: false)
    checks["autoCompleteNeedsBothNotifOnly"] = !OnboardingGate.shouldAutoComplete(fdaGranted: false, notificationsGranted: true)
    checks["notificationsGrantedMapping"] = OnboardingGate.notificationsGranted(.authorized)
        && OnboardingGate.notificationsGranted(.provisional)
        && !OnboardingGate.notificationsGranted(.denied)
        && !OnboardingGate.notificationsGranted(.notDetermined)

    // 安装指纹存取
    let suite = "otter.selftest.onboarding.\(UUID().uuidString)"
    let defaults = UserDefaults(suiteName: suite)!
    defaults.removePersistentDomain(forName: suite)
    checks["stampEmpty"] = OnboardingGate.loadStamp(defaults: defaults) == nil
    checks["priorInstallMarker"] = {
        let suiteName = "otter.selftest.onboarding.prior.\(UUID().uuidString)"
        let d = UserDefaults(suiteName: suiteName)!
        d.removePersistentDomain(forName: suiteName)
        let empty = !OnboardingGate.hasPriorInstall(defaults: d)
        d.set("custom", forKey: "menuBarStyle")
        let marked = OnboardingGate.hasPriorInstall(defaults: d)
        d.removePersistentDomain(forName: suiteName)
        return empty && marked
    }()
    OnboardingGate.saveStamp(current, defaults: defaults)
    checks["stampRoundTrip"] = OnboardingGate.loadStamp(defaults: defaults) == current
    OnboardingGate.markCompleted(defaults: defaults)
    checks["markCompleted"] = defaults.bool(forKey: OnboardingGate.completedKey)
    OnboardingGate.reset(defaults: defaults)
    checks["resetClears"] = !defaults.bool(forKey: OnboardingGate.completedKey)
        && OnboardingGate.loadStamp(defaults: defaults) == nil
    defaults.removePersistentDomain(forName: suite)

    // 共用深链 / 五步文案 / key
    checks["deepLinkShared"] = OnboardingLogic.fullDiskAccessURLs == FullDiskAccessProbe.settingsURLs
    checks["deepLinkPrimary"] = OnboardingLogic.fullDiskAccessURLs.first
        == "x-apple.systempreferences:com.apple.settings.PrivacySecurity.extension?Privacy_AllFiles"
    checks["deepLinkFallback"] = OnboardingLogic.fullDiskAccessURLs.last
        == "x-apple.systempreferences:com.apple.preference.security?Privacy_AllFiles"
    checks["copyComplete"] = [
        OnboardingCopy.fullDiskAccessTitle,
        OnboardingCopy.fullDiskAccessWhy,
        OnboardingCopy.fullDiskAccessWithout,
        OnboardingCopy.fullDiskAccessSteps,
        OnboardingCopy.notificationsTitle,
        OnboardingCopy.notificationsWhy,
        OnboardingCopy.notificationsWithout,
        OnboardingCopy.notificationsSteps,
        OnboardingCopy.loginItemTitle,
        OnboardingCopy.loginItemWhy,
        OnboardingCopy.loginItemWithout,
        OnboardingCopy.loginItemSteps,
    ].allSatisfy { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
    checks["forbiddenWords"] = {
        let all = [
            OnboardingCopy.fullDiskAccessWhy, OnboardingCopy.fullDiskAccessWithout,
            OnboardingCopy.fullDiskAccessSteps, OnboardingCopy.notificationsWhy,
            OnboardingCopy.notificationsWithout, OnboardingCopy.notificationsSteps,
            OnboardingCopy.loginItemWhy, OnboardingCopy.loginItemWithout,
            OnboardingCopy.loginItemSteps,
        ].joined(separator: " ").lowercased()
        return !all.contains("tcc") && !all.contains("eperm") && !all.contains("沙盒")
    }()
    checks["completedKey"] = OnboardingGate.completedKey == "otterOnboardingPermissionsDone"

    let failures = checks.filter { !$0.value }.keys.sorted()
    emitSelfTestJSON([
        "mode": "onboarding",
        "ok": failures.isEmpty,
        "checks": checks,
        "failures": failures,
        "completed_key": OnboardingGate.completedKey,
        "fda_primary_url": OnboardingLogic.fullDiskAccessURLs.first ?? "",
        "step_count": OnboardingModel.stepCount,
    ])
}
