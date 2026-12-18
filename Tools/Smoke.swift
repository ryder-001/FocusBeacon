import Cocoa
import Carbon

@main
struct Smoke {
    static func main() {
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        let before = NSWorkspace.shared.frontmostApplication
        let beacon = Beacon()
        for screen in NSScreen.screens {
            beacon.display(screen, style: 0, color: 0)
            let panels = app.windows.compactMap { $0 as? Overlay }.filter(\.isVisible)
            precondition(panels.count == 4)
            precondition(panels.allSatisfy { screen.frame.contains($0.frame) && $0.ignoresMouseEvents && !$0.canBecomeKey })
        }
        beacon.reset()
        for index in Beacon.palette.indices {
            beacon.display(NSScreen.screens.first, style: 0, color: index)
            let panels = app.windows.compactMap { $0 as? Overlay }.filter(\.isVisible)
            precondition(panels.count == 4)
            precondition(panels.allSatisfy { $0.backgroundColor == Beacon.palette[index].color })
            beacon.reset()
        }
        let first = NSScreen.screens[0].frame
        let point = CGPoint(x: first.midX, y: first.midY)
        let sample = CGRect(x: 1512, y: -428, width: 2560, height: 1410)
        let window = Focus.cocoa(sample, top: 982)
        let frames = [CGRect(x: 0, y: 0, width: 1512, height: 982), CGRect(x: 1512, y: 0, width: 2560, height: 1440)]
        precondition(Focus.bestScreen(window, frames: frames) == 1)
        let javaOrigin = CGRect(x: 0, y: -458, width: 0, height: 0)
        let heights = frames.map(\.height)
        precondition(Focus.javaOffset(origin: javaOrigin, screenHeights: heights) == 458)
        precondition(Focus.javaOffset(origin: .zero, screenHeights: heights) == 0)
        precondition(Focus.javaOffset(origin: javaOrigin, screenHeights: [982]) == 0)
        precondition(Focus.javaOffset(origin: CGRect(x: 0, y: 180, width: 0, height: 0),
                                      screenHeights: [1080, 900]) == -180)
        let field = CGRect(x: 1820, y: 720, width: 700, height: 32)
        let fixed = Focus.fieldAnchor(field, visibleFrames: frames)
        precondition(fixed?.minX == field.minX + 6 && fixed?.maxY == field.maxY)
        let movedField = field.offsetBy(dx: -1650, dy: -400)
        let next = Focus.fieldAnchor(movedField, visibleFrames: frames)
        precondition(next?.minX == movedField.minX + 6 && next?.maxY == movedField.maxY)
        precondition(Focus.fieldAnchor(.null, visibleFrames: frames) == nil)
        let ime = InputMode(id: "test", label: nil, toolbar: .sogou)
        let other = InputMode(id: "other", label: nil, toolbar: .baidu)
        precondition(ime.confirmedLabel(reading: nil, current: ime) == nil)
        precondition(ime.confirmedLabel(reading: "拼音", current: ime) == nil)
        precondition(ime.confirmedLabel(reading: "中", current: other) == nil)
        for status in ["中", "英"] {
            precondition(ime.confirmedLabel(reading: status, current: ime) == status)
        }
        let chinese = InputMode(id: "pinyin", label: "中", toolbar: nil)
        let english = InputMode(id: "abc", label: "英", toolbar: nil)
        var mode = chinese
        let bubble = Bubble(currentMode: { mode })
        let caret = CGRect(x: point.x, y: point.y, width: 0, height: 23)
        bubble.show(at: caret, inspectBar: false, baseline: Bubble.presses)
        let live = app.windows.compactMap { $0 as? Overlay }.first(where: \.isVisible)!
        let label = live.contentView?.subviews.compactMap { $0 as? NSTextField }.first
        let initial = live.frame
        precondition(label?.stringValue == "中")
        mode = english
        bubble.refreshMode(force: true)
        precondition(live.isVisible && live.frame == initial && label?.stringValue == "英")
        mode = ime
        bubble.refreshMode()
        precondition(!live.isVisible)
        mode = chinese
        bubble.refreshMode()
        precondition(live.isVisible && live.frame == initial && label?.stringValue == "中")
        bubble.hide()
        mode = english
        bubble.refreshMode(force: true)
        precondition(!live.isVisible)
        precondition(!Bubble.startsEditing(UInt16(kVK_Space), modifiers: [.command]))
        precondition(!Bubble.startsEditing(UInt16(kVK_Space), modifiers: [.control]))
        bubble.show(at: caret, inspectBar: false, baseline: Bubble.presses, preview: "输入法名称")
        precondition(!bubble.visible)
        let moved = caret.offsetBy(dx: 95, dy: -50)
        var anchor: CGRect? = caret
        let size = CGSize(width: 48, height: 38)
        precondition(bubble.gap == 4)
        for screen in NSScreen.screens {
            let frame = screen.visibleFrame.insetBy(dx: 10, dy: 10)
            for gap in Bubble.gaps.map({ CGFloat($0) }) {
                for height: CGFloat in [14, 23, 37] {
                    let low = CGRect(x: frame.minX, y: frame.midY, width: 0, height: height)
                    let high = CGRect(x: frame.maxX - 1, y: frame.maxY - height, width: 0, height: height)
                    let above = Bubble.placement(caret: low, size: size, frame: frame, gap: gap)
                    let below = Bubble.placement(caret: high, size: size, frame: frame, gap: gap)
                    precondition(frame.contains(above) && frame.contains(below))
                    precondition(abs(above.minY - low.maxY - gap) <= 0.5)
                    precondition(abs(high.minY - below.maxY - gap) <= 0.5)
                }
            }
        }
        func wait(_ interval: TimeInterval) {
            RunLoop.main.run(until: Date().addingTimeInterval(interval))
        }
        precondition(bubble.duration == .one && bubble.duration.seconds == 1)
        precondition(ToastDuration.allCases.map { $0.seconds } == [0.5, 1, 1.5, 2, 3, 5, 0])
        bubble.show(at: caret, inspectBar: false, baseline: Bubble.presses) { anchor }
        wait(0.75)
        precondition(bubble.visible)
        anchor = moved
        bubble.refreshMode(force: true)
        wait(0.4)
        precondition(!bubble.visible)
        anchor = caret
        bubble.refreshMode(force: true)
        wait(0.15)
        precondition(!bubble.visible)
        mode = chinese
        bubble.refreshMode(force: true)
        precondition(bubble.visible && label?.stringValue == "中")
        bubble.duration = .half
        bubble.show(at: caret, inspectBar: false, baseline: Bubble.presses)
        wait(0.3)
        mode = english
        bubble.refreshMode()
        wait(0.3)
        precondition(bubble.visible && label?.stringValue == "英")
        wait(0.35)
        precondition(!bubble.visible)
        bubble.show(at: caret, inspectBar: false, baseline: Bubble.presses)
        wait(0.3)
        bubble.show(at: caret, inspectBar: false, baseline: Bubble.presses)
        wait(0.3)
        precondition(bubble.visible)
        wait(0.35)
        precondition(!bubble.visible)
        mode = chinese
        bubble.refreshMode()
        precondition(bubble.visible && label?.stringValue == "中")
        bubble.dismissForInput()
        bubble.refreshMode()
        precondition(!bubble.visible)
        mode = english
        bubble.refreshMode()
        precondition(bubble.visible && label?.stringValue == "英")
        wait(0.65)
        precondition(!bubble.visible)
        bubble.refreshMode()
        precondition(!bubble.visible)
        mode = chinese
        bubble.refreshMode()
        precondition(bubble.visible && label?.stringValue == "中")
        bubble.hide()
        mode = english
        bubble.refreshMode()
        precondition(!bubble.visible)
        bubble.duration = .untilTyping
        bubble.show(at: caret, inspectBar: false, baseline: Bubble.presses) { anchor }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { anchor = moved }
        RunLoop.main.run(until: Date().addingTimeInterval(0.3))
        precondition(bubble.visible)
        let movedPanel = app.windows.compactMap { $0 as? Overlay }.first(where: \.isVisible)
        precondition(movedPanel?.frame.midX == moved.minX.rounded())
        precondition(movedPanel?.frame.minY == (moved.maxY + 4).rounded())
        anchor = nil
        RunLoop.main.run(until: Date().addingTimeInterval(0.15))
        precondition(!bubble.visible)
        anchor = moved
        RunLoop.main.run(until: Date().addingTimeInterval(1.5))
        precondition(bubble.visible)
        precondition(!Bubble.startsEditing(UInt16(kVK_RightArrow), modifiers: [.function]))
        precondition(!Bubble.startsEditing(UInt16(kVK_LeftArrow), modifiers: [.shift]))
        precondition(!Bubble.startsEditing(UInt16(kVK_ANSI_C), modifiers: [.command]))
        precondition(Bubble.startsEditing(UInt16(kVK_ANSI_V), modifiers: [.command]))
        precondition(Bubble.startsEditing(UInt16(kVK_ANSI_A), modifiers: []))
        precondition(Bubble.startsEditing(UInt16(kVK_Space), modifiers: []))
        bubble.hide()
        precondition(!bubble.visible)
        bubble.show(at: caret, inspectBar: false, baseline: Bubble.presses &- 1, preview: "英")
        RunLoop.main.run(until: Date().addingTimeInterval(0.06))
        precondition(!bubble.visible)
        precondition(before == NSWorkspace.shared.frontmostApplication)
        print("通过：输入源原位切换、未知状态恢复、隐藏后不重弹、仅显示中英、上下间距、双屏坐标、边框定位、鼠标穿透、插入点跟随、焦点保留、默认一秒、半秒、重复点击与切换重新计时、移动不续时、持续到输入、区分导航与输入、按键计数变化隐藏。")
    }
}
