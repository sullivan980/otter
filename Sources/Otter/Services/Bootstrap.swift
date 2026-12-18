import AppKit
import Foundation

/// 正式构建禁用验收参数，编译器可直接消除相关分支。
func testOption(_ key: String) -> String? {
    #if OTTER_TESTING
    return ProcessInfo.processInfo.environment[key]
    #else
    return nil
    #endif
}

func bootstrapServices() {
    #if OTTER_TESTING
    configureTestEnvironment()
    #endif
    Services.shared.clean = NativeCleanService()
    Services.shared.uninstall = UninstallService()

    let v = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "?"
    OtterLog.shared.add("启动 Otter v\(v)")
}

func roundTo(_ value: Double, _ places: Int) -> Double {
    let scale = pow(10.0, Double(places))
    return (value * scale).rounded() / scale
}
