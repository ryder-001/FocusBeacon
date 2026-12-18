import Cocoa
import Carbon

final class Overlay: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }

    init() {
        super.init(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        level = .screenSaver
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        isOpaque = false
        backgroundColor = .clear
        hasShadow = false
        ignoresMouseEvents = true
        hidesOnDeactivate = false
        isReleasedWhenClosed = false
        isExcludedFromWindowsMenu = true
        animationBehavior = .none
        setAccessibilityElement(false)
    }

    func place(_ frame: CGRect) {
        if self.frame != frame { setFrame(frame, display: true) }
        if !isVisible { orderFrontRegardless() }
    }
}

final class Beacon {
    static let palette: [(name: String, color: NSColor)] = [
        ("青蓝", NSColor(srgbRed: 0.02, green: 0.84, blue: 0.92, alpha: 1)),
        ("橙黄", NSColor(srgbRed: 1, green: 0.57, blue: 0.05, alpha: 1)),
        ("玫红", NSColor(srgbRed: 1, green: 0.22, blue: 0.48, alpha: 1)),
        ("绿色", NSColor(srgbRed: 0.2, green: 0.9, blue: 0.35, alpha: 1)),
        ("紫色", NSColor(srgbRed: 0.72, green: 0.4, blue: 1, alpha: 1)),
        ("红色", NSColor(srgbRed: 1, green: 0.22, blue: 0.18, alpha: 1)),
        ("亮蓝", NSColor(srgbRed: 0.2, green: 0.55, blue: 1, alpha: 1)),
        ("白色", NSColor(srgbRed: 1, green: 1, blue: 1, alpha: 1))
    ]
    static let colors = palette.map(\.color)
    private let edges = (0..<4).map { _ in Overlay() }
    private var last: CGRect?

    func display(_ screen: NSScreen?, style: Int, color: Int) {
        guard let frame = screen?.frame else {
            if last != nil { edges.forEach { $0.orderOut(nil) } }
            last = nil
            return
        }
        guard last != frame else { return }
        last = frame
        let line: CGFloat = style == 0 ? 4 : 7
        let strips = [
            CGRect(x: frame.minX, y: frame.maxY - line, width: frame.width, height: line),
            CGRect(x: frame.minX, y: frame.minY, width: frame.width, height: line),
            CGRect(x: frame.minX, y: frame.minY + line, width: line, height: frame.height - 2 * line),
            CGRect(x: frame.maxX - line, y: frame.minY + line, width: line, height: frame.height - 2 * line)
        ]
        for (index, strip) in strips.enumerated() where index == 0 || style == 0 {
            edges[index].backgroundColor = Self.colors[color]
            edges[index].place(strip)
        }
    }

    func reset() { display(nil, style: 0, color: 0) }
}

enum ToastDuration: Int, CaseIterable {
    case half = 500, one = 1000, oneAndHalf = 1500, two = 2000, three = 3000, five = 5000
    case untilTyping = 0

    static let standard = ToastDuration.one
    var seconds: TimeInterval { Double(rawValue) / 1000 }
    var title: String {
        if self == .untilTyping { return "持续到开始输入" }
        let value = rawValue.isMultiple(of: 1000) ? String(Int(seconds)) : String(seconds)
        return value + " 秒"
    }
}

final class Bubble {
    private let panel = Overlay()
    private let label = NSTextField(labelWithString: "")
    private var keyMonitor: Any?
    private var keyCount: UInt32 = 0
    var duration = ToastDuration.standard
    var previewDuration: TimeInterval {
        duration == .untilTyping ? ToastDuration.standard.seconds : duration.seconds
    }
    private var dismissal: Timer?
    private var previewing = false
    private var expired = false
    private var lastLabel: String?
    private var reader: Task<Void, Never>?
    private var generation = 0
    private let currentMode: () -> InputMode
    private var sourceID: String?
    private var inspectBar = false
    private var nextRead: TimeInterval = 0
    private var shortcutUntil: TimeInterval = 0
    private let shortcutGrace: TimeInterval = 0.35
    private let barInterval: TimeInterval = 0.8
    private let settleInterval: TimeInterval = 0.14
    private static let retryDelay: UInt64 = 85_000_000
    private var uptime: TimeInterval { ProcessInfo.processInfo.systemUptime }
    static let gaps = [2, 4, 8, 12]
    static let defaultGap = 4
    private var target: CGRect?
    private var status: String?
    var gap = defaultGap
    private var tracking: Timer?
    private let trackingInterval: TimeInterval = 0.06
    private static let navigationKeys: Set<Int> = [
        kVK_LeftArrow, kVK_RightArrow, kVK_UpArrow, kVK_DownArrow,
        kVK_Home, kVK_End, kVK_PageUp, kVK_PageDown
    ]

