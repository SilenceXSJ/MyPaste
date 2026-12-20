import AppKit

// All shapes are drawn in the app's own 1024-unit icon grid.
func draw(_ side: Int) throws -> Data {
    let bitmap = NSBitmapImageRep(
        bitmapDataPlanes: nil, pixelsWide: side, pixelsHigh: side, bitsPerSample: 8,
        samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
        bytesPerRow: 0, bitsPerPixel: 32)!
    let graphics = NSGraphicsContext(bitmapImageRep: bitmap)!
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = graphics
    defer { NSGraphicsContext.restoreGraphicsState() }
    let context = graphics.cgContext
    context.scaleBy(x: CGFloat(side) / 1024, y: CGFloat(side) / 1024)
    func color(_ rgb: UInt32, _ a: CGFloat = 1) -> NSColor {
        NSColor(
            srgbRed: CGFloat(rgb >> 16) / 255, green: CGFloat(rgb >> 8 & 255) / 255, blue: CGFloat(rgb & 255) / 255,
            alpha: a)
    }
    func shape(_ x: CGFloat, _ y: CGFloat, _ w: CGFloat, _ h: CGFloat, _ r: CGFloat) -> NSBezierPath {
        NSBezierPath(roundedRect: NSRect(x: x, y: y, width: w, height: h), xRadius: r, yRadius: r)
    }
    let base = shape(92, 92, 840, 840, 192)
    context.saveGState()
    context.setShadow(offset: .init(width: 0, height: -14), blur: 20, color: color(0x091537, 0.36).cgColor)
    color(0x3458CE).setFill()
    base.fill()
    context.restoreGState()
    let gradient = NSGradient(colors: [color(0x35C1F5), color(0x3470E9), color(0x5040C7)])!
    gradient.draw(in: base, angle: -63)
    NSColor.white.withAlphaComponent(0.21).setStroke()
    base.lineWidth = 4
    base.stroke()
    context.saveGState()
    context.translateBy(x: 495, y: 502)
    context.rotate(by: 0.177)
    context.setShadow(offset: .init(width: 2, height: -10), blur: 22, color: color(0x173890, 0.36).cgColor)
    color(0xA4ECFF).setFill()
    shape(-224, -214, 404, 473, 65).fill()
    context.restoreGState()
    context.saveGState()
    context.setShadow(offset: .init(width: 0, height: -20), blur: 22, color: color(0x192777, 0.45).cgColor)
    let front = shape(340, 226, 429, 506, 68)
    NSColor.white.setFill()
    front.fill()
    context.restoreGState()
    NSGradient(starting: .white, ending: color(0xDEEAFF))!.draw(in: front, angle: -80)
    color(0x3557CB).setFill()
    shape(449, 668, 210, 105, 38).fill()
    color(0xD5F2FF).setFill()
    shape(499, 704, 110, 24, 12).fill()
    for (line, width) in [288, 224, 266, 140].enumerated() {
        color(line == 3 ? 0x1AACBE : 0x4767D4).setFill()
        shape(409, 540 - CGFloat(line) * 75, CGFloat(width), 32, 16).fill()
    }
    guard let bytes = bitmap.representation(using: .png, properties: [:]) else {
        throw CocoaError(.fileWriteUnknown)
    }
    return bytes
}
let folder = URL(fileURLWithPath: CommandLine.arguments[1])
try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
for size in [16, 32, 128, 256, 512] {
    for scale in [1, 2] {
        let suffix = scale == 1 ? "" : "@2x"
        try draw(size * scale).write(to: folder.appendingPathComponent("icon_\(size)x\(size)\(suffix).png"))
    }
}
