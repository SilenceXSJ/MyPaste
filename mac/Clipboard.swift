import AppKit
import ImageIO
import UniformTypeIdentifiers

enum Formats {
    static let text = NSPasteboard.PasteboardType.string.rawValue
    static let file = NSPasteboard.PasteboardType.fileURL.rawValue
    static let local = NSPasteboard.PasteboardType("local.mypaste.write")
    static let source = NSPasteboard.PasteboardType("org.nspasteboard.source")
    static let images = [UTType.png, .gif, .jpeg, .heic, .webP, .tiff].map {
        NSPasteboard.PasteboardType($0.identifier)
    }
    static let maxBytes = 64 * 1024 * 1024

    static func textData(_ text: String) -> ClipData { [[self.text: Data(text.utf8)]] }
}

extension NSRunningApplication {
    @MainActor var clipSource: Source {
        Source(name: localizedName ?? "Mac", bundle: bundleIdentifier ?? "")
    }
}

struct ImagePreview: Sendable {
    let image: CGImage
    let width: Int
    let height: Int
    var pixels: String { "\(width) × \(height)" }

    // ImageIO can downsample before decoding, so a thumbnail never requires
    // keeping every large original bitmap resident in the strip.
    static func render(_ bytes: Data, limit: Int) -> ImagePreview? {
        let opts = [kCGImageSourceShouldCache: false] as CFDictionary
        guard let source = CGImageSourceCreateWithData(bytes as CFData, opts),
            CGImageSourceGetCount(source) > 0
        else { return nil }
        let info = CGImageSourceCopyPropertiesAtIndex(source, 0, opts) as? [CFString: Any]
        let w = info?[kCGImagePropertyPixelWidth] as? Int ?? 0
        let h = info?[kCGImagePropertyPixelHeight] as? Int ?? 0
        guard w <= 100_000, h <= 100_000, w * h <= 160_000_000 else { return nil }
        let settings: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: limit,
            kCGImageSourceShouldCacheImmediately: true,
        ]
        guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, settings as CFDictionary) else {
            return nil
        }
        let swap = ((info?[kCGImagePropertyOrientation] as? Int) ?? 1) >= 5
        return ImagePreview(
            image: image, width: w == 0 ? image.width : (swap ? h : w),
            height: h == 0 ? image.height : (swap ? w : h))
    }

    static func load(id: ClipID, store: History, limit: Int) async throws -> Self? {
        let result = try await store.call(Request(op: "image", id: id))
        guard let bytes = result.data.first?["image"], !Task.isCancelled else { return nil }
        return autoreleasepool { render(bytes, limit: limit) }
    }
}

@MainActor
final class Clipboard {
    let board: NSPasteboard
    private(set) var lastChange: Int
    private var reading = false
    private var attempts = 0
    private var retrying: Int?
    private let history: History
    var paused = false {
        didSet {
            if paused != oldValue { lastChange = board.changeCount }
        }
    }
    var denied: Bool { board.accessBehavior == .alwaysDeny }

    init(board: NSPasteboard, history: History) {
        self.board = board
        self.history = history
        // Do not import what was on the user's clipboard before launch.
        lastChange = board.changeCount
    }

    // A poll only reads advertised types first. Do not request data promised
    // by password managers, ignored programs, or a previous MyPaste write.
    func poll(front: Source) async throws -> ClipID? {
        let change = board.changeCount
        guard !reading, change != lastChange else { return nil }
        guard !paused && !denied else {
            lastChange = change
            return nil
        }
        reading = true
        defer { reading = false }
        if retrying != change {
            retrying = change
            attempts = 0
        }
        let time = timestamp()
        let types = board.types ?? []
        guard !types.isEmpty else {
            if board.accessBehavior == .ask { lastChange = change } else { retry(change) }
            return nil
        }
        let names = types.map(\.rawValue)
        let accepted = try await history.call(
            Request(op: "check", source: front, front: front.bundle, types: [names]))
        guard change == board.changeCount, change != lastChange, !paused else { return nil }
        guard accepted.allowed == true else {
            lastChange = change
            return nil
        }
        var source = front
        if types.contains(Formats.source), let id = board.string(forType: Formats.source),
            !id.isEmpty, id != front.bundle, id.count <= 255
        {
            source = Source(
                name: NSRunningApplication.runningApplications(withBundleIdentifier: id).first?.localizedName ?? id,
                bundle: id)
            guard
                try await history.call(Request(op: "check", source: source, front: front.bundle, types: [names]))
                    .allowed == true
            else {
                lastChange = change
                return nil
            }
        }
        guard change == board.changeCount, change != lastChange, !paused else { return nil }
        guard let items = board.pasteboardItems, !items.isEmpty else {
            if board.accessBehavior == .ask { lastChange = change } else { retry(change) }
            return nil
        }
        guard items.count <= 512 else {
            lastChange = change
            throw Failure("已跳过超过 512 个项目的复制")
        }
        let offered = items.map { $0.types.map(\.rawValue) }
        if offered.contains(where: { !Set($0).isSubset(of: Set(names)) }) {
            guard
                try await history.call(Request(op: "check", source: source, front: front.bundle, types: offered))
                    .allowed == true
            else {
                lastChange = change
                return nil
            }
        }
        guard change == board.changeCount, change != lastChange, !paused else { return nil }
        let data: ClipData
        do { data = try Self.contents(items, on: board) } catch {
            lastChange = change
            throw error
        }
        guard change == board.changeCount, !paused else { return nil }
        guard !data.isEmpty else {
            if board.accessBehavior == .ask { lastChange = change } else { retry(change) }
            return nil
        }
        let result = try await history.call(
            Request(op: "capture", source: source, front: front.bundle, time: time), data: data)
        if lastChange < change || board.changeCount == change { lastChange = change }
        return result.id
    }

