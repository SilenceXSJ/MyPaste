import AppKit

@main
struct Integration {
    static func expect(_ value: Bool, _ what: String) throws {
        guard value else { throw Failure("FAIL \(what)") }
        print("PASS \(what)")
        fflush(nil)
    }

    @MainActor
    static func testPixels(type: NSBitmapImageRep.FileType) throws -> Data {
        guard
            let bitmap = NSBitmapImageRep(
                bitmapDataPlanes: nil, pixelsWide: 256, pixelsHigh: 128,
                bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 32)
        else { throw Failure("bitmap") }
        guard let base = bitmap.bitmapData else { throw Failure("bitmap data") }
        for y in 0..<128 {
            for x in 0..<256 {
                let pixel = base.advanced(by: bitmap.bytesPerRow * y + x * 4)
                pixel[0] = x >= 128 && y < 64 ? 255 : 0
                pixel[1] = 0
                pixel[2] = x >= 128 && y >= 64 ? 255 : 0
                pixel[3] = x >= 128 ? 255 : 0
            }
        }
        guard let result = bitmap.representation(using: type, properties: [:]) else { throw Failure("encode") }
        return result
    }

    @MainActor static func main() async {
        do {
            if CommandLine.arguments.count == 4 && CommandLine.arguments[1] == "--receive" {
                try receive(CommandLine.arguments[2], type: CommandLine.arguments[3])
                return
            }
            try await exercise()
        } catch {
            print(error.localizedDescription)
            exit(1)
        }
    }

