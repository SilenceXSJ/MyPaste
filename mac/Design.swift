import AppKit
import UniformTypeIdentifiers

extension NSColor {
    convenience init(rgb: UInt32, alpha: CGFloat = 1) {
        self.init(
            srgbRed: CGFloat((rgb >> 16) & 255) / 255,
            green: CGFloat((rgb >> 8) & 255) / 255,
            blue: CGFloat(rgb & 255) / 255, alpha: alpha)
    }
    var ink: NSColor {
        guard let c = usingColorSpace(.sRGB) else { return .white }
        return c.redComponent * 0.25 + c.greenComponent * 0.62 + c.blueComponent * 0.13 > 0.66
            ? NSColor.black.withAlphaComponent(0.8) : .white
    }
}

@MainActor
enum Art {
    private static let sourceColors: [String: UInt32] = [
        "com.apple.Safari": 0x4496DF, "com.apple.finder": 0x3D8DD6, "com.apple.Notes": 0xDC8B22,
        "com.apple.MobileSMS": 0x36AB59, "com.apple.Preview": 0x408BC8,
        "com.apple.screencaptureui": 0x6774D4, "com.apple.Photos": 0xEC5C50,
        "com.apple.mail": 0x268CD7, "com.apple.dt.Xcode": 0x2386C0, "com.apple.Terminal": 0x364457,
        "com.google.Chrome": 0x229864, "com.tencent.xinWeChat": 0x23A955,
        "com.microsoft.VSCode": 0x1B86CB, "com.openai.chat": 0x247D78,
        "com.apple.TextEdit": 0x7085A0, "com.apple.iWork.Keynote": 0x3B98E0,
        "com.apple.iBooksX": 0xE77928, "com.apple.Music": 0xE44D69,
        Source.local.bundle: 0x6559CA,
    ]
    private static let colors: [UInt32] = [
        0x3C8DDD, 0x248E86, 0x6D68C6, 0xDE6260, 0x2986AC, 0xC07B24, 0x4D9B53, 0xBA5480,
    ]
    private static let icons = NSCache<NSString, NSImage>()
    static let pinColors: [UInt32] = [0xFF9F0A, 0xFF5449, 0x36BD62, 0x3785F7, 0xAE60D7, 0xF0528A, 0x23B5BC]

    static func hue(_ src: Source) -> NSColor {
        let index = src.bundle.utf8.reduce(0) { ($0 * 31 + Int($1)) % colors.count }
        return NSColor(rgb: sourceColors[src.bundle] ?? colors[index])
    }
    static func icon(_ src: Source) -> NSImage? {
        if src == .local { return NSApp.applicationIconImage }
        guard !src.bundle.isEmpty else { return nil }
        if let icon = icons.object(forKey: src.bundle as NSString) { return icon }
        guard let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: src.bundle) else { return nil }
        let icon = NSWorkspace.shared.icon(forFile: url.path)
        icons.countLimit = 64
        icons.setObject(icon, forKey: src.bundle as NSString)
        return icon
    }

    static func shape(_ rect: NSRect, _ radius: CGFloat, fill: NSColor) {
        fill.setFill()
        NSBezierPath(roundedRect: rect, xRadius: radius, yRadius: radius).fill()
    }

    static func label(
        _ text: String, in rect: NSRect, size: CGFloat, weight: NSFont.Weight = .regular,
        color: NSColor = .labelColor, alignment: NSTextAlignment = .left,
        wrap: Bool = false, spacing: CGFloat = 0
    ) {
        guard rect.width > 0, rect.height > 0 else { return }
        let p = NSMutableParagraphStyle()
        p.alignment = alignment
        p.lineBreakMode = wrap ? .byWordWrapping : .byTruncatingTail
        p.lineSpacing = spacing
        let a: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: size, weight: weight), .foregroundColor: color, .paragraphStyle: p,
        ]
        (text as NSString).draw(
            with: rect, options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine], attributes: a)
    }

    static func symbol(
        _ name: String, in rect: NSRect, color: NSColor, size: CGFloat, weight: NSFont.Weight = .medium
    ) {
        guard
            let image = NSImage(systemSymbolName: name, accessibilityDescription: nil)?
                .withSymbolConfiguration(
                    .init(pointSize: size, weight: weight).applying(.init(paletteColors: [color])))
        else { return }
        let s = image.size
        let ratio = min(1, rect.width / s.width, rect.height / s.height)
        let area = NSRect(
            x: rect.midX - s.width * ratio / 2, y: rect.midY - s.height * ratio / 2,
            width: s.width * ratio, height: s.height * ratio)
        image.draw(in: area, from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true, hints: nil)
    }

    static func age(_ ms: Int64) -> String {
        let secs = (timestamp() - ms) / 1000
        if secs < 60 { return "刚刚" }
        if secs < 3600 { return "\(secs/60) 分钟前" }
        if secs < 86400 { return "\(secs/3600) 小时前" }
        if secs < 604800 { return "\(secs/86400) 天前" }
        let date = Date(timeIntervalSince1970: Double(ms) / 1000)
        return date.formatted(.dateTime.month(.defaultDigits).day())
    }

    static func photo(_ image: CGImage, in frame: NSRect) {
        let size = NSSize(width: image.width, height: image.height)
        let ratio = min(frame.width / size.width, frame.height / size.height)
        let w = size.width * ratio
        let h = size.height * ratio
        let target = NSRect(x: frame.midX - w / 2, y: frame.midY - h / 2, width: w, height: h)
        NSImage(cgImage: image, size: size).draw(
            in: target, from: .zero, operation: .sourceOver,
            fraction: 1, respectFlipped: true, hints: [.interpolation: NSImageInterpolation.high.rawValue])
    }
}