    static func startsEditing(_ code: UInt16, modifiers: NSEvent.ModifierFlags) -> Bool {
        let key = Int(code)
        if navigationKeys.contains(key) { return false }
        if modifiers.contains(.command) {
            return [kVK_ANSI_V, kVK_ANSI_X, kVK_ANSI_Z, kVK_Delete, kVK_ForwardDelete].contains(key)
        }
        if modifiers.contains(.control) || modifiers.contains(.function) { return false }
        return true
    }

    static var presses: UInt32 { CGEventSource.counterForEventType(.combinedSessionState, eventType: .keyDown) }

    init(currentMode: @escaping () -> InputMode = InputMode.current) {
        self.currentMode = currentMode
        panel.hasShadow = true
        panel.contentView?.wantsLayer = true
        panel.contentView?.layer?.cornerRadius = 12
        panel.contentView?.layer?.borderWidth = 1
        panel.contentView?.layer?.borderColor = NSColor.white.withAlphaComponent(0.25).cgColor
        label.alignment = .center
        label.textColor = .white
        panel.contentView?.addSubview(label)
    }

    func hide() {
        generation += 1
        status = nil
        sourceID = nil
        nextRead = 0
        shortcutUntil = 0
        target = nil
        reader?.cancel()
        reader = nil
        tracking?.invalidate()
        tracking = nil
        dismissal?.invalidate()
        dismissal = nil
        expired = false
        previewing = false
        lastLabel = nil
        if let keyMonitor { NSEvent.removeMonitor(keyMonitor) }
        keyMonitor = nil
        if panel.isVisible { panel.orderOut(nil) }
    }

