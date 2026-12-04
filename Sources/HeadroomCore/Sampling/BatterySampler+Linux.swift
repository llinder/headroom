#if os(Linux)
import Foundation

public enum BatterySampler {
    /// The machine's battery from /sys/class/power_supply, or nil when it has none, which is every VM.
    public static func read() -> BatteryReading? {
        reading(powerSupply: URL(filePath: "/sys/class/power_supply", directoryHint: .isDirectory))
    }

    /// A peripheral's battery (a mouse or headset reports scope `Device`) and a UPS aren't the machine's, so only a
    /// system battery counts, as on macOS. With two system batteries the first by name is used.
    static func reading(powerSupply root: URL) -> BatteryReading? {
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: root.path) else { return nil }
        func value(_ supply: String, _ attribute: String) -> String? {
            (try? String(contentsOf: root.appending(path: supply).appending(path: attribute), encoding: .utf8))?
                .trimmingCharacters(in: .whitespacesAndNewlines)
        }
        var battery: (capacity: Int, status: String)?
        var externalPower = false
        for name in names.sorted() {
            switch value(name, "type") {
            case "Battery":
                guard battery == nil, value(name, "scope") != "Device", value(name, "present") != "0",
                    let capacity = value(name, "capacity").flatMap({ Int($0) })
                else { continue }
                battery = (capacity, value(name, "status") ?? "")
            case "UPS", nil:
                continue
            default:
                if value(name, "online") == "1" { externalPower = true }
            }
        }
        guard let battery else { return nil }
        // "Full" and "Not charging" mean the charger holds the level, which only happens on external power.
        let charging = battery.status == "Charging"
        return BatteryReading(
            percent: UInt8(min(max(battery.capacity, 0), 100)), charging: charging,
            onAC: externalPower || charging || battery.status == "Full" || battery.status == "Not charging")
    }
}
#endif
