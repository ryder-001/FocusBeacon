import Cocoa
import IOKit.ps

@main struct StatusTests {
    static func main() {
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        app.finishLaunching()
        let chargingTitle = BatteryTypography.title("83•", low: false)
        let dot = chargingTitle.attribute(.attachment, at: 2, effectiveRange: nil) as? NSTextAttachment
        precondition(dot?.bounds.size == NSSize(width: 8, height: 5))
        precondition((chargingTitle.attribute(.font, at: 1, effectiveRange: nil) as? NSFont)?.pointSize == 13)
        precondition(chargingTitle.string.hasPrefix("83"))
        var sample: [String: Any] = [
            kIOPSTypeKey: kIOPSInternalBatteryType, kIOPSIsPresentKey: true,
            kIOPSCurrentCapacityKey: 83, kIOPSMaxCapacityKey: 100,
            kIOPSIsChargingKey: true, kIOPSPowerSourceStateKey: kIOPSACPowerValue
        ]
        let state = BatteryState(description: sample)!
        precondition(state.percent == 83 && state.charging && state.pluggedIn)
        precondition(state.text(for: .percentage) == "83")
        precondition(state.text(for: .charging) == "83•")
        precondition(state.text(for: .icon) == nil)
        sample[kIOPSIsChargingKey] = false
        precondition(BatteryState(description: sample)?.text(for: .charging) == "83")
        sample[kIOPSCurrentCapacityKey] = 42
        sample[kIOPSMaxCapacityKey] = 50
        precondition(BatteryState(description: sample)?.percent == 84)
        sample[kIOPSMaxCapacityKey] = 0
        precondition(BatteryState(description: sample) == nil)
        sample[kIOPSMaxCapacityKey] = 10
        precondition(BatteryState(description: sample) == nil)
        precondition(BatteryState(description: [:]) == nil)
        sample[kIOPSCurrentCapacityKey] = 0
        sample[kIOPSMaxCapacityKey] = 100
        precondition(BatteryState(description: sample)?.text(for: .percentage) == "0")
        sample[kIOPSIsPresentKey] = false
        precondition(BatteryState(description: sample) == nil)

        let suite = "local.yjl.FocusBeacon.tests." + UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        let domain = suite as CFString
        let density = MenuBarDensity(defaults: defaults, domain: domain)
        func read(_ key: String) -> Int? {
            CFPreferencesCopyValue(key as CFString, domain, kCFPreferencesCurrentUser, kCFPreferencesCurrentHost) as? Int
        }
        precondition(density.apply(.compact))
        precondition(MenuBarDensity.keys.map(read) == [8, 6])
        precondition(density.apply(.dense))
        precondition(MenuBarDensity.keys.map(read) == [4, 4])
        precondition(density.restore())
        precondition(MenuBarDensity.keys.map(read) == [nil, nil])
        defaults.removePersistentDomain(forName: suite)
        for (key, value) in zip(MenuBarDensity.keys, [17, 13]) {
            CFPreferencesSetValue(key as CFString, NSNumber(value: value), domain,
                                  kCFPreferencesCurrentUser, kCFPreferencesCurrentHost)
        }
        precondition(CFPreferencesSynchronize(domain, kCFPreferencesCurrentUser, kCFPreferencesCurrentHost))
        let customized = MenuBarDensity(defaults: defaults, domain: domain)
        precondition(customized.apply(.compact))
        precondition(customized.apply(.standard))
        precondition(MenuBarDensity.keys.map(read) == [nil, nil])
        precondition(customized.restore())
        precondition(MenuBarDensity.keys.map(read) == [17, 13])
        for key in MenuBarDensity.keys {
            CFPreferencesSetValue(key as CFString, nil, domain, kCFPreferencesCurrentUser, kCFPreferencesCurrentHost)
        }
        precondition(CFPreferencesSynchronize(domain, kCFPreferencesCurrentUser, kCFPreferencesCurrentHost))
        defaults.removePersistentDomain(forName: suite)
        let monitor = BatteryMonitor()
        monitor.start()
        print("通过：电量换算、充电标记、无电池与无效数据、独立域间距写入、缺省值恢复、自定义原值恢复。实际电量", monitor.state?.detail ?? "无电池")
    }
}