    func show(at caret: CGRect, inspectBar: Bool, baseline: UInt32, preview: String? = nil,
              follow: (() -> CGRect?)? = nil) {
        hide()
        let stamp = generation
        guard baseline == Self.presses else { return }
        target = caret
        self.inspectBar = inspectBar
        keyCount = baseline
        keyMonitor = NSEvent.addGlobalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self, self.generation == stamp else { return }
            if Self.startsEditing(event.keyCode, modifiers: event.modifierFlags) {
                self.dismissForInput()
            } else {
                self.keyCount = Self.presses
            }
        }
        let mover = Timer(timeInterval: trackingInterval, repeats: true) { [weak self] _ in
            guard let self, self.generation == stamp else { return }
            // 输入法可能先消耗按键，系统计数仍可用于收起提示。
            guard self.keyCount == Self.presses else {
                if self.uptime >= self.shortcutUntil { self.dismissForInput() }
                return
            }
            guard let follow else { return }
            let next = follow()
            guard next != self.target else { return }
            self.target = next
            // 滚动时插入点可能暂时离开视口，焦点不变就继续跟踪。
            guard let next else { self.panel.orderOut(nil); return }
            if let status = self.status { self.render(status, next) }
        }
        tracking = mover
        RunLoop.main.add(mover, forMode: .common)
        if let preview {
            previewing = true
            render(preview, caret)
            return
        }
        refreshMode(force: true)
    }

    func dismissForInput() {
        if previewing { hide(); return }
        expired = true
        keyCount = Self.presses
        reader?.cancel()
        reader = nil
        dismissal?.invalidate()
        dismissal = nil
        panel.orderOut(nil)
    }

    func willUseShortcut() {
        // 系统可能截获切换快捷键，只留下按键计数和稍后到达的输入源通知。
        if sourceID != nil { shortcutUntil = uptime + shortcutGrace }
    }

    func refreshMode(force: Bool = false) {
        guard tracking != nil, !previewing, target != nil else { return }
        let mode = currentMode()
        let changed = sourceID != mode.id
        let presses = Self.presses
        if keyCount != presses {
            if !(changed && uptime < shortcutUntil && presses == keyCount &+ 1) {
                dismissForInput()
            }
            keyCount = presses
            shortcutUntil = 0
        }
        if changed {
            sourceID = mode.id
            lastLabel = nil
            reader?.cancel()
            reader = nil
            if mode.label == nil { apply(nil) }
        }
        guard let bar = mode.toolbar, inspectBar, CGPreflightScreenCaptureAccess() else {
            apply(mode.label)
            return
        }
        if force || changed { nextRead = 0 }
        guard reader == nil, uptime >= nextRead else { return }
        // 输入法可能先通知、后重绘状态条。触发后再核对一次，空闲时降低频率。
        if nextRead == 0 {
            nextRead = uptime + settleInterval
        } else {
            nextRead = uptime + barInterval
        }
        let stamp = generation
        reader = Task { @MainActor [weak self] in
            var text = await bar.read()
            if text == nil && !Task.isCancelled {
                try? await Task.sleep(nanoseconds: Self.retryDelay)
                if !Task.isCancelled { text = await bar.read() }
            }
            guard let self, !Task.isCancelled, stamp == generation else { return }
            reader = nil
            guard Self.presses == keyCount else { return }
            let current = currentMode()
            guard current.id == mode.id else { refreshMode(); return }
            apply(mode.confirmedLabel(reading: text, current: current))
        }
    }

    private func apply(_ text: String?) {
        guard status != text || (text != nil && lastLabel == nil) else { return }
        status = text
        guard let text, let target else { panel.orderOut(nil); return }
        render(text, target)
    }

    func preview(_ text: String, at caret: CGRect) {
        show(at: caret, inspectBar: false, baseline: Self.presses, preview: text)
    }

    private func startCountdown() {
        dismissal?.invalidate()
        let interval = previewing ? previewDuration : duration.seconds
        guard interval > 0 else { return }
        let stamp = generation
        let timer = Timer(timeInterval: interval, repeats: false) { [weak self] _ in
            guard let self, self.generation == stamp else { return }
            if self.previewing { self.hide(); return }
            // 输入框仍有焦点时继续识别模式变化，移动插入点不会让旧状态重弹。
            self.expired = true
            self.panel.orderOut(nil)
        }
        dismissal = timer
        RunLoop.main.add(timer, forMode: .common)
    }

    static func placement(caret: CGRect, size: CGSize, frame: CGRect, gap: CGFloat) -> CGRect {
        let x = min(max(frame.minX, caret.minX - size.width / 2), frame.maxX - size.width)
        let above = caret.maxY + gap
        let below = caret.minY - gap - size.height
        let y = above + size.height <= frame.maxY ? above : below
        let clampedY = min(max(y, frame.minY), frame.maxY - size.height)
        return CGRect(origin: CGPoint(x: x.rounded(), y: clampedY.rounded()), size: size)
    }

    private func render(_ text: String, _ caret: CGRect) {
        let newLabel = lastLabel != text
        guard !expired || newLabel else { return }
        status = text
        let top = CGPoint(x: caret.minX, y: caret.maxY)
        guard let screen = NSScreen.screens.first(where: { $0.frame.contains(top) }) else { hide(); return }
        let frame = screen.visibleFrame.insetBy(dx: 10, dy: 10)
        label.font = NSFont.systemFont(ofSize: 21, weight: .semibold)
        label.stringValue = text
        let width = min(frame.width, max(48, ceil(label.intrinsicContentSize.width) + 22))
        let height: CGFloat = 38
        let color: NSColor
        switch text {
        case "中": color = NSColor(srgbRed: 0.02, green: 0.44, blue: 0.39, alpha: 0.98)
        case "英": color = NSColor(srgbRed: 0.17, green: 0.32, blue: 0.78, alpha: 0.98)
        default: hide(); return
        }
        panel.contentView?.layer?.backgroundColor = color.cgColor
        let h = ceil(label.intrinsicContentSize.height)
        label.frame = CGRect(x: 0, y: floor((height - h) / 2), width: width, height: h)
        let size = CGSize(width: width, height: height)
        panel.place(Self.placement(caret: caret, size: size, frame: frame, gap: CGFloat(gap)))
        if newLabel {
            lastLabel = text
            expired = false
            startCountdown()
        }
    }

    var visible: Bool { panel.isVisible }
}
