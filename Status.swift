import Cocoa
import IOKit.ps

enum BatteryDisplay: Int, CaseIterable {
    case icon, percentage, charging
    var title: String {
        switch self {
        case .icon: return "取景框图标"
        case .percentage: return "纯数字电量"
        case .charging: return "电量与充电标记"
        }
    }
}

enum BatteryTypography {
    static let marker = "•"
    static let numberSize: CGFloat = 13
    static let markerDiameter: CGFloat = 5
    static let markerBaseline: CGFloat = 2
    static let markerSpacing: CGFloat = 3
    static var numberFont: NSFont { .monospacedDigitSystemFont(ofSize: numberSize, weight: .regular) }

    static func title(_ text: String, low: Bool) -> NSAttributedString {
        let title = NSMutableAttributedString(string: text, attributes: [
            .font: numberFont, .foregroundColor: low ? NSColor.systemRed : NSColor.labelColor
        ])
        if text.hasSuffix(marker) {
            let size = NSSize(width: markerDiameter + markerSpacing, height: markerDiameter)
            let image = NSImage(size: size, flipped: false) { _ in
                NSColor.systemGreen.setFill()
                NSBezierPath(ovalIn: NSRect(x: markerSpacing, y: 0, width: markerDiameter, height: markerDiameter)).fill()
                return true
            }
            let attachment = NSTextAttachment()
            attachment.image = image
            attachment.bounds = NSRect(x: 0, y: markerBaseline, width: size.width, height: size.height)
            title.replaceCharacters(in: NSRange(location: (text as NSString).length - (marker as NSString).length, length: (marker as NSString).length),
                                    with: NSAttributedString(attachment: attachment))
        }
        return title
    }
}

struct BatteryState: Equatable {
    let percent: Int
    let charging: Bool
    let pluggedIn: Bool
    static let lowThreshold = 20

    init?(description: [String: Any]) {
        guard description[kIOPSTypeKey] as? String == kIOPSInternalBatteryType,
              description[kIOPSIsPresentKey] as? Bool != false,
              let current = description[kIOPSCurrentCapacityKey] as? Int,
              let maximum = description[kIOPSMaxCapacityKey] as? Int,
              maximum > 0, current >= 0, current <= maximum else { return nil }
        percent = Int((Double(current) / Double(maximum) * 100).rounded())
        charging = description[kIOPSIsChargingKey] as? Bool ?? false
        pluggedIn = description[kIOPSPowerSourceStateKey] as? String == kIOPSACPowerValue
    }

    var detail: String {
        let state = charging ? "正在充电" : pluggedIn ? "已连接电源" : "使用电池"
        return "电量 \(percent)% · " + state
    }

    func text(for display: BatteryDisplay) -> String? {
        switch display {
        case .icon: return nil
        case .percentage: return String(percent)
        case .charging: return String(percent) + (charging ? BatteryTypography.marker : "")
        }
    }
}

final class BatteryMonitor {
    private var source: CFRunLoopSource?
    private(set) var state: BatteryState?
    var onChange: (() -> Void)?

    func start() {
        guard source == nil else { return }
        source = IOPSNotificationCreateRunLoopSource({ context in
            guard let context else { return }
            Unmanaged<BatteryMonitor>.fromOpaque(context).takeUnretainedValue().refresh()
        }, Unmanaged.passUnretained(self).toOpaque())?.takeRetainedValue()
        if let source { CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes) }
        refresh()
    }

    private func refresh() {
        var next: BatteryState?
        if let info = IOPSCopyPowerSourcesInfo()?.takeRetainedValue(),
           let sources = IOPSCopyPowerSourcesList(info)?.takeRetainedValue() as? [CFTypeRef] {
            next = sources.compactMap { item in
                guard let value = IOPSGetPowerSourceDescription(info, item)?.takeUnretainedValue() as? [String: Any] else { return nil }
                return BatteryState(description: value)
            }.first
        }
        guard state != next else { return }
        state = next
        onChange?()
    }

    deinit {
        if let source { CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes) }
    }
}

enum MenuDensity: Int, CaseIterable {
    case standard, compact, dense
    var title: String {
        switch self {
        case .standard: return "系统默认"
        case .compact: return "紧凑"
        case .dense: return "更紧凑"
        }
    }
    var values: [Int?] {
        switch self {
        case .standard: return [nil, nil]
        case .compact: return [8, 6]
        case .dense: return [4, 4]
        }
    }
}

final class MenuBarDensity {
    static let keys = ["NSStatusItemSpacing", "NSStatusItemSelectionPadding"]
    private static let backupKey = "originalMenuBarSpacing"
    private let defaults: UserDefaults
    private let domain: CFString
    static var supported: Bool { ProcessInfo.processInfo.operatingSystemVersion.majorVersion < 27 }

    init(defaults: UserDefaults = .standard, domain: CFString = kCFPreferencesAnyApplication) {
        self.defaults = defaults
        self.domain = domain
    }

    private func read(_ key: String) -> CFPropertyList? {
        CFPreferencesCopyValue(key as CFString, domain, kCFPreferencesCurrentUser, kCFPreferencesCurrentHost)
    }

    func apply(_ density: MenuDensity) -> Bool {
        if defaults.dictionary(forKey: Self.backupKey) == nil {
            var backup: [String: Any] = [:]
            for key in Self.keys {
                if let value = read(key) { backup[key] = ["present": true, "value": value] }
                else { backup[key] = ["present": false] }
            }
            defaults.set(backup, forKey: Self.backupKey)
            guard defaults.synchronize() else { return false }
        }
        for (key, value) in zip(Self.keys, density.values) {
            CFPreferencesSetValue(key as CFString, value.map { NSNumber(value: $0) },
                                  domain, kCFPreferencesCurrentUser, kCFPreferencesCurrentHost)
        }
        return CFPreferencesSynchronize(domain, kCFPreferencesCurrentUser, kCFPreferencesCurrentHost)
    }

    func restore() -> Bool {
        guard let backup = defaults.dictionary(forKey: Self.backupKey) else { return false }
        for key in Self.keys {
            let entry = backup[key] as? [String: Any]
            let value = entry?["present"] as? Bool == true ? entry?["value"] : nil
            CFPreferencesSetValue(key as CFString, value as CFPropertyList?,
                                  domain, kCFPreferencesCurrentUser, kCFPreferencesCurrentHost)
        }
        return CFPreferencesSynchronize(domain, kCFPreferencesCurrentUser, kCFPreferencesCurrentHost)
    }
}
