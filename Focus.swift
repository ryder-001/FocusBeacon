import Cocoa

extension AXUIElement {
    func get(_ key: String) -> CFTypeRef? {
        var result: CFTypeRef?
        guard AXUIElementCopyAttributeValue(self, key as CFString, &result) == .success else { return nil }
        return result
    }

    func element(_ key: String) -> AXUIElement? {
        guard let object = get(key), CFGetTypeID(object) == AXUIElementGetTypeID() else { return nil }
        return (object as! AXUIElement)
    }

    private func value<T>(_ key: String, type: AXValueType, initial: T) -> T? {
        guard let object = get(key), CFGetTypeID(object) == AXValueGetTypeID() else { return nil }
        var result = initial
        let success = withUnsafeMutablePointer(to: &result) { AXValueGetValue(object as! AXValue, type, $0) }
        return success ? result : nil
    }

    var box: CGRect? {
        guard let origin = value(kAXPositionAttribute, type: .cgPoint, initial: CGPoint.zero),
              let size = value(kAXSizeAttribute, type: .cgSize, initial: CGSize.zero),
              size.width > 0, size.height > 0 else { return nil }
        return CGRect(origin: origin, size: size)
    }

    var isEditor: Bool {
        guard let role = get(kAXRoleAttribute) as? String,
              get(kAXSubroleAttribute) as? String != kAXSecureTextFieldSubrole,
              get(kAXEnabledAttribute) as? Bool != false else { return false }
        if [kAXTextFieldRole, kAXTextAreaRole, kAXComboBoxRole].contains(role) { return true }
        return get("AXEditable") as? Bool == true
    }

    private func textBounds(_ attribute: String, _ parameter: CFTypeRef, allowEmpty: Bool = false) -> CGRect? {
        var object: CFTypeRef?
        let error = AXUIElementCopyParameterizedAttributeValue(self, attribute as CFString, parameter, &object)
        var rect = CGRect.zero
        guard error == .success, let object, CFGetTypeID(object) == AXValueGetTypeID(),
              AXValueGetValue(object as! AXValue, .cgRect, &rect),
              (rect.height > 0 || (allowEmpty && rect.size == .zero)), rect.height < 150, rect.minX.isFinite, rect.minY.isFinite else { return nil }
        return rect
    }

    private func glyph(at index: Int, length: Int = 1) -> CGRect? {
        guard index >= 0 else { return nil }
        var range = CFRange(location: index, length: length)
        guard let parameter = AXValueCreate(.cfRange, &range) else { return nil }
        return textBounds(kAXBoundsForRangeParameterizedAttribute, parameter, allowEmpty: length == 0)
    }

    private func startOfLine(_ line: Int) -> Int? {
        guard line >= 0 else { return nil }
        var object: CFTypeRef?
        let result = AXUIElementCopyParameterizedAttributeValue(self, kAXRangeForLineParameterizedAttribute as CFString,
                                                                NSNumber(value: line), &object)
        var range = CFRange()
        guard result == .success, let object, CFGetTypeID(object) == AXValueGetTypeID(),
              AXValueGetValue(object as! AXValue, .cfRange, &range), range.location >= 0 else { return nil }
        return range.location
    }

    private func endOfFile(_ index: Int) -> CGRect? {
        guard index > 0, get(kAXNumberOfCharactersAttribute) as? Int == index,
              let last = glyph(at: index - 1) else { return nil }
        guard let line = get(kAXInsertionPointLineNumberAttribute) as? Int,
              startOfLine(line) == index, let first = glyph(at: 0) else {
            return last.offsetBy(dx: last.width, dy: 0)
        }
        var step = last.height
        if let start = startOfLine(line - 1), start > 0, let previous = glyph(at: start - 1) {
            let delta = last.minY - previous.minY
            if delta >= last.height && delta <= last.height * 2 { step = delta }
        }
        return CGRect(x: first.minX, y: last.minY + step, width: 0, height: last.height)
    }