    @MainActor static func receive(_ name: String, type: String) throws {
        _ = NSApplication.shared
        guard name != NSPasteboard.general.name.rawValue else { throw Failure("Test must use a unique pasteboard") }
        let pb = NSPasteboard(name: .init(name))
        if type.hasPrefix("image-file:") {
            let files = pb.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL]
            guard let file = files?.first, let bitmap = NSImage(contentsOf: file)?.representations.first else {
                throw Failure("image URL")
            }
            try expect(
                bitmap.pixelsWide == 256 && bitmap.pixelsHigh == 128,
                "independent recipient reads file URL as an image")
            return
        }
        if type.hasPrefix("files-in:") || type.hasPrefix("files-out:") {
            let folder = URL(
                fileURLWithPath: String(type.split(separator: ":", maxSplits: 1)[1]), isDirectory: true)
            let files = [folder.appendingPathComponent("图 A.png"), folder.appendingPathComponent("B %20.jpeg")]
            if type.hasPrefix("files-in:") {
                for file in files { try Data("sample".utf8).write(to: file) }
                pb.clearContents()
                try expect(pb.writeObjects(files as [NSURL]), "independent file URL writer")
            } else {
                let restored =
                    pb.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL]
                try expect(restored?.map(\.path) == files.map(\.path), "multiple Finder URLs including literal %20")
                let bytes = try (restored ?? []).map { try Data(contentsOf: $0) }
                try expect(
                    bytes == [Data("sample".utf8), Data("sample".utf8)], "recipient can open both local files")
            }
            return
        }
        let view = NSTextView(frame: NSRect(x: 0, y: 0, width: 500, height: 300))
        view.isRichText = true
        view.importsGraphics = true
        guard view.readSelection(from: pb) else { throw Failure("NSTextView rejected \(type)") }
        if type == "html" || type == "rtf" {
            guard let storage = view.textStorage, storage.length > 0,
                let font = storage.attribute(.font, at: 0, effectiveRange: nil) as? NSFont
            else { throw Failure("missing recipient formatting") }
            try expect(
                NSFontManager.shared.traits(of: font).contains(.boldFontMask),
                "independent rich text recipient receives bold \(type)")
        } else if type == "text" {
            try expect(
                view.string == "复制以后\n再粘贴 😀\n  leading spaces  ",
                "independent NSTextView received Chinese, line breaks and emoji")
        } else {
            guard let content = view.textStorage, content.length > 0,
                let attachment = content.attribute(.attachment, at: 0, effectiveRange: nil) as? NSTextAttachment
            else { throw Failure("missing native attachment \(type)") }
            let file = attachment.fileWrapper?.regularFileContents
            let native = file.flatMap(NSImage.init(data:)) ?? attachment.image
            try expect(
                native?.representations.first?.pixelsWide == 256
                    && native?.representations.first?.pixelsHigh == 128,
                "independent NSTextView received \(type) image at source size")
        }
    }

    @MainActor static func verifyRecipient(_ pb: NSPasteboard, _ kind: String) throws {
        let client = Process()
        client.executableURL = Bundle.main.executableURL
        client.arguments = ["--receive", pb.name.rawValue, kind]
        try client.run()
        client.waitUntilExit()
        try expect(client.terminationStatus == 0, "second process for \(kind.split(separator:":")[0])")
    }

    @MainActor static func checkDelivery(_ cb: Clipboard) throws {
        guard CGPreflightPostEventAccess() else {
            print("SKIP test host lacks keyboard event permission")
            return
        }
        let receiver = Process()
        let result = Pipe()
        receiver.executableURL = Bundle.main.executableURL?.deletingLastPathComponent().appendingPathComponent(
            "check-receiver")
        receiver.arguments = [cb.board.name.rawValue]
        receiver.standardOutput = result
        try receiver.run()
        defer { if receiver.isRunning { receiver.terminate() } }
        func receipt(_ response: String) throws {
            let output = result.fileHandleForReading.availableData
            try expect(
                String(decoding: output, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines) == response,
                "isolated receiver \(response)")
        }
        try receipt("ready")
        let id = receiver.processIdentifier
        guard receiver.isRunning else { throw Failure("Receiver stopped") }
        // This child is deliberately not frontmost. Exercise only the real
        // PID-directed event transport here, without activating other apps.
        try cb.write(Formats.textData("MyPaste 接收测试"))
        try expect(DirectPaste.postPaste(to: id), "send ⌘V to isolated text destination")
        try receipt("text-ok")
        try cb.write([["public.png": try testPixels(type: .png)]])
        guard receiver.isRunning else { throw Failure("Receiver stopped") }
        try expect(DirectPaste.postPaste(to: id), "send ⌘V to isolated image destination")
        try receipt("image-ok")
        receiver.waitUntilExit()
        try expect(receiver.terminationStatus == 0, "isolated receiver exit")
    }

    @MainActor static func exercise() async throws {
        _ = NSApplication.shared
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("MyPasteTest-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let db = try History(root: root)
        let pb = NSPasteboard.withUniqueName()
        defer { pb.releaseGlobally() }
        let source = Source(name: "预览", bundle: "com.apple.Preview")
        let cb = Clipboard(board: pb, history: db)
        func send(_ parts: ClipData) throws {
            let objects = try Clipboard.writers(parts, markInternal: false)
            pb.clearContents()
            guard pb.writeObjects(objects) else { throw Failure("写入测试剪贴板失败") }
        }
        func capture(_ parts: ClipData) async throws -> ClipID {
            try send(parts)
            guard let id = try await cb.poll(front: source) else { throw Failure("未记录预期内容") }
            return id
        }
        try expect(try await cb.poll(front: source) == nil, "startup skips old content")
        let text = "复制以后\n再粘贴 😀\n  leading spaces  "
        let id = try await capture(Formats.textData(text))
        try cb.write(try await db.read([id]))
        try expect(pb.string(forType: .string) == text, "UTF-8 / emoji / whitespace round trip")
        try verifyRecipient(pb, "text")
        try expect(try await cb.poll(front: source) == nil, "own write is skipped")
        for (type, file) in [
            (NSPasteboard.PasteboardType.png, NSBitmapImageRep.FileType.png), (.tiff, .tiff),
            (NSPasteboard.PasteboardType("public.jpeg"), .jpeg),
        ] {
            let original = try testPixels(type: file)
            let clip = try await capture([[type.rawValue: original]])
            let image = try await ImagePreview.load(id: clip, store: db, limit: 64)
            try expect(
                image?.width == 256 && image?.height == 128 && image?.image.width == 64,
                "\(type.rawValue) thumbnail and size")
            try cb.write(try await db.read([clip]))
            guard let bytes = pb.data(forType: type) else { throw Failure("no pasted image") }
            try expect(original == bytes, "\(type.rawValue) byte-identical after SQLite and NSPasteboard")
            let rep = NSBitmapImageRep(data: bytes)
            try expect(rep?.pixelsWide == 256 && rep?.pixelsHigh == 128, "\(type.rawValue) full resolution")
            if file != .jpeg {
                try expect(
                    rep?.colorAt(x: 50, y: 20)?.alphaComponent == 0
                        && rep?.colorAt(x: 200, y: 20)?.alphaComponent == 1, "\(type.rawValue) retains alpha")
            }
            try expect(NSImage(pasteboard: pb) != nil, "\(type.rawValue) readable by native image destination")
            try verifyRecipient(pb, type.rawValue)
            let cache = root.appendingPathComponent("image-out")
            let fileParts = try ImageFiles.toFiles(try await db.read([clip]), in: cache)
            try cb.write(fileParts)
            guard let location = fileParts.first?[Formats.file],
                let url = URL(dataRepresentation: location, relativeTo: nil)
            else { throw Failure("no exported file") }
            try expect(try Data(contentsOf: url) == original, "\(type.rawValue) temporary file byte identity")
            try verifyRecipient(pb, "image-file:" + type.rawValue)
            let imageParts = try ImageFiles.contents(fileParts)
            try cb.write(imageParts)
            try expect(pb.data(forType: type) == original, "\(type.rawValue) image file back to original data")
            ImageFiles.cleanup(in: cache, now: Date().addingTimeInterval(86401))
            try expect(!FileManager.default.fileExists(atPath: url.path), "old temporary export cleaned")
        }
        guard
            let large = NSBitmapImageRep(
                bitmapDataPlanes: nil, pixelsWide: 3840, pixelsHigh: 2160,
                bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
                bytesPerRow: 0, bitsPerPixel: 32), let memory = large.bitmapData
        else { throw Failure("4K sample") }
        for row in 0..<2160 {
            memset(memory.advanced(by: row * large.bytesPerRow), Int32(row % 255), large.bytesPerRow)
        }
        guard
            let raw = large.representation(
                using: .tiff, properties: [.compressionMethod: NSBitmapImageRep.TIFFCompression.none.rawValue])
        else { throw Failure("TIFF encoding") }
        let start = Date()
        let big = try await capture([["public.tiff": raw]])
        let thumb = try await ImagePreview.load(id: big, store: db, limit: 640)
        try expect(
            thumb?.width == 3840 && thumb?.height == 2160 && thumb?.image.width == 640,
            "4K TIFF thumbnail uses original dimensions")
        try cb.write(try await db.read([big]))
        try expect(pb.data(forType: .tiff) == raw, "4K TIFF original round trip")
        print("4K sample \(raw.count) bytes · \(Int(Date().timeIntervalSince(start)*1000)) ms")
        let repeats = try await capture([["public.tiff": raw]])
        try expect(big == repeats, "4K image deduplication")
        let png = try testPixels(type: .png)
        let combined = try await capture([
            [
                "public.png": png, "public.tiff": try testPixels(type: .tiff),
                "public.html": Data("<img alt='sample'>".utf8), Formats.text: Data("sample".utf8),
            ]
        ])
        let original = try await db.read([combined])
        try expect(original == [["public.png": png]], "image with HTML, text and TIFF uses a single original PNG")
        guard let native = NSImage(data: png) else { throw Failure("NSImage fixture") }
        pb.clearContents()
        try expect(pb.writeObjects([native]), "native NSImage copy")
        guard let nativeID = try await cb.poll(front: source) else { throw Failure("native image capture") }
        try cb.write(try await db.read([nativeID]))
        try expect(NSImage(pasteboard: pb)?.representations.first?.pixelsWide == 256, "native image restored")
        try verifyRecipient(pb, "NSImage")
        let gif = try testPixels(type: .gif)
        let gifID = try await capture([["com.compuserve.gif": gif]])
        try cb.write(try await db.read([gifID]))
        try expect(pb.data(forType: .init("com.compuserve.gif")) == gif, "GIF original bytes preserved")
        try verifyRecipient(pb, "GIF")
        for i in 0..<120 { _ = try await capture(Formats.textData("连续记录-\(i)")) }
        let head = try await db.call(Request(op: "list", query: Query(text: "连续记录-"), offset: 0))
        let tail = try await db.call(Request(op: "list", query: Query(text: "连续记录-"), offset: 96))
        try expect(
            head.count == 120 && head.cards?.count == 96 && tail.cards?.count == 24,
            "120 captures, complete pagination")
        try expect(
            head.cards?.first?.snippet == "连续记录-119" && tail.cards?.last?.snippet == "连续记录-0",
            "120 captures in expected order")
        let pages = (head.cards ?? []) + (tail.cards ?? [])
        try expect(head.order == pages.map(\.id) && tail.order == head.order, "binary ID order matches both pages")
        let first = try await capture(Formats.textData(text))
        try expect(first == id, "recopy promotes old ID after images")
        let newClip = try await capture(Formats.textData("other text"))
        let rtf = Data(#"{\rtf1\ansi \b native\b0}"#.utf8)
        let rich = try await capture([["public.rtf": rtf, Formats.text: Data("native".utf8)]])
        try cb.write(try await db.read([rich]))
        try expect(
            pb.data(forType: .rtf) == rtf && pb.string(forType: .string) == "native",
            "original RTF and plain representation")
        try verifyRecipient(pb, "rtf")
        try cb.write(try await db.read([rich], plain: true))
        try expect(
            pb.data(forType: .rtf) == nil && pb.string(forType: .string) == "native", "plain paste strips RTF")
        try verifyRecipient(pb, "files-in:" + root.path)
        guard let fileID = try await cb.poll(front: source) else { throw Failure("files not captured") }
        try cb.write(try await db.read([fileID]))
        try verifyRecipient(pb, "files-out:" + root.path)
        let marked: ClipData = [[Formats.text: Data("private".utf8), "org.nspasteboard.ConcealedType": Data([1])]]
        try send(marked)
        try expect(try await cb.poll(front: source) == nil, "concealed content is rejected")
        try send(Formats.textData("private"))
        try expect(
            try await cb.poll(front: Source(name: "Passwords", bundle: "com.apple.Passwords")) == nil, "ignored app"
        )
        cb.paused = true
        try send(Formats.textData("private"))
        cb.paused = false
        try expect(try await cb.poll(front: source) == nil, "resume does not import paused data")
        let privateResults = try await db.call(Request(op: "list", query: Query(text: "private"), offset: 0))
        try expect(privateResults.count == 0, "excluded strings absent from search")
        let chrome = Data(
            #"<span style="font-family: Helvetica; font-size: 18px; font-weight: 700; color: rgb(20, 64, 128); text-decoration: underline">Test 网页</span>"#
                .utf8)
        let webStyle = try await capture([[Rich.html: chrome, Formats.text: Data("Test 网页".utf8)]])
        let normal = try await db.read([webStyle])
        try cb.write(normal)
        try expect(
            pb.data(forType: .html) == chrome && pb.string(forType: .string) == "Test 网页",
            "ordinary paste preserves original HTML byte-for-byte")
        try verifyRecipient(pb, "html")
        try cb.write(try await db.read([webStyle], plain: true))
        try expect(
            pb.data(forType: .html) == nil && pb.string(forType: .string) == "Test 网页",
            "plain paste removes HTML only from outgoing copy")
        try expect(
            try await db.read([webStyle]) == normal, "plain paste leaves the original formatted history intact")
        guard let preview = Rich.styled(normal[0]), preview.length > 0,
            let font = preview.attribute(.font, at: 0, effectiveRange: nil) as? NSFont,
            let color = (preview.attribute(.foregroundColor, at: 0, effectiveRange: nil) as? NSColor)?
                .usingColorSpace(.sRGB)
        else { throw Failure("missing web style") }
        try expect(
            NSFontManager.shared.traits(of: font).contains(.boldFontMask) && font.pointSize == 18
                && color.blueComponent > 0.45
                && preview.attribute(.underlineStyle, at: 0, effectiveRange: nil) != nil,
            "HTML preview preserves inline weight, size, color and underline")
        let mixedStyles =
            #"span style='background-image:url(https://example.org/a); color:#ABC; background:url(x); font-family:"PingFang SC", Arial; font-style:italic; display:none; padding:20px; background-color:rgba(255, 255, 0, 0.5)'"#
        let filtered = Rich.formattingAttribute(mixedStyles[...])
        try expect(
            filtered.contains("color:#ABC") && filtered.contains("font-style:italic")
                && filtered.contains("background-color:rgba") && filtered.contains("PingFang SC")
                && !filtered.contains("url") && !filtered.contains("display") && !filtered.contains("padding"),
            "offline HTML accepts text styles without loading resources or changing layout")
        let merged = try await db.read([webStyle, rich])
        let mergedText = Rich.styled(merged[0])!
        try expect(
            mergedText.attribute(.underlineStyle, at: 0, effectiveRange: nil) != nil
                && mergedText.string.hasSuffix("native"), "merged HTML and RTF keep the first item's underline")
        let onlyHTML = try await capture([[Rich.html: Data("<b>仅有网页格式</b>".utf8)]])
        try expect(
            try await db.call(Request(op: "list", query: Query(text: "仅有网页"), offset: 0)).cards?.first?.id
                == onlyHTML, "HTML-only capture is searchable")
        let styled = try await db.read([onlyHTML, rich])
        let joined = Rich.styled(styled[0])
        try expect(
            joined?.string.contains("仅有网页格式") == true && joined?.string.hasSuffix("native") == true
                && styled[0][Rich.rtf] != nil, "mixed rich selections keep a styled representation")
        let longAddress = "https://example.org/?q=" + String(repeating: "a", count: 800) + "&end=token"
        let web = try await capture(Formats.textData(longAddress))
        try expect(
            Rich.link(try await db.read([web]))?.absoluteString == longAddress,
            "open uses complete link including tail")
        let folder = try await db.call(Request(op: "setBoard", name: "素材", color: 0xFF8833)).id
        try await db.call(Request(op: "pin", ids: [newClip], board: folder))
        try await db.call(Request(op: "clear"))
        let other = try History(root: root)
        try expect(
            try await other.call(Request(op: "list", query: Query(), offset: 0)).count == 0, "clear persists")
        try expect(
            try await other.call(Request(op: "list", query: Query(board: folder), offset: 0)).cards?.map(\.id) == [
                newClip
            ], "reopen retains pin")
        try checkDelivery(cb)
        print("All isolated pasteboard checks passed")
    }
}
