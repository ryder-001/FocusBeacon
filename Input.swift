import Cocoa
import Carbon
import ScreenCaptureKit

enum Toolbar: String {
    case sogou = "com.sogou.inputmethod.sogou"
    case baidu = "com.baidu.inputmethod.BaiduIM"

    var size: CGSize {
        self == .sogou ? CGSize(width: 157, height: 40) : CGSize(width: 158, height: 33)
    }

    var glyphBox: CGRect {
        self == .sogou ? CGRect(x: 54, y: 9, width: 22, height: 22)
                       : CGRect(x: 14, y: 6, width: 18, height: 18)
    }

    func recognize(_ image: CGImage, scale: CGFloat) -> String? {
        let box = glyphBox.applying(CGAffineTransform(scaleX: scale, y: scale)).integral
        guard let crop = image.cropping(to: box) else { return nil }
        let width = crop.width, height = crop.height
        var pixels = [UInt8](repeating: 0, count: width * height)
        pixels.withUnsafeMutableBytes { buffer in
            let context = CGContext(data: buffer.baseAddress, width: width, height: height,
                                    bitsPerComponent: 8, bytesPerRow: width,
                                    space: CGColorSpaceCreateDeviceGray(), bitmapInfo: 0)
            context?.draw(crop, in: CGRect(origin: .zero, size: box.size))
        }
        guard let low = pixels.min(), let high = pixels.max(), Int(high) - Int(low) > 75 else { return nil }
        let cutoff = (Int(low) + Int(high)) / 2
        let dark = Int(pixels[0]) < cutoff
        let ink = pixels.indices.filter { (Int(pixels[$0]) > cutoff) == dark }
        let xs = ink.map { $0 % width }, ys = ink.map { $0 / width }
        guard let left = xs.min(), let right = xs.max(), let top = ys.min(), let bottom = ys.max(),
              right - left >= width / 2, bottom - top >= height / 2,
              left > 0, top > 0, right < width - 1, bottom < height - 1 else { return nil }

        // “中”的竖笔贯穿全高，最下面只有中间的竖笔。“英”的末笔向两侧展开。
        let center = (left + right) / 2
        let centralRows = Set(ink.filter { abs($0 % width - center) <= 1 }.map { $0 / width })
        let feet = ink.filter { $0 / width >= bottom - (bottom - top) / 6 }.map { $0 % width }
        let spread = (feet.max() ?? 0) - (feet.min() ?? 0)
        let rows = bottom - top + 1
        if centralRows.count * 10 >= rows * 9 && spread * 3 < right - left { return "中" }
        if centralRows.count * 10 < rows * 9 && spread * 3 > (right - left) * 2 { return "英" }
        return nil
    }

    func read() async -> String? {
        guard CGPreflightScreenCaptureAccess(),
              let catalog = try? await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: true),
              let status = catalog.windows.first(where: {
                  $0.owningApplication?.bundleIdentifier == rawValue && $0.frame.size == size
              }) else { return nil }
        let filter = SCContentFilter(desktopIndependentWindow: status)
        let scale = CGFloat(filter.pointPixelScale)
        let config = SCStreamConfiguration()
        config.width = Int(size.width * scale)
        config.height = Int(size.height * scale)
        config.showsCursor = false
        config.ignoreShadowsSingleWindow = true
        guard !Task.isCancelled, let image = try? await SCScreenshotManager.captureImage(
            contentFilter: filter, configuration: config) else { return nil }
        return recognize(image, scale: scale)
    }
}

struct InputMode {
    let id: String
    let label: String?
    let toolbar: Toolbar?

    func confirmedLabel(reading: String?, current: InputMode) -> String? {
        if current.id == id, toolbar != nil, reading == "中" || reading == "英" { return reading }
        return current.label
    }

    static func current() -> InputMode {
        let source = TISCopyCurrentKeyboardInputSource().takeRetainedValue()
        func property(_ key: CFString) -> String? {
            guard let ptr = TISGetInputSourceProperty(source, key) else { return nil }
            return Unmanaged<AnyObject>.fromOpaque(ptr).takeUnretainedValue() as? String
        }
        let id = property(kTISPropertyInputSourceID) ?? ""
        let bar: Toolbar? = id.hasPrefix(Toolbar.sogou.rawValue) ? .sogou :
                            id.hasPrefix(Toolbar.baidu.rawValue) ? .baidu : nil
        let english = ["ABC", "US", "British", "Australian", "ABC-QWERTZ", "USExtended", "Dvorak"]
        if english.contains(where: { id == "com.apple.keylayout." + $0 }) {
            return InputMode(id: id, label: "英", toolbar: nil)
        }
        let chinese = ["com.apple.inputmethod.SCIM", "com.apple.inputmethod.TCIM"]
        if chinese.contains(where: { id.hasPrefix($0) }) {
            return InputMode(id: id, label: "中", toolbar: nil)
        }
        return InputMode(id: id, label: nil, toolbar: bar)
    }
}
