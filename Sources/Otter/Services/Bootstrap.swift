import Foundation

func bootstrapServices() {
    Services.shared.clean = NativeCleanService()
    let v = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "?"
    OtterLog.shared.add("启动 Otter v\(v)")
}
