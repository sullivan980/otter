import Foundation
import IOKit

/// 电池健康信息（按需读取，绝不进采样循环）。
struct BatteryInfo {
    var cycleCount: Int
    /// 最大容量百分比（相对设计容量）；拿不到时为 nil。
    var maxCapacityPercent: Double?
    /// 电池温度（摄氏度）；Apple silicon 上部分机型不暴露该键 → nil。
    var temperatureCelsius: Double?
    var isCharging: Bool
    var isPluggedIn: Bool
}

/// 最轻量电池读取：一次 IOKit `AppleSmartBattery` 查询，不常驻、不轮询。
///
/// 只在 HUD 打开或设置页出现时调用一次（见 BatteryMonitor.refresh）。台式机没有
/// AppleSmartBattery 服务 → 返回 nil，UI 优雅隐藏（不显示任何占位）。
enum BatteryService {
    /// 读一次电池信息；无电池返回 nil。
    static func read() -> BatteryInfo? {
        guard let props = smartBatteryProperties() else { return nil }
        let nested = props["BatteryData"] as? [String: Any] ?? [:]

        func intValue(_ keys: [String]) -> Int? {
            for key in keys {
                if let value = props[key] as? Int { return value }
                if let value = nested[key] as? Int { return value }
            }
            return nil
        }

        let cycleCount = intValue(["CycleCount"]) ?? 0
        let design = intValue(["DesignCapacity"]) ?? 0
        let nominal = intValue(["NominalChargeCapacity"])
        let rawMax = intValue(["AppleRawMaxCapacity"])
        let reportedMax = intValue(["MaxCapacity"])

        var percent: Double?
        // 优先「当前满充容量 / 设计容量」；老机型 MaxCapacity 本身就是 mAh，新机型可能是百分比。
        for candidate in [nominal, rawMax, reportedMax] {
            guard let value = candidate, value > 0, design > 0 else { continue }
            let ratio = Double(value) / Double(design)
            if ratio > 0, ratio <= 1.5 {
                percent = min(100, ratio * 100)
                break
            }
        }
        if percent == nil, let value = reportedMax, value > 0, value <= 100 {
            percent = Double(value)
        }

        var temperature: Double?
        if let raw = intValue(["Temperature"]), raw > 0 {
            // AppleSmartBattery 的 Temperature 单位是 1/100 ℃。
            let celsius = Double(raw) / 100
            if celsius > 0, celsius < 120 { temperature = celsius }
        }

        let charging: Bool
        if let value = props["IsCharging"] as? Bool {
            charging = value
        } else if let value = props["IsCharging"] as? Int {
            charging = value == 1
        } else {
            charging = (nested["IsCharging"] as? Int ?? 0) == 1
        }
        let pluggedIn: Bool
        if let value = props["ExternalConnected"] as? Bool {
            pluggedIn = value
        } else if let value = props["ExternalConnected"] as? Int {
            pluggedIn = value == 1
        } else {
            pluggedIn = charging
        }

        return BatteryInfo(cycleCount: cycleCount,
                           maxCapacityPercent: percent,
                           temperatureCelsius: temperature,
                           isCharging: charging,
                           isPluggedIn: pluggedIn)
    }

    private static func smartBatteryProperties() -> [String: Any]? {
        guard let matching = IOServiceMatching("AppleSmartBattery") else { return nil }
        let service = IOServiceGetMatchingService(kIOMainPortDefault, matching)
        guard service != 0 else { return nil }
        defer { IOObjectRelease(service) }

        var unmanaged: Unmanaged<CFMutableDictionary>?
        guard IORegistryEntryCreateCFProperties(service, &unmanaged, kCFAllocatorDefault, 0) == KERN_SUCCESS,
              let dictionary = unmanaged?.takeRetainedValue() as? [String: Any] else { return nil }
        return dictionary
    }

    /// 自测/验收：输出一次真实读取结果（只读）。
    static func selfTestJSON() -> String {
        let started = Date()
        let info = read()
        let duration = Int(Date().timeIntervalSince(started) * 1000)
        var dict: [String: Any] = [
            "mode": "battery",
            "present": info != nil,
            "duration_ms": duration,
        ]
        if let info = info {
            dict["cycleCount"] = info.cycleCount
            dict["maxCapacityPercent"] = info.maxCapacityPercent ?? -1
            dict["temperatureCelsius"] = info.temperatureCelsius ?? -1
            dict["temperatureAvailable"] = info.temperatureCelsius != nil
            dict["isCharging"] = info.isCharging
            dict["isPluggedIn"] = info.isPluggedIn
            let sane = info.cycleCount >= 0 && info.cycleCount < 100_000
                && (info.maxCapacityPercent == nil || (info.maxCapacityPercent! >= 0 && info.maxCapacityPercent! <= 100))
                && (info.temperatureCelsius == nil || (info.temperatureCelsius! > 0 && info.temperatureCelsius! < 120))
            dict["ok"] = sane
        } else {
            // 台式机 / 无电池：正常情况，视为通过（不显示任何电池 UI）。
            dict["ok"] = true
            dict["note"] = "no battery present"
        }
        guard let data = try? JSONSerialization.data(withJSONObject: dict, options: [.sortedKeys]),
              let text = String(data: data, encoding: .utf8) else {
            return "{\"mode\":\"battery\",\"ok\":false,\"error\":\"JSON 序列化失败\"}"
        }
        return text
    }
}

/// 电池信息持有者：只在 HUD 打开 / 设置页出现时 refresh 一次。
final class BatteryMonitor: ObservableObject {
    static let shared = BatteryMonitor()

    @Published private(set) var info: BatteryInfo?
    /// 已读取次数（验收用：确认「按需读取一次」而不是进采样循环）。
    @Published private(set) var readCount = 0

    private init() {}

    /// 页面出现时调用：读一次 IOKit（不是轮询，也没有定时器）。
    func refresh() {
        info = BatteryService.read()
        readCount += 1
    }
}