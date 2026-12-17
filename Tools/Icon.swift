import Cocoa

let icons = URL(fileURLWithPath: CommandLine.arguments[1])
try FileManager.default.createDirectory(at: icons, withIntermediateDirectories: true)
for points in [16, 32, 128, 256, 512] {
    for scale in [1, 2] {
        let size = points * scale
        let bitmap = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: size, pixelsHigh: size, bitsPerSample: 8,
                                      samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                      colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
        let context = NSGraphicsContext(bitmapImageRep: bitmap)!
        NSGraphicsContext.current = context
        let c = context.cgContext
        c.scaleBy(x: CGFloat(size)/1024, y: CGFloat(size)/1024)
        let base = NSBezierPath(roundedRect: NSRect(x: 42, y: 42, width: 940, height: 940), xRadius: 218, yRadius: 218)
        NSGradient(starting: NSColor(srgbRed: 0.10, green: 0.26, blue: 0.36, alpha: 1),
                   ending: NSColor(srgbRed: 0.03, green: 0.07, blue: 0.14, alpha: 1))!.draw(in: base, angle: -60)
        c.translateBy(x: 512, y: 512)
        c.setStrokeColor(NSColor(srgbRed: 0.16, green: 0.93, blue: 0.86, alpha: 1).cgColor)
        c.setLineWidth(68)
        c.setLineCap(.round)
        for _ in 0..<4 {
            c.move(to: CGPoint(x: 122, y: 294))
            c.addLine(to: CGPoint(x: 210, y: 294))
            c.addQuadCurve(to: CGPoint(x: 294, y: 210), control: CGPoint(x: 294, y: 294))
            c.addLine(to: CGPoint(x: 294, y: 122))
            c.strokePath()
            c.rotate(by: .pi / 2)
        }
        c.setFillColor(NSColor.white.cgColor)
        c.fillEllipse(in: CGRect(x: -112, y: -112, width: 224, height: 224))
        let suffix = scale == 2 ? "@2x" : ""
        let name = "icon_\(points)x\(points)\(suffix).png"
        try bitmap.representation(using: .png, properties: [:])!.write(to: icons.appendingPathComponent(name))
        NSGraphicsContext.current = nil
    }
}
