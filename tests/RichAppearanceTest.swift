import AppKit

extension PanelTest {
    // Look for actual glyphs in the text area, excluding the card's border and header.
    private static func hasInk(_ bitmap: NSBitmapImageRep, dark: Bool, area: NSRect? = nil) -> Bool {
        let w = bitmap.pixelsWide
        let h = bitmap.pixelsHigh
        var count = 0
        let box =
            area
            ?? NSRect(
                x: bitmap.size.width / 20, y: bitmap.size.height / 4, width: bitmap.size.width * 0.9,
                height: bitmap.size.height / 2)
        let scaleX = CGFloat(w) / bitmap.size.width
        let scaleY = CGFloat(h) / bitmap.size.height
        for y in Int(box.minY * scaleY)..<min(h, Int(box.maxY * scaleY)) {
            for x in Int(box.minX * scaleX)..<min(w, Int(box.maxX * scaleX)) {
                guard let color = bitmap.colorAt(x: x, y: y)?.usingColorSpace(.sRGB) else { continue }
                let brightness = (color.redComponent + color.greenComponent + color.blueComponent) / 3
                if dark ? brightness > 0.65 : brightness < 0.35 {
                    count += 1
                    if count >= 30 { return true }
                }
            }
        }
        return false
    }

    static func richAppearance(_ c: Controller) async throws {
        let db = c.history
        let source = Source(name: "Google Chrome", bundle: "com.google.Chrome")
        let title = "产品方案 · V1 · 项目评审（初稿）"
        let html = "<span style=\"color:black\">\(title)</span>"
        let data = [[Formats.text: Data(title.utf8), Rich.html: Data(html.utf8)]]
        guard
            let id = try await db.call(
                Request(op: "capture", source: source, front: source.bundle, time: timestamp()), data: data
            ).id,
            let clip = try await db.call(Request(op: "cards", ids: [id])).cards?.first, clip.kind == .rich
        else { throw Failure("rich sample") }
        let frame = NSRect(x: 0, y: 0, width: 260, height: 260)
        let window = NSWindow(contentRect: frame, styleMask: .borderless, backing: .buffered, defer: false)
        let card = ClipCard(frame: frame)
        window.contentView = card
        card.clip = clip
        card.selected = true
        card.numbers = true
        card.number = 1
        window.appearance = NSAppearance(named: .darkAqua)
        card.loadExtra(db, cache: c.strip.thumbnails)
        try await wait("HTML preview") { card.styled != nil }
        let dark = try renderView(card, name: "rich-dark")
        window.appearance = NSAppearance(named: .aqua)
        let light = try renderView(card, name: "rich-light")
        try check(hasInk(dark, dark: true), "black HTML renders legibly on the dark card")
        try check(hasInk(light, dark: false), "same HTML card stays legible after switching to light mode")
        try check(try await db.read([id]) == data, "preview does not change stored HTML or plain text")
        let colored = Data(
            #"<span style="font-size: 17px; color: #174380; font-weight: 700">设计评审</span><br><span style="color: #168760; text-decoration: underline; font-size: 16px">会议纪要</span><br><span style="color: black;background-color:#ffdf73">下周一上午</span>"#
                .utf8)
        guard let styled = Rich.offlineHTML(colored) else { throw Failure("HTML preview") }
        card.styled = RichDisplay.preview(styled, surface: .textBackgroundColor, maxFontSize: 20)
        try renderView(card, name: "rich-style-light")
        window.appearance = NSAppearance(named: .darkAqua)
        try renderView(card, name: "rich-style-dark")
        func rgb(_ ink: NSColor, _ theme: NSAppearance.Name) -> NSColor {
            var resolved: NSColor!
            NSAppearance(named: theme)!.performAsCurrentDrawingAppearance { resolved = ink.usingColorSpace(.sRGB) }
            return resolved
        }
        let blue = card.styled!.attribute(.foregroundColor, at: 0, effectiveRange: nil) as! NSColor
        let darkBlue = rgb(blue, .darkAqua)
        let lightBlue = rgb(blue, .aqua)
        try check(
            darkBlue.blueComponent > darkBlue.redComponent && darkBlue.redComponent > lightBlue.redComponent
                && lightBlue.redComponent < 0.12,
            "dark blue is brightened without losing hue and stays original on light")
        let highlighted =
            card.styled!.attribute(.foregroundColor, at: styled.length - 1, effectiveRange: nil) as! NSColor
        try check(
            rgb(highlighted, .darkAqua).redComponent < 0.1, "black on yellow highlight stays black in dark mode")
        let faint = RichDisplay.ink(
            [.foregroundColor: NSColor.white.withAlphaComponent(0.05)], surface: .textBackgroundColor)
        try check(
            rgb(faint, .darkAqua).alphaComponent > 0.9 && rgb(faint, .aqua).redComponent < 0.1,
            "faint and white foregrounds are readable on both surfaces")
        let original = NSAttributedString(
            string: "Bold 富文本预览",
            attributes: [.font: NSFont.boldSystemFont(ofSize: 14), .foregroundColor: NSColor.black])
        let rtf = try Rich.encode(original)
        let rich = Rich.styled(rtf[0])!
        let inspection = Inspector()
        for editing in [false, true] {
            inspection.show(
                clip: clip, data: rtf, editing: editing, above: c.strip.window, cache: c.strip.thumbnails,
                cancel: {}, save: { _ in }, paste: {})
            defer { inspection.close() }
            guard let editor = inspection.editor else { throw Failure("missing rich text preview") }
            inspection.panel?.appearance = NSAppearance(named: .darkAqua)
            let bitmap = try renderView(editor, name: editing ? "rich-editor" : "rich-inspector")
            let area = NSRect(x: 10, y: 10, width: 190, height: 36)
            try check(
                hasInk(bitmap, dark: true, area: area),
                "black RTF is legible in dark \(editing ? "editor":"preview")")
            guard let storage = editor.textStorage else { throw Failure("missing text storage") }
            let expected = rich.attribute(.foregroundColor, at: 0, effectiveRange: nil) as? NSColor
            let stored = storage.attribute(.foregroundColor, at: 0, effectiveRange: nil) as? NSColor
            try check(
                expected != nil && stored == expected && storage.string == rich.string,
                "display color does not enter text storage")
            if editing {
                editor.insertText("！", replacementRange: NSRange(location: storage.length, length: 0))
                let result = try Rich.encode(storage)
                guard let saved = Rich.styled(result[0]),
                    let font = saved.attribute(.font, at: 0, effectiveRange: nil) as? NSFont
                else { throw Failure("rich save") }
                try check(
                    saved.string == rich.string + "！"
                        && saved.attribute(.foregroundColor, at: 0, effectiveRange: nil) as? NSColor == expected
                        && NSFontManager.shared.traits(of: font).contains(.boldFontMask),
                    "dark editor saves original black and bold after an edit")
            }
        }
        let stack = c.stack
        try stack.add([StackItem(clip: clip, parts: rtf)])
        defer {
            stack.view.appearance = nil
            stack.stop()
        }
        stack.view.appearance = NSAppearance(named: .darkAqua)
        let queue = try renderView(stack.view, name: "rich-queue")
        try check(
            hasInk(queue, dark: true, area: NSRect(x: 56, y: 39, width: 170, height: 22)),
            "black RTF is legible in dark paste stack")
        try check(stack.queue.rows.first?.parts == rtf, "stack retains original RTF")
    }
}
