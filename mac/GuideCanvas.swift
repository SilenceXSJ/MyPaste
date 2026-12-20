import AppKit

/// Purely decorative artwork. No clipboard items are loaded by the guide.
@MainActor final class GuideCanvas: NSView {
    var page = Onboarding.Page.welcome
    var allowed = false
    var singlePage = false
    private lazy var landscape = (try? Samples.landscape()).flatMap(NSImage.init(data:))

    override func draw(_ dirtyRect: NSRect) {
        let tint: NSColor = allowed ? .systemGreen : .systemBlue
        NSColor.windowBackgroundColor.setFill()
        bounds.fill()
        NSGradient(starting: tint.withAlphaComponent(0.13), ending: tint.withAlphaComponent(0))?
            .draw(in: NSRect(x: 0, y: 175, width: 600, height: 335), angle: -90)
        if !singlePage {
            for i in 0..<3 {
                let selected = i == page.rawValue
                Art.shape(
                    NSRect(
                        x: CGFloat(280 + i * 20) - (selected ? 7 : 3), y: 468, width: selected ? 14 : 6, height: 6),
                    3,
                    fill: selected ? .controlAccentColor : .tertiaryLabelColor)
            }
        }
        Art.shape(NSRect(x: 30, y: 82, width: 540, height: 1), 0, fill: .separatorColor)
        switch page {
        case .welcome:
            card(left: true)
            card(left: false)
            NSApp.applicationIconImage?.draw(in: NSRect(x: 218, y: 273, width: 164, height: 164))
        case .setup:
            surface(y: 113, height: 216)
            let icons: [(String, NSColor)] = [
                ("keyboard", .systemBlue), ("clock.arrow.circlepath", .systemOrange), ("power", .systemGreen),
            ]
            for (i, pair) in icons.enumerated() {
                let area = NSRect(x: 71, y: CGFloat(274 - i * 72), width: 38, height: 38)
                Art.shape(area, 10, fill: pair.1.withAlphaComponent(0.14))
                Art.symbol(pair.0, in: area, color: pair.1, size: 20, weight: .semibold)
                if i < 2 {
                    Art.shape(.init(x: 125, y: area.minY - 17, width: 402, height: 1), 0, fill: .separatorColor)
                }
            }
        case .access:
            let badge = NSRect(x: 267, y: 389, width: 66, height: 66)
            Art.shape(badge, 22, fill: tint.withAlphaComponent(0.13))
            Art.symbol(allowed ? "checkmark.circle" : "hand.raised.fill", in: badge, color: tint, size: 34)
            if !allowed {
                surface(y: 156, height: 136)
                for i in 0..<3 {
                    let area = NSRect(x: 69, y: CGFloat(254 - 41 * i), width: 24, height: 24)
                    Art.symbol("\(i+1).circle", in: area, color: .systemBlue, size: 19)
                }
            }
        }
    }

    private func surface(y: CGFloat, height: CGFloat) {
        Art.shape(
            .init(x: 48, y: y, width: 504, height: height), 19,
            fill: .controlBackgroundColor.withAlphaComponent(0.76))
    }

    private func card(left: Bool) {
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }
        ctx.saveGState()
        defer { ctx.restoreGState() }
        ctx.translateBy(x: left ? 199 : 401, y: 352)
        ctx.rotate(by: left ? 0.18 : -0.18)
        let rect = NSRect(x: -64, y: -55, width: 128, height: 110)
        let shape = NSBezierPath(roundedRect: rect, xRadius: 14, yRadius: 14)
        ctx.saveGState()
        ctx.setShadow(
            offset: .init(width: 0, height: -5), blur: 14, color: NSColor(rgb: 0x153476, alpha: 0.20).cgColor)
        NSColor.white.setFill()
        shape.fill()
        ctx.restoreGState()
        shape.addClip()
        let banner = NSRect(x: -64, y: 26, width: 128, height: 29)
        Art.shape(banner, 0, fill: NSColor(rgb: left ? 0x10AF87 : 0xF18A45))
        Art.symbol(
            left ? "text.alignleft" : "photo", in: NSRect(x: left ? -53 : 32, y: 30, width: 21, height: 21),
            color: .white,
            size: 14)
        if left {
            for (i, width) in [86, 65, 93, 53].enumerated() {
                Art.shape(
                    NSRect(x: -49, y: CGFloat(5 - i * 13), width: CGFloat(width), height: 5), 2.5,
                    fill: NSColor(rgb: i == 0 ? 0x617288 : 0xC2D0E1))
            }
        } else {
            landscape?.draw(in: NSRect(x: -64, y: -76, width: 128, height: 102))
        }
    }
}