    func javaCaret(in field: CGRect) -> CGRect? {
        guard let selection = value(kAXSelectedTextRangeAttribute, type: .cfRange,
                                    initial: CFRange(location: 0, length: 0)), selection.location >= 0 else { return nil }
        // JBR 的零长度范围可能合并前后字符，尤其在换行处。取下一字符的左边缘。
        guard let current = glyph(at: selection.location) ?? endOfFile(selection.location) else { return nil }
        let origin = glyph(at: 0, length: 0)
        let offset = Focus.javaOffset(origin: origin, screenHeights: NSScreen.screens.map(\.frame.height))
        let corrected = current.offsetBy(dx: 0, dy: offset)
        guard field.insetBy(dx: -6, dy: -6).contains(CGPoint(x: corrected.minX, y: corrected.midY)) else { return nil }
        return CGRect(x: corrected.minX, y: corrected.minY, width: 0, height: corrected.height)
    }

    var caret: CGRect? {
        if var range = value(kAXSelectedTextRangeAttribute, type: .cfRange,
                             initial: CFRange(location: 0, length: 0)), range.location >= 0 {
            range.length = 0
            if let parameter = AXValueCreate(.cfRange, &range),
               let bounds = textBounds(kAXBoundsForRangeParameterizedAttribute, parameter) {
                return bounds
            }
        }
        // 部分网页编辑器的普通选区返回零矩形，文本标记仍可给出插入点或所在行。
        guard let marker = get("AXSelectedTextMarkerRange") else { return nil }
        return textBounds("AXBoundsForTextMarkerRange", marker)
    }
}

struct Focus {
    let pid: pid_t
    let window: CGRect?
    let editor: AXUIElement?
    let javaScroll: AXUIElement?

    // JBR 17 在不同高度的双屏上可能把屏高差带入文本坐标，空范围矩形保留了这项偏移。
    static func javaOffset(origin: CGRect?, screenHeights: [CGFloat]) -> CGFloat {
        guard let origin, origin.size == .zero, let primary = screenHeights.first else { return 0 }
        let difference = -origin.minY
        guard screenHeights.contains(where: { abs($0 - primary - difference) < 0.5 }) else { return 0 }
        return difference
    }

    private static func javaScrollArea(_ field: AXUIElement?, app: NSRunningApplication) -> AXUIElement? {
        let id = app.bundleIdentifier ?? ""
        guard id.hasPrefix("com.google.android.studio") || id.hasPrefix("com.jetbrains."),
              let field, field.get(kAXRoleAttribute) as? String == kAXTextAreaRole,
              let parent = field.element(kAXParentAttribute),
              parent.get(kAXRoleAttribute) as? String == kAXScrollAreaRole else { return nil }
        return parent
    }

    static func current(_ app: NSRunningApplication, inspectEditor: Bool) -> Focus {
        let pid = app.processIdentifier
        if AXIsProcessTrusted() {
            let root = AXUIElementCreateApplication(pid)
            AXUIElementSetMessagingTimeout(root, 0.065)
            let window = root.element(kAXFocusedWindowAttribute)?.box
            let field = inspectEditor ? root.element(kAXFocusedUIElementAttribute) : nil
            return Focus(pid: pid, window: window ?? frontWindow(pid),
                         editor: field?.isEditor == true ? field : nil, javaScroll: javaScrollArea(field, app: app))
        }
        return Focus(pid: pid, window: frontWindow(pid), editor: nil, javaScroll: nil)
    }