class HoverView: NSView, NSDraggingSource {
    var beginMove: ((NSEvent) -> Void)?
    var finishMove: ((NSDragOperation) -> Void)?
    var moving: LocalDrag?
    var acceptMove: ((LocalDrag?, NSPasteboard, Bool) -> Bool)?
    private var dropRight: Bool?
    override func draggingEntered(_ sender: any NSDraggingInfo) -> NSDragOperation { draggingUpdated(sender) }
    override func draggingUpdated(_ sender: any NSDraggingInfo) -> NSDragOperation {
        guard acceptMove != nil else { return [] }
        let right = convert(sender.draggingLocation, from: nil).x > bounds.midX
        if right != dropRight {
            dropRight = right
            wantsLayer = true
            layer?.borderWidth = 2
            layer?.cornerRadius = 9
            layer?.borderColor = NSColor.controlAccentColor.cgColor
        }
        return .copy
    }
    override func draggingExited(_ sender: (any NSDraggingInfo)?) {
        dropRight = nil
        layer?.borderWidth = 0
    }
    override func performDragOperation(_ sender: any NSDraggingInfo) -> Bool {
        defer { draggingExited(sender) }
        return acceptMove?(
            (sender.draggingSource as? HoverView)?.moving, sender.draggingPasteboard, dropRight ?? false) ?? false
    }
    func draggingSession(_ session: NSDraggingSession, sourceOperationMaskFor context: NSDraggingContext)
        -> NSDragOperation
    {
        if case .board = moving, context == .outsideApplication { return [] }
        return .copy
    }
    func draggingSession(_ session: NSDraggingSession, endedAt screenPoint: NSPoint, operation: NSDragOperation) {
        moving = nil
        finishMove?(operation)
    }
    private var area: NSTrackingArea?
    var hovered = false { didSet { needsDisplay = true } }
    override var isFlipped: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let area { removeTrackingArea(area) }
        let new = NSTrackingArea(
            rect: .zero, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
            owner: self, userInfo: nil)
        addTrackingArea(new)
        area = new
    }
    override func mouseEntered(with event: NSEvent) { hovered = true }
    override func mouseExited(with event: NSEvent) { hovered = false }
}

final class Tool: HoverView {
    var symbol: String? { didSet { needsDisplay = true } }
    var title: String = "" { didSet { needsDisplay = true } }
    var dot: NSColor?
    var selected = false { didSet { needsDisplay = true } }
    var action: (() -> Void)?
    var menuAction: ((NSEvent) -> Void)?
    private var down: NSPoint?
    var emphasis: NSColor? { didSet { needsDisplay = true } }

    convenience init(_ symbol: String?, _ title: String = "", tip: String) {
        self.init(frame: .zero)
        self.symbol = symbol
        self.title = title
        toolTip = tip
        setAccessibilityElement(true)
        setAccessibilityRole(.button)
        setAccessibilityLabel(tip)
    }
    var preferredWidth: CGFloat {
        if title.isEmpty { return 31 }
        let width = (title as NSString).size(withAttributes: [.font: NSFont.systemFont(ofSize: 13, weight: .medium)]
        ).width
        return ceil(min(165, width + (symbol != nil || dot != nil ? 43 : 21)))
    }

