import Cocoa
import Carbon

enum Preference: String {
    case border, toast, toolbar, single, style, color, toastGap, toastDurationMS, batteryDisplay, menuDensity
}

@MainActor
final class Controller: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private let defaults = UserDefaults.standard
    private let beacon = Beacon()
    private let bubble = Bubble()
    private let menu = NSMenu()
    private let battery = BatteryMonitor()
    private let density = MenuBarDensity()
    private let updater = Updater()
    private var densityMessage = ""
    private var item: NSStatusItem!
    private var previous: Focus?
    private var pending: DispatchWorkItem?
    private var polling: Timer?
    private var mouse: Any?
    private var down: UInt32?
    private var menuOpen = false
    private var paused = false
    private let changes = FocusObserver()
    private let settleTime: TimeInterval = 0.05
    private let fallbackInterval: TimeInterval = 0.16
    private var permissions = ""
    private var shiftStart: UInt32?
    private var lastClick = 0.0
    private let workspace = NSWorkspace.shared

    private func enabled(_ key: Preference) -> Bool { defaults.bool(forKey: key.rawValue) }
    private func selection(_ key: Preference, count: Int) -> Int {
        let value = defaults.integer(forKey: key.rawValue)
        return (0..<count).contains(value) ? value : 0
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        defaults.register(defaults: ["border": true, "toast": true, "toolbar": true,
                                     Preference.batteryDisplay.rawValue: BatteryDisplay.percentage.rawValue])
        if MenuBarDensity.supported, defaults.object(forKey: Preference.menuDensity.rawValue) == nil {
            if density.apply(.compact) { defaults.set(MenuDensity.compact.rawValue, forKey: Preference.menuDensity.rawValue) }
        }
        let durationKey = Preference.toastDurationMS.rawValue
        defaults.register(defaults: [durationKey: ToastDuration.standard.rawValue])
        bubble.duration = ToastDuration(rawValue: defaults.integer(forKey: durationKey)) ?? .standard
        let gap = defaults.integer(forKey: Preference.toastGap.rawValue)
        if Bubble.gaps.contains(gap) { bubble.gap = gap }
        item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        item.button?.image = NSImage(systemSymbolName: "viewfinder", accessibilityDescription: "焦点灯")
        item.button?.toolTip = "焦点灯 · 屏幕焦点与输入提示"
        item.menu = menu
        menu.delegate = self
        battery.onChange = { [weak self] in self?.renderStatus() }
        battery.start()
        renderStatus()
        updater.onChange = { [weak self] in self?.renderStatus() }
        updater.start()
        rebuild()
        let center = workspace.notificationCenter
        center.addObserver(self, selector: #selector(activated), name: NSWorkspace.didActivateApplicationNotification, object: nil)
        center.addObserver(self, selector: #selector(refresh), name: NSWorkspace.activeSpaceDidChangeNotification, object: nil)
        center.addObserver(self, selector: #selector(refresh), name: NSWorkspace.screensDidWakeNotification, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(refresh), name: NSApplication.didChangeScreenParametersNotification, object: nil)
        DistributedNotificationCenter.default().addObserver(self, selector: #selector(sourceChanged),
            name: Notification.Name(kTISNotifySelectedKeyboardInputSourceChanged as String), object: nil)
        changes.onChange = { [weak self] in self?.focusChanged() }
        mouse = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .leftMouseUp, .flagsChanged]) { [weak self] event in
            if event.type == .flagsChanged { self?.modifier(event) }
            else { self?.click(event) }
        }
        let timer = Timer(timeInterval: fallbackInterval, repeats: true) { [weak self] _ in MainActor.assumeIsolated { self?.update() } }
        timer.tolerance = 0.025
        polling = timer
        RunLoop.main.add(timer, forMode: .common)
        update()
        let noticeKey = "accessibilityNoticeVersion"
        if enabled(.toast), !AXIsProcessTrusted(), defaults.string(forKey: noticeKey) != updater.currentVersion {
            defaults.set(updater.currentVersion, forKey: noticeKey)
            DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self] in
                guard let self, !AXIsProcessTrusted() else { return }
                let alert = NSAlert()
                alert.messageText = "中英文提示需要辅助功能权限"
                alert.informativeText = "当前进程无法定位输入框。更新本地签名应用后可能需要重新授权；如果系统开关已经打开，请先关闭再重新打开焦点灯的开关。"
                alert.addButton(withTitle: "打开辅助功能设置")
                alert.addButton(withTitle: "稍后")
                if alert.runModal() == .alertFirstButtonReturn { self.access() }
            }
        }
    }

    private func modifier(_ event: NSEvent) {
        guard event.modifierFlags.intersection([.command, .option, .control]).isEmpty else {
            bubble.willUseShortcut()
            shiftStart = nil
            return
        }
        if event.modifierFlags.contains(.shift) {
            shiftStart = Bubble.presses
            return
        }
        defer { shiftStart = nil }
        guard let shiftStart, shiftStart == Bubble.presses, previous?.editor != nil,
              down == nil, pending == nil, !paused, !menuOpen else { return }
        bubble.refreshMode(force: true)
    }

    private func focusChanged() {
        guard !paused, !menuOpen, down == nil, pending == nil else { return }
        let baseline = Bubble.presses
        DispatchQueue.main.asyncAfter(deadline: .now() + settleTime) { [weak self] in self?.update(baseline: baseline) }
    }

    private func click(_ event: NSEvent) {
        guard !paused, !menuOpen else { return }
        if event.type == .leftMouseDown {
            down = Bubble.presses
            pending?.cancel()
            pending = nil
            return
        }
        lastClick = ProcessInfo.processInfo.systemUptime
        let count = down ?? Bubble.presses
        down = nil
        schedule(click: event.cgEvent?.location, baseline: count)
    }

    @objc private func activated() {
        bubble.hide()
        if down == nil && ProcessInfo.processInfo.systemUptime - lastClick > 0.18 {
            schedule(baseline: Bubble.presses)
        }
    }

    @objc private func sourceChanged() {
        guard enabled(.toast), !menuOpen, !paused else { return }
        bubble.refreshMode(force: true)
    }

    private func schedule(click: CGPoint? = nil, baseline: UInt32) {
        pending?.cancel()
        let job = DispatchWorkItem { [weak self] in
            self?.pending = nil
            self?.update(click: click, forced: true, baseline: baseline)
        }
        pending = job
        DispatchQueue.main.asyncAfter(deadline: .now() + settleTime, execute: job)
    }

    @objc private func refresh() {
        beacon.reset()
        bubble.hide()
        previous = nil
        update(silent: true)
    }

    private func update(click: CGPoint? = nil, forced: Bool = false, baseline: UInt32? = nil, silent: Bool = false) {
        guard !paused, !menuOpen, let app = workspace.frontmostApplication else { return }
        if NSEvent.pressedMouseButtons & 1 == 0 { down = nil }
        let screens = NSScreen.screens
        let draw = enabled(.border) && (screens.count > 1 || enabled(.single))
        let trusted = AXIsProcessTrusted()
        let hint = enabled(.toast) && trusted
        changes.follow(hint ? app.processIdentifier : nil)
        reportPermissions(trusted)
        guard draw || hint else { beacon.reset(); return }
        let count = baseline ?? Bubble.presses
        let focus = Focus.current(app, inspectEditor: hint)
        let screen = draw ? focus.screen(screens) : nil
        beacon.display(screen, style: selection(.style, count: 2), color: selection(.color, count: Beacon.colors.count))
        let changed = previous?.pid != focus.pid || previous?.editor != focus.editor
        previous = focus
        let clickedEditor = click.map(focus.acceptsClick)
        if changed || !hint {
            bubble.hide()
        } else if down == nil, clickedEditor != true {
            // 点输入法状态条时，编辑器仍有焦点，沿用这一轮提示。
            bubble.refreshMode(force: click != nil)
        }
        guard hint, !silent, pending == nil, down == nil, forced || changed,
              changed || clickedEditor != false,
              let caret = focus.anchor(),
              count == Bubble.presses,
              workspace.frontmostApplication?.processIdentifier == focus.pid else { return }
        bubble.show(at: caret, inspectBar: enabled(.toolbar), baseline: count) { [weak self] in
            guard let self, self.workspace.frontmostApplication?.processIdentifier == focus.pid,
                  self.previous?.editor == focus.editor else { return nil }
            return self.previous?.anchor()
        }
    }

    private func reportPermissions(_ trusted: Bool) {
        let capture = CGPreflightScreenCaptureAccess()
        let status = "辅助功能" + (trusted ? "已开启" : "未开启，中英文提示不可用") + " · 状态条识别" +
            (enabled(.toolbar) ? (capture ? "已就绪" : "未授权") : "已关闭")
        guard permissions != status else { return }
        permissions = status
        renderStatus()
        if CommandLine.arguments.contains("--permissions") {
            print(status)
            fflush(stdout)
        }
    }

    private func renderStatus() {
        guard let button = item?.button else { return }
        let display = BatteryDisplay(rawValue: defaults.integer(forKey: Preference.batteryDisplay.rawValue)) ?? .percentage
        let text = battery.state?.text(for: display)
        button.title = text ?? ""
        button.image = text == nil ? NSImage(systemSymbolName: "viewfinder", accessibilityDescription: "焦点灯") : nil
        button.font = BatteryTypography.numberFont
        if let text, let state = battery.state {
            let low = state.percent <= BatteryState.lowThreshold && !state.pluggedIn
            button.attributedTitle = BatteryTypography.title(text, low: low)
        }
        button.toolTip = (["焦点灯", battery.state?.detail, permissions.isEmpty ? nil : permissions, updater.prepared.map { "新版 " + $0.release.version + " 已下载" }].compactMap { $0 }).joined(separator: " · ")
        button.setAccessibilityLabel(button.toolTip)
    }

    @objc private func setBatteryDisplay(_ sender: NSMenuItem) {
        guard BatteryDisplay(rawValue: sender.tag) != nil else { return }
        defaults.set(sender.tag, forKey: Preference.batteryDisplay.rawValue)
        renderStatus()
    }

    @objc private func setDensity(_ sender: NSMenuItem) {
        guard MenuBarDensity.supported, let value = MenuDensity(rawValue: sender.tag) else { return }
        if density.apply(value) {
            defaults.set(value.rawValue, forKey: Preference.menuDensity.rawValue)
            densityMessage = "间距已保存，现有应用重新启动后完整生效"
        } else { densityMessage = "间距写入失败，原值备份仍保留" }
    }

    @objc private func restoreDensity() {
        guard MenuBarDensity.supported else { return }
        if density.restore() {
            defaults.set(-1, forKey: Preference.menuDensity.rawValue)
            densityMessage = "已恢复修改前间距，应用重新启动后完整生效"
        } else { densityMessage = "没有可恢复的备份，或系统拒绝写入" }
    }

    @objc private func batterySettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.ControlCenter-Settings.extension") { workspace.open(url) }
    }

    private func row(_ title: String, _ action: Selector? = nil, checked: Bool = false, key: String = "") -> NSMenuItem {
        let entry = NSMenuItem(title: title, action: action, keyEquivalent: key)
        entry.target = self
        entry.state = checked ? .on : .off
        menu.addItem(entry)
        return entry
    }

    private func toggle(_ title: String, _ key: Preference) {
        let entry = row(title, #selector(change(_:)), checked: enabled(key))
        entry.representedObject = key.rawValue
    }

    private func rebuild() {
        menu.removeAllItems()
        let screen = previous?.screen(NSScreen.screens)?.localizedName ?? "未检测到焦点窗口"
        _ = row("焦点灯   ·   " + (paused ? "已暂停" : screen))
        if enabled(.toast), !AXIsProcessTrusted() {
            _ = row("⚠ 中英文提示不可用：请开启辅助功能", #selector(access))
        }
        if let notice = updater.installationNotice { _ = row(notice) }
        if let state = battery.state { _ = row(state.detail) }
        let batteryMenu = NSMenu()
        for value in BatteryDisplay.allCases {
            let option = NSMenuItem(title: value.title, action: #selector(setBatteryDisplay(_:)), keyEquivalent: "")
            option.target = self
            option.tag = value.rawValue
            option.state = defaults.integer(forKey: Preference.batteryDisplay.rawValue) == value.rawValue ? .on : .off
            batteryMenu.addItem(option)
        }
        row("菜单栏显示").submenu = batteryMenu
        _ = row("系统菜单栏与电池设置…", #selector(batterySettings))
        let densityMenu = NSMenu()
        densityMenu.autoenablesItems = false
        for value in MenuDensity.allCases {
            let option = NSMenuItem(title: value.title, action: #selector(setDensity(_:)), keyEquivalent: "")
            option.target = self
            option.tag = value.rawValue
            option.isEnabled = MenuBarDensity.supported
            option.state = defaults.integer(forKey: Preference.menuDensity.rawValue) == value.rawValue ? .on : .off
            densityMenu.addItem(option)
        }
        let restore = NSMenuItem(title: "恢复修改前的间距", action: #selector(restoreDensity), keyEquivalent: "")
        restore.target = self
        restore.isEnabled = MenuBarDensity.supported
        densityMenu.addItem(restore)
        row("菜单栏紧凑度").submenu = densityMenu
        if !densityMessage.isEmpty { _ = row(densityMessage) }
        if !MenuBarDensity.supported { _ = row("当前系统不支持全局间距调整") }
        menu.addItem(.separator())
        _ = row(paused ? "继续运行" : "暂停全部提示", #selector(pause))
        menu.addItem(.separator())
        toggle("高亮键盘焦点所在屏幕", .border)
        toggle("单屏时也高亮", .single)
        _ = row("切换样式   ·   " + (selection(.style, count: 2) == 0 ? "四周细框" : "顶部亮条"), #selector(style))
        let colors = NSMenu()
        let selectedColor = selection(.color, count: Beacon.palette.count)
        for (index, color) in Beacon.palette.enumerated() {
            let option = NSMenuItem(title: color.name, action: #selector(setColor(_:)), keyEquivalent: "")
            option.target = self
            option.tag = index
            option.state = index == selectedColor ? .on : .off
            colors.addItem(option)
        }
        row("边框颜色   ·   " + Beacon.palette[selectedColor].name).submenu = colors
        menu.addItem(.separator())
        toggle("聚焦时显示中英文，输入时隐藏", .toast)
        let durations = NSMenu()
        for duration in ToastDuration.allCases {
            let title = duration.title + (duration == .standard ? "（默认）" : "")
            let option = NSMenuItem(title: title, action: #selector(setDuration(_:)), keyEquivalent: "")
            option.target = self
            option.tag = duration.rawValue
            option.state = duration == bubble.duration ? .on : .off
            durations.addItem(option)
        }
        row("提示显示时长   ·   \(bubble.duration.title)").submenu = durations
        let spacing = NSMenu()
        for gap in Bubble.gaps {
            let option = NSMenuItem(title: "距光标 \(gap) 点", action: #selector(setGap(_:)), keyEquivalent: "")
            option.target = self
            option.tag = gap
            option.state = gap == bubble.gap ? .on : .off
            spacing.addItem(option)
        }
        row("提示与光标间距   ·   \(bubble.gap) 点").submenu = spacing
        toggle("识别百度和搜狗状态条", .toolbar)
        _ = row("预览中英文提示", #selector(preview))
        if !AXIsProcessTrusted() {
            _ = row("开启辅助功能…（定位输入框）", #selector(access))
        }
        if enabled(.toolbar) && !CGPreflightScreenCaptureAccess() {
            _ = row("允许屏幕录制…（读取输入法状态条）", #selector(capture))
        }
        menu.addItem(.separator())
        _ = row("版本 " + updater.currentVersion)
        _ = row(updater.message)
        _ = row("自动检查并下载更新", #selector(toggleUpdates), checked: defaults.bool(forKey: Updater.automaticKey))
        _ = row("检查更新…", updater.isBusy ? nil : #selector(checkUpdates))
        if updater.isBusy { _ = row("取消更新操作", #selector(cancelUpdate)) }
        if let prepared = updater.prepared {
            _ = row("安装 " + prepared.release.version + " 并重启…", updater.isBusy ? nil : #selector(installUpdate))
            _ = row("查看发行说明", #selector(releaseNotes))
        }
        menu.addItem(.separator())
        _ = row("退出焦点灯", #selector(quit), key: "q")
    }

    func menuNeedsUpdate(_ menu: NSMenu) { rebuild() }

    func menuWillOpen(_ menu: NSMenu) {
        menuOpen = true
        bubble.hide()
    }

    func menuDidClose(_ menu: NSMenu) { menuOpen = false }

    @objc private func change(_ sender: NSMenuItem) {
        guard let key = sender.representedObject as? String else { return }
        defaults.set(!defaults.bool(forKey: key), forKey: key)
        refresh()
    }

    @objc private func checkUpdates() { updater.check() }
    @objc private func cancelUpdate() { updater.cancel() }
    @objc private func installUpdate() { updater.install() }
    @objc private func toggleUpdates() { updater.setAutomatic(!defaults.bool(forKey: Updater.automaticKey)) }
    @objc private func releaseNotes() { workspace.open(updater.prepared?.release.releasePage ?? UpdateConfig.releases) }

    @objc private func pause() { paused.toggle(); refresh() }
    @objc private func style() { cycle(.style, count: 2) }
    @objc private func setColor(_ sender: NSMenuItem) {
        guard Beacon.palette.indices.contains(sender.tag) else { return }
        defaults.set(sender.tag, forKey: Preference.color.rawValue)
        refresh()
    }
    private func cycle(_ key: Preference, count: Int) {
        defaults.set((selection(key, count: count) + 1) % count, forKey: key.rawValue)
        refresh()
    }
    @objc private func quit() { NSApp.terminate(nil) }
    @objc private func access() {
        let key = kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String
        _ = AXIsProcessTrustedWithOptions([key: true] as CFDictionary)
    }
    @objc private func capture() {
        if !CGRequestScreenCaptureAccess(),
           let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture") {
            workspace.open(url)
        }
    }
    @objc private func setDuration(_ sender: NSMenuItem) {
        guard let duration = ToastDuration(rawValue: sender.tag) else { return }
        bubble.duration = duration
        defaults.set(duration.rawValue, forKey: Preference.toastDurationMS.rawValue)
    }

    @objc private func setGap(_ sender: NSMenuItem) {
        guard Bubble.gaps.contains(sender.tag) else { return }
        bubble.gap = sender.tag
        defaults.set(sender.tag, forKey: Preference.toastGap.rawValue)
    }

    @objc private func preview() {
        let screens = NSScreen.screens
        guard let frame = (previous?.screen(screens) ?? screens.first)?.visibleFrame else { return }
        let center = CGPoint(x: frame.midX, y: frame.midY)
        let caret = previous?.anchor() ?? CGRect(origin: center, size: .zero)
        let start = Bubble.presses
        let click = lastClick
        let foreground = workspace.frontmostApplication?.processIdentifier
        let previewStep = bubble.previewDuration + 0.1
        for (index, text) in ["中", "英"].enumerated() {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.15 + previewStep * Double(index)) { [weak self] in
                guard let self, !self.menuOpen, !self.paused, start == Bubble.presses, click == self.lastClick,
                      foreground == self.workspace.frontmostApplication?.processIdentifier else { return }
                self.bubble.preview(text, at: caret)
            }
        }
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        menu.popUp(positioning: nil, at: NSEvent.mouseLocation, in: nil)
        return false
    }

}

MainActor.assumeIsolated {
    let app = NSApplication.shared
    let controller = Controller()
    app.setActivationPolicy(.accessory)
    app.delegate = controller
    app.run()
}