    private static func frontWindow(_ pid: pid_t) -> CGRect? {
        let windows = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID)
        for item in windows as? [[String: Any]] ?? [] {
            guard item[kCGWindowOwnerPID as String] as? Int == Int(pid),
                  item[kCGWindowLayer as String] as? Int == 0,
                  let bounds = item[kCGWindowBounds as String] as? NSDictionary,
                  let rect = CGRect(dictionaryRepresentation: bounds), !rect.isEmpty else { continue }
            return rect
        }
        return nil
    }

    // AX 以主屏左上角为原点，外屏位于主屏上方时坐标可能为负。
    static func cocoa(_ rect: CGRect, top: CGFloat) -> CGRect {
        CGRect(x: rect.minX, y: top - rect.maxY, width: rect.width, height: rect.height)
    }

    static func bestScreen(_ rect: CGRect, frames: [CGRect]) -> Int? {
        let areas = frames.map { frame -> CGFloat in
            let portion = frame.intersection(rect)
            return portion.isNull ? 0 : portion.width * portion.height
        }
        guard let best = areas.max(), best > 0 else { return nil }
        return areas.firstIndex(of: best)
    }

    func screen(_ screens: [NSScreen]) -> NSScreen? {
        guard let window, let main = screens.first else { return nil }
        let rect = Self.cocoa(window, top: main.frame.maxY)
        guard let index = Self.bestScreen(rect, frames: screens.map(\.frame)) else { return nil }
        if screens.filter({ $0.frame.intersects(rect) }).count > 1, let caret = resolvedCaret {
            let point = Self.cocoa(caret, top: main.frame.maxY).origin
            if rect.contains(point), let screen = screens.first(where: { $0.frame.contains(point) }) { return screen }
        }
        return screens[index]
    }

    private var resolvedCaret: CGRect? {
        guard let editor else { return nil }
        guard javaScroll != nil, let field = editor.box else { return editor.caret }
        return editor.javaCaret(in: field)
    }

    private static let fieldInset: CGFloat = 6

    func acceptsClick(_ location: CGPoint) -> Bool {
        guard let box = editor?.box else { return false }
        if let viewport = javaScroll?.box, !viewport.contains(location) { return false }
        return box.insetBy(dx: -Self.fieldInset, dy: -Self.fieldInset).contains(location)
    }

    static func fieldAnchor(_ field: CGRect, visibleFrames: [CGRect]) -> CGRect? {
        guard let index = bestScreen(field, frames: visibleFrames) else { return nil }
        let visible = field.intersection(visibleFrames[index])
        let x = visible.minX + min(visible.width / 2, fieldInset)
        let height = min(visible.height, 24)
        return CGRect(x: x, y: visible.maxY - height, width: 0, height: height)
    }

    func anchor() -> CGRect? {
        let screens = NSScreen.screens
        guard let editor, let top = screens.first?.frame.maxY else { return nil }
        let fieldBox = editor.box
        let field = fieldBox.map { Self.cocoa($0, top: top) }
        if let scroll = javaScroll, let fieldBox, let viewport = scroll.box {
            guard let caret = editor.javaCaret(in: fieldBox) else {
                return Self.fieldAnchor(Self.cocoa(fieldBox.intersection(viewport), top: top),
                                        visibleFrames: screens.map(\.visibleFrame))
            }
            guard viewport.contains(CGPoint(x: caret.minX, y: caret.midY)) else { return nil }
            return Self.cocoa(caret, top: top)
        }
        let bounds = field?.insetBy(dx: -Self.fieldInset, dy: -Self.fieldInset)
        if let caret = editor.caret {
            let rect = Self.cocoa(caret, top: top)
            // AppKit 单行控件有时把行顶坐标上报为矩形下边缘。
            let upper = CGPoint(x: rect.minX, y: rect.maxY)
            let lower = CGPoint(x: rect.minX, y: rect.minY)
            let point = bounds?.contains(upper) == false ? lower : upper
            if bounds?.contains(point) != false,
               screens.contains(where: { $0.frame.contains(point) }) {
                return CGRect(x: point.x, y: point.y - rect.height, width: 0, height: rect.height)
            }
        }
        guard let field else { return nil }
        let visibleField = window.map { field.intersection(Self.cocoa($0, top: top)) } ?? field
        return Self.fieldAnchor(visibleField, visibleFrames: screens.map(\.visibleFrame))
    }
}

final class FocusObserver {
    private var observer: AXObserver?
    private var pid: pid_t?
    var onChange: (() -> Void)?

    func follow(_ target: pid_t?) {
        guard target != pid else { return }
        if let observer {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(observer), .commonModes)
        }
        observer = nil
        pid = target
        guard let target else { return }
        var next: AXObserver?
        let result = AXObserverCreate(target, { _, _, _, context in
            guard let context else { return }
            Unmanaged<FocusObserver>.fromOpaque(context).takeUnretainedValue().onChange?()
        }, &next)
        guard result == .success, let next else { return }
        let root = AXUIElementCreateApplication(target)
        AXUIElementSetMessagingTimeout(root, 0.065)
        let context = Unmanaged.passUnretained(self).toOpaque()
        for name in [kAXFocusedUIElementChangedNotification, kAXFocusedWindowChangedNotification] {
            AXObserverAddNotification(next, root, name as CFString, context)
        }
        observer = next
        CFRunLoopAddSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(next), .commonModes)
    }

    deinit { follow(nil) }
}