    override func draw(_ dirtyRect: NSRect) {
        let color = emphasis ?? (selected ? .labelColor : .labelColor.withAlphaComponent(0.82))
        if hovered || selected {
            Art.shape(bounds, 7, fill: .labelColor.withAlphaComponent(selected ? 0.115 : 0.065))
        }
        let edge = title.isEmpty ? bounds : NSRect(x: 7, y: 0, width: 20, height: bounds.height)
        if let symbol {
            Art.symbol(symbol, in: edge, color: color, size: title.isEmpty ? 15 : 13)
        } else if let dot {
            Art.shape(.init(x: edge.midX - 5, y: edge.midY - 5, width: 10, height: 10), 5, fill: dot)
        }
        if !title.isEmpty {
            let start: CGFloat = symbol != nil || dot != nil ? 30 : 10
            Art.label(
                title, in: .init(x: start, y: bounds.midY - 8.5, width: bounds.width - start - 8, height: 19),
                size: 13, weight: selected ? .semibold : .regular, color: color)
        }
    }

    override func mouseDown(with event: NSEvent) {
        if event.modifierFlags.contains(.control), menuAction != nil {
            menuAction?(event)
        } else if beginMove != nil {
            down = event.locationInWindow
        } else {
            action?()
        }
    }
    override func mouseDragged(with event: NSEvent) {
        guard let down, hypot(event.locationInWindow.x - down.x, event.locationInWindow.y - down.y) > 5 else {
            return
        }
        self.down = nil
        beginMove?(event)
    }
    override func mouseUp(with event: NSEvent) {
        defer { down = nil }
        if down != nil && bounds.contains(convert(event.locationInWindow, from: nil)) { action?() }
    }

    override func rightMouseDown(with event: NSEvent) { menuAction?(event) }
    override func accessibilityPerformPress() -> Bool {
        action?()
        return true
    }
}

final class ClipCard: HoverView {
    var clip: Clip!
    var doubleClick = false
    var quickLabel = "⌘"
    var styled: NSAttributedString?
    var pageTitle: String?
    var number = 0
    var selected = false { didSet { if oldValue != selected { needsDisplay = true } } }
    var numbers = false { didSet { needsDisplay = true } }
    var preview: ImagePreview? { didSet { needsDisplay = true } }
    var displayFailure = false { didSet { needsDisplay = true } }
    var pick: ((NSEvent) -> Void)?
    var openMenu: ((NSEvent) -> Void)?
    var activate: (() -> Void)?
    var previewJob: Task<Void, Never>?
    private var press: NSEvent?

    override func mouseDown(with event: NSEvent) {
        press = nil
        if event.modifierFlags.contains(.control) {
            openMenu?(event)
            return
        }
        // Wait for release. Dragging across a card should never paste it.
        if event.clickCount == 1 || (event.clickCount == 2 && (doubleClick || event.modifierFlags.contains(.shift)))
        {
            press = event
        }
    }

    override func mouseDragged(with event: NSEvent) {
        if let press, !nearPress(event, press) {
            self.press = nil
            beginMove?(event)
        }
    }

    override func mouseUp(with event: NSEvent) {
        guard let press else { return }
        self.press = nil
        guard nearPress(event, press), visibleRect.contains(convert(event.locationInWindow, from: nil)) else {
            return
        }
        pick?(press)
    }

    private func nearPress(_ event: NSEvent, _ start: NSEvent) -> Bool {
        let a = start.locationInWindow
        let b = event.locationInWindow
        return hypot(a.x - b.x, a.y - b.y) <= 5
    }

