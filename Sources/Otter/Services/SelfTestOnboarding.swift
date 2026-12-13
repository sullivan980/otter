import Foundation
import UserNotifications

// MARK: - onboarding 自测（纯逻辑，不弹窗口）
//
// 覆盖：FDA / 通知 / 登录项的权限状态映射；「刚授权未重启」；
// 首启门控（跳过/完成 → 不再弹；新会话 → 再弹）；深链与文案存在性。

func runSelfTestOnboarding() {
    var checks: [String: Bool] = [:]

    // 完全磁盘访问状态映射
    checks["fdaGranted"] = OnboardingLogic.fdaState(status: .granted, requestedAccess: false) == .granted
    checks["fdaDeniedNotRequested"] = OnboardingLogic.fdaState(status: .denied, requestedAccess: false) == .notGranted
    checks["fdaDeniedRequestedRestart"] = OnboardingLogic.fdaState(status: .denied, requestedAccess: true) == .restartNeeded
    checks["fdaUnknownTreatedOff"] = OnboardingLogic.fdaState(status: .unknown, requestedAccess: false) == .notGranted
    checks["fdaUnknownRequestedStaysOff"] = OnboardingLogic.fdaState(status: .unknown, requestedAccess: true) == .notGranted

    // 通知状态映射
    checks["notificationAuthorized"] = OnboardingLogic.notificationState(.authorized) == .granted
    checks["notificationProvisional"] = OnboardingLogic.notificationState(.provisional) == .granted
    checks["notificationDenied"] = OnboardingLogic.notificationState(.denied) == .notGranted
    checks["notificationNotDetermined"] = OnboardingLogic.notificationState(.notDetermined) == .notGranted

    // 登录项状态映射
    checks["loginEnabled"] = OnboardingLogic.loginState(.enabled) == .granted
    checks["loginNotRegistered"] = OnboardingLogic.loginState(.notRegistered) == .notGranted
    checks["loginRequiresApproval"] = OnboardingLogic.loginState(.requiresApproval) == .notGranted
    checks["loginUnsupported"] = OnboardingLogic.loginState(.unsupported) == .notGranted

    // 状态文案 / 深链 / 文案存在性
    checks["statusTextGranted"] = OnboardingLogic.statusText(.granted) == L("已开启", "On")
    checks["statusTextOff"] = OnboardingLogic.statusText(.notGranted) == L("未开启", "Off")
    checks["statusTextRestart"] = OnboardingLogic.statusText(.restartNeeded) == L("需重启生效", "Restart to apply")
    checks["deepLinkPrimary"] = OnboardingLogic.fullDiskAccessURLs.first
        == "x-apple.systempreferences:com.apple.settings.PrivacySecurity.extension?Privacy_AllFiles"
    checks["deepLinkFallback"] = OnboardingLogic.fullDiskAccessURLs.last
        == "x-apple.systempreferences:com.apple.preference.security?Privacy_AllFiles"
    checks["copyComplete"] = [
        OnboardingCopy.fullDiskAccessTitle,
        OnboardingCopy.fullDiskAccessWhy,
        OnboardingCopy.fullDiskAccessSteps,
        OnboardingCopy.notificationsTitle,
        OnboardingCopy.notificationsWhy,
        OnboardingCopy.loginItemTitle,
        OnboardingCopy.loginItemWhy,
    ].allSatisfy { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }

    // 首启门控：跳过/完成后不再弹；换新会话（新 defaults）再弹；环境变量可跳过
    let suite = "otter.selftest.onboarding.\(UUID().uuidString)"
    guard let defaults = UserDefaults(suiteName: suite) else {
        emitSelfTestJSON(["mode": "onboarding", "ok": false, "error": "无法创建测试 UserDefaults"])
        return
    }
    defaults.removePersistentDomain(forName: suite)
    checks["gateFreshShows"] = OnboardingLogic.shouldPresent(defaults: defaults, envSkip: false)
    OnboardingLogic.markCompleted(defaults: defaults)
    checks["gateAfterSkipHidden"] = !OnboardingLogic.shouldPresent(defaults: defaults, envSkip: false)
    checks["gateEnvSkipHidden"] = !OnboardingLogic.shouldPresent(defaults: defaults, envSkip: true)
    OnboardingLogic.reset(defaults: defaults)
    checks["gateResetShows"] = OnboardingLogic.shouldPresent(defaults: defaults, envSkip: false)
    defaults.removePersistentDomain(forName: suite)

    // 新会话用独立 defaults 再验一次「首次仍会弹」
    let suite2 = "otter.selftest.onboarding.\(UUID().uuidString)"
    let defaults2 = UserDefaults(suiteName: suite2)
    defaults2?.removePersistentDomain(forName: suite2)
    checks["newSessionShows"] = OnboardingLogic.shouldPresent(defaults: defaults2 ?? .standard, envSkip: false)
    defaults2?.removePersistentDomain(forName: suite2)

    checks["completedKey"] = !OnboardingLogic.completedKey.isEmpty

    let failures = checks.filter { !$0.value }.keys.sorted()
    emitSelfTestJSON([
        "mode": "onboarding",
        "ok": failures.isEmpty,
        "checks": checks,
        "failures": failures,
        "completed_key": OnboardingLogic.completedKey,
        "fda_primary_url": OnboardingLogic.fullDiskAccessURLs.first ?? "",
    ])
}