    private func retry(_ change: Int) {
        attempts += 1
        if attempts >= 3 { lastChange = change }
    }

    static func dropContents(_ board: NSPasteboard) throws -> ClipData {
        let items = board.pasteboardItems ?? []
        guard !items.isEmpty, items.count <= 512 else { throw Failure("无法读取拖入的项目") }
        return try contents(items, on: board)
    }
    private static func contents(_ items: [NSPasteboardItem], on board: NSPasteboard) throws -> ClipData {
        var total = 0
        var result: ClipData = []
        for item in items {
            var part: [String: Data] = [:]
            let types = Set(item.types)
            func add(_ type: NSPasteboard.PasteboardType, _ bytes: Data?) throws {
                guard let bytes, !bytes.isEmpty else { return }
                total += bytes.count
                guard total <= Formats.maxBytes else { throw Failure("已跳过超过 64 MB 的复制") }
                part[type.rawValue] = bytes
            }
            // A Finder selection is a list of file references, even if Finder
            // advertises an icon or a TIFF preview alongside each file.
            if types.contains(.fileURL), let string = item.string(forType: .fileURL),
                let url = NSURL(string: string), url.isFileURL
            {
                let value = url.filePathURL?.absoluteString ?? string
                try add(.fileURL, Data(value.utf8))
            } else {
                for format in Formats.images where types.contains(format) {
                    if let data = item.data(forType: format), !data.isEmpty {
                        try add(format, data)
                        break
                    }
                }
                if part.isEmpty, types.contains(.pdf) { try add(.pdf, item.data(forType: .pdf)) }
                if part.isEmpty {
                    for type in [NSPasteboard.PasteboardType.string, .URL] where types.contains(type) {
                        if let value = item.string(forType: type) { try add(type, Data(value.utf8)) }
                    }
                    for type in [NSPasteboard.PasteboardType.rtf, .html, .rtfd, .color] where types.contains(type) {
                        try add(type, item.data(forType: type))
                    }
                    if part[Formats.text] == nil {
                        if let string = Rich.styled(part)?.string {
                            try add(.string, Data(string.utf8))
                        } else if types.contains(.color), let c = NSColor(from: board)?.usingColorSpace(.sRGB) {
                            let hex = String(
                                format: "#%02X%02X%02X", Int(round(c.redComponent * 255)),
                                Int(round(c.greenComponent * 255)), Int(round(c.blueComponent * 255)))
                            try add(.string, Data(hex.utf8))
                        }
                    }
                }
            }
            guard !part.isEmpty else { return [] }
            result.append(part)
        }
        return result
    }

    static func writers(_ parts: ClipData, markInternal: Bool) throws -> [NSPasteboardItem] {
        guard !parts.isEmpty else { throw Failure("没有可复制的内容") }
        return try parts.map { entry in
            let item = NSPasteboardItem()
            guard !entry.isEmpty else { throw Failure("剪贴板项目为空") }
            for (key, bytes) in entry {
                let type = NSPasteboard.PasteboardType(key)
                guard !bytes.isEmpty, item.setData(bytes, forType: type) else { throw Failure("无法准备剪贴板数据") }
            }
            if markInternal { item.setString("1", forType: Formats.local) }
            return item
        }
    }

    @discardableResult
    func write(_ data: ClipData) throws -> Int {
        let objects = try Self.writers(data, markInternal: true)
        board.prepareForNewContents(with: .currentHostOnly)
        guard board.writeObjects(objects) else { throw Failure("系统剪贴板写入失败") }
        lastChange = board.changeCount
        return lastChange
    }
}