    override func rightMouseDown(with event: NSEvent) {
        press = nil
        openMenu?(event)
    }
    override func accessibilityPerformPress() -> Bool {
        activate?()
        return true
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let clip else { return }
        let rect = bounds.insetBy(dx: 5, dy: 5)
        let dark = effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        let paper = NSColor(rgb: dark ? 0x303137 : 0xFFFFFF)
        let radius: CGFloat = 12
        let outline = NSBezierPath(roundedRect: rect, xRadius: radius, yRadius: radius)
        NSGraphicsContext.saveGraphicsState()
        let shadow = NSShadow()
        shadow.shadowColor = NSColor.black.withAlphaComponent(dark ? 0.22 : 0.12)
        shadow.shadowOffset = NSSize(width: 0, height: -1)
        shadow.shadowBlurRadius = 3
        shadow.set()
        paper.setFill()
        outline.fill()
        NSGraphicsContext.restoreGraphicsState()
        NSGraphicsContext.saveGraphicsState()
        outline.addClip()
        let compact = rect.height < 158
        let headerHeight: CGFloat = compact ? 0 : min(54, max(42, round(rect.height * 0.205)))
        let head = NSRect(x: rect.minX, y: rect.minY, width: rect.width, height: headerHeight)
        let body = NSRect(x: rect.minX, y: head.maxY, width: rect.width, height: rect.maxY - head.maxY)
        let color = Art.hue(clip.source)
        let y = compact ? head.minY + 18 : head.midY
        if !compact {
            color.setFill()
            head.fill()
            let textWidth = rect.width - headerHeight - 20
            Art.label(
                clip.heading, in: NSRect(x: head.minX + 12, y: y - 18, width: textWidth, height: 19), size: 14,
                weight: .semibold, color: .white)
            Art.label(
                "\(Art.age(clip.copied))  ·  \(clip.source.name)",
                in: NSRect(x: head.minX + 12, y: y + 1, width: textWidth, height: 16),
                size: 11.5, color: .white.withAlphaComponent(0.88))
            let iconArea = NSRect(
                x: head.maxX - headerHeight, y: head.minY, width: headerHeight, height: headerHeight)
            if let icon = Art.icon(clip.source) {
                icon.draw(
                    in: iconArea.insetBy(dx: -3, dy: -3), from: .zero, operation: .sourceOver, fraction: 1,
                    respectFlipped: true, hints: nil)
            } else {
                Art.symbol(clip.kind.symbol, in: iconArea, color: .white, size: 23)
            }
        }
        switch clip.kind {
        case .image, .pdf:
            NSColor(rgb: dark ? 0x25272B : 0xF2F4F8).setFill()
            body.fill()
            if let preview {
                Art.photo(preview.image, in: body)
                if !compact { badge(preview.pixels, at: body) }
            } else {
                Art.symbol(clip.kind.symbol, in: body, color: .tertiaryLabelColor, size: 38)
                if displayFailure { badge("已存原件 · 暂无缩略图", at: body) }
            }
        case .files:
            let paths = clip.snippet.components(separatedBy: "\n")
            let path = paths[0] as NSString
            let ext = path.pathExtension
            if let preview {
                Art.photo(preview.image, in: body.insetBy(dx: 8, dy: 6).insetBy(dx: 0, dy: compact ? 0 : 17))
            } else {
                let d = min(84, body.height - 40)
                let area = NSRect(x: body.midX - d / 2, y: body.midY - d / 2 - 15, width: d, height: d)
                NSWorkspace.shared.icon(for: UTType(filenameExtension: ext) ?? .data)
                    .draw(
                        in: area, from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true, hints: nil
                    )
            }
            if !compact || preview == nil {
                Art.label(
                    path.lastPathComponent,
                    in: .init(x: body.minX + 12, y: body.maxY - 27, width: body.width - 24, height: 22),
                    size: 14, weight: .medium, alignment: .center)
            }
        case .color:
            if let tint = Self.color(clip.snippet) {
                tint.setFill()
                body.fill()
                let code = clip.snippet.trimmingCharacters(in: .whitespacesAndNewlines)
                let size = min(25, (body.width - 14) / CGFloat(max(1, code.count)) * 1.34)
                Art.label(
                    code,
                    in: .init(x: body.minX, y: body.midY - size * 0.62, width: body.width, height: size * 1.4),
                    size: size, weight: .semibold, color: tint.ink, alignment: .center)
            } else {
                badge(clip.detail, at: body)
            }
        case .link:
            if let preview {
                Art.photo(
                    preview.image,
                    in: NSRect(x: body.minX, y: body.minY, width: body.width, height: body.height - 48))
                Art.label(
                    pageTitle ?? clip.detail,
                    in: NSRect(x: body.minX + 10, y: body.maxY - 44, width: body.width - 20, height: 20), size: 13,
                    weight: .semibold)
                Art.label(
                    clip.detail,
                    in: NSRect(x: body.minX + 10, y: body.maxY - 24, width: body.width - 20, height: 18), size: 11,
                    color: .secondaryLabelColor)
                break
            }
            if compact {
                Art.symbol(
                    "link", in: .init(x: body.minX + 10, y: body.minY + 10, width: 23, height: 23), color: color,
                    size: 17)
                Art.label(
                    clip.detail,
                    in: .init(
                        x: body.minX + 10, y: body.minY + 40, width: body.width - 20, height: body.height - 46),
                    size: 13, weight: .semibold, wrap: true)
                break
            }
            let frame = NSRect(
                x: body.minX + 14, y: body.minY + 14, width: body.width - 28, height: body.height - 28)
            Art.shape(
                .init(x: frame.minX, y: frame.minY, width: 36, height: 36), 10, fill: color.withAlphaComponent(0.13)
            )
            Art.symbol(
                "link", in: .init(x: frame.minX, y: frame.minY, width: 36, height: 36), color: color, size: 17)
            Art.label(
                clip.detail, in: .init(x: frame.minX, y: frame.minY + 46, width: frame.width, height: 24), size: 16,
                weight: .semibold)
            Art.label(
                clip.snippet,
                in: .init(x: frame.minX, y: frame.minY + 72, width: frame.width, height: frame.height - 72),
                size: 13.5,
                color: .secondaryLabelColor, wrap: true, spacing: 2)
        case .text, .rich:
            if let styled {
                NSColor.textBackgroundColor.setFill()
                body.fill()
                styled.draw(
                    with: body.insetBy(dx: 12, dy: 10).insetBy(dx: 0, dy: clip.board != nil ? 15 : 0),
                    options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine])
                break
            }
            let size: CGFloat =
                compact
                ? (clip.snippet.count < 12 ? 17 : 13)
                : (clip.snippet.count <= 15 ? 23 : (clip.snippet.count <= 70 ? 16 : 14))
            let inset: CGFloat = compact ? 10 : 13
            let top: CGFloat = (clip.board != nil && !compact) ? 31 : 12
            let bottom: CGFloat = compact ? (clip.board != nil ? 28 : 9) : 31
            let area = NSRect(
                x: body.minX + inset, y: body.minY + top, width: body.width - 2 * inset,
                height: body.height - top - bottom)
            if clip.snippet.isEmpty {
                Art.label("保留了原始格式", in: area, size: 14, color: .secondaryLabelColor)
            } else {
                Art.label(
                    clip.snippet, in: area, size: size, weight: clip.snippet.count <= 15 ? .medium : .regular,
                    wrap: true, spacing: 3)
            }
            if !compact { footer(clip.detail, body) }
        }
        if clip.board != nil {
            let frame = NSRect(
                x: rect.maxX - 30, y: compact ? body.maxY - 28 : head.maxY + 7, width: 23, height: 23)
            Art.shape(frame, 11.5, fill: .black.withAlphaComponent(0.46))
            Art.symbol("pin.fill", in: frame, color: .white, size: 11)
        }
        if numbers && number <= 9 {
            let frame = NSRect(x: head.maxX - 47, y: y - 13, width: 40, height: 26)
            Art.shape(frame, 7, fill: .black.withAlphaComponent(0.78))
            Art.label(
                "\(quickLabel)\(number)", in: frame.insetBy(dx: 0, dy: 4), size: 14, weight: .semibold,
                color: .white,
                alignment: .center)
        }
        NSGraphicsContext.restoreGraphicsState()
        if selected || hovered {
            let width: CGFloat = selected ? 3.5 : 1.5
            let r = radius + width / 2
            let border = NSBezierPath(
                roundedRect: rect.insetBy(dx: -width / 2, dy: -width / 2), xRadius: r, yRadius: r)
            border.lineWidth = width
            (selected ? NSColor.controlAccentColor : NSColor.labelColor.withAlphaComponent(0.18)).setStroke()
            border.stroke()
        }
    }

    private func footer(_ title: String, _ rect: NSRect) {
        Art.label(
            title, in: .init(x: rect.minX + 8, y: rect.maxY - 24, width: rect.width - 16, height: 17),
            size: 12, color: .secondaryLabelColor, alignment: .center)
    }

    private func badge(_ title: String, at rect: NSRect) {
        let width = min(
            rect.width - 12,
            ceil((title as NSString).size(withAttributes: [.font: NSFont.systemFont(ofSize: 11.5)]).width) + 14)
        let frame = NSRect(x: rect.midX - width / 2, y: rect.maxY - 30, width: width, height: 21)
        Art.shape(frame, 6, fill: .black.withAlphaComponent(0.52))
        Art.label(title, in: frame.insetBy(dx: 1, dy: 3), size: 11.5, color: .white, alignment: .center)
    }

    static func color(_ value: String) -> NSColor? {
        var v = value.trimmingCharacters(in: .whitespacesAndNewlines).replacingOccurrences(of: "#", with: "")
        if v.count == 3 { v = v.map { "\($0)\($0)" }.joined() }
        guard v.count == 6, let hex = UInt32(v, radix: 16) else { return nil }
        return NSColor(rgb: hex)
    }
}
