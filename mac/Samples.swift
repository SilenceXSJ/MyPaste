import AppKit

/// Used exclusively by --demo and the window tests. The fixtures never enter
/// the normal application directory or the general pasteboard.
@MainActor
enum Samples {
    static func populate(_ db: History) async throws {
        let a = try await db.call(Request(op: "setBoard", name: "常用文本", color: 0xF39A24)).id
        let b = try await db.call(Request(op: "setBoard", name: "设计素材", color: 0x3DB76B)).id
        let now = timestamp()
        func add(
            _ data: ClipData, _ name: String, _ bundle: String, _ ago: Int64, _ title: String? = nil,
            _ board: ClipID? = nil
        ) async throws {
            let req = Request(
                op: "capture", source: Source(name: name, bundle: bundle), front: bundle, time: now - ago * 60_000)
            if let id = try await db.call(req, data: data).id {
                if let title { try await db.call(Request(op: "rename", id: id, title: title)) }
                if let board { try await db.call(Request(op: "pin", ids: [id], board: board)) }
            }
        }
        try await add(
            Formats.textData("https://developer.apple.com/documentation/appkit/nspasteboard"), "Safari",
            "com.apple.Safari", 0)
        try await add([["public.png": try landscape()]], "预览", "com.apple.Preview", 3, "远山")
        try await add(
            Formats.textData("周五下午 3 点讨论新版交互。\n\n请带上两张截图，以及一段可以直接复制的说明文字。"), "备忘录", "com.apple.Notes", 8, "设计评审")
        try await add(Formats.textData("#34A895"), "照片", "com.apple.Photos", 12, nil, b)
        try await add(Formats.textData("好的，已收到。\n我整理完会同步给大家。"), "信息", "com.apple.MobileSMS", 23, "常用回复", a)
        try await add(
            Formats.textData("fn main() {\n    println!(\"Hello, Mac!\");\n}"), "Xcode", "com.apple.dt.Xcode", 30)
        try await add(Formats.textData("山海之间\nBetween the mountains and the sea"), "文本编辑", "com.apple.TextEdit", 49)
    }

    static func landscape() throws -> Data {
        let w = 960
        let h = 768
        guard
            let ctx = CGContext(
                data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0,
                space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        else { throw Failure("绘制示例失败") }
        let palette = [0xFFA365, 0xFEDFA5, 0x8CD3D9, 0x629CCB] as [UInt32]
        let gradient = CGGradient(
            colorsSpace: CGColorSpaceCreateDeviceRGB(), colors: palette.map { NSColor(rgb: $0).cgColor } as CFArray,
            locations: [0, 0.3, 0.7, 1])!
        ctx.drawLinearGradient(
            gradient, start: CGPoint(x: 0, y: 160), end: CGPoint(x: 0, y: h), options: [.drawsBeforeStartLocation])
        ctx.setFillColor(NSColor(rgb: 0xFFF4D5).cgColor)
        ctx.fillEllipse(in: CGRect(x: 555, y: 374, width: 154, height: 154))
        let layers: [(UInt32, [CGFloat])] = [
            (0xE89B77, [383, 415, 384, 362, 421, 376, 372, 311, 358, 337, 390, 405, 416, 399, 420, 370, 390]),
            (0xB97575, [341, 338, 364, 354, 372, 316, 327, 297, 291, 306, 345, 363, 340, 352, 315, 375, 375]),
            (0x825A75, [311, 303, 315, 272, 306, 294, 287, 271, 264, 270, 272, 310, 313, 350, 331, 326, 307]),
            (0x3D536A, [267, 236, 243, 244, 253, 232, 218, 215, 210, 219, 235, 253, 253, 294, 275, 263, 282]),
            (0x183D4D, [227, 207, 198, 191, 211, 180, 161, 170, 145, 160, 174, 157, 196, 204, 219, 218, 240]),
            (0x102936, [72, 64, 78, 79, 89, 64, 51, 49, 60, 84, 80, 117, 126, 118, 144, 142, 179]),
        ]
        for (color, points) in layers {
            ctx.beginPath()
            ctx.move(to: .zero)
            for (i, y) in points.enumerated() { ctx.addLine(to: CGPoint(x: CGFloat(i) * 60, y: y)) }
            ctx.addLine(to: CGPoint(x: w, y: 0))
            ctx.closePath()
            ctx.setFillColor(NSColor(rgb: color).cgColor)
            ctx.fillPath()
        }
        guard let image = ctx.makeImage(),
            let png = NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:])
        else { throw Failure("生成示例失败") }
        return png
    }
}
