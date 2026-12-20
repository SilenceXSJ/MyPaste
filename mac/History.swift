import Foundation

typealias ClipID = Int64
typealias ClipData = [[String: Data]]

struct Failure: LocalizedError, Sendable {
    var errorDescription: String?
    init(_ message: String) { errorDescription = message }
}

func timestamp() -> Int64 { Int64(Date().timeIntervalSince1970 * 1000) }

enum ClipKind: String, Codable, CaseIterable, Sendable {
    case text, rich, link, image, files, color, pdf
    var name: String {
        switch self {
        case .text: "文本"
        case .rich: "富文本"
        case .link: "链接"
        case .image: "图片"
        case .files: "文件"
        case .color: "颜色"
        case .pdf: "PDF"
        }
    }
    var symbol: String {
        switch self {
        case .text: "text.alignleft"
        case .rich: "textformat"
        case .link: "link"
        case .image: "photo"
        case .files: "folder"
        case .color: "paintpalette"
        case .pdf: "doc.richtext"
        }
    }
    var isImage: Bool { self == .image || self == .pdf }
    var editable: Bool { !isImage && self != .files }
}

struct Source: Codable, Equatable, Sendable {
    let name: String
    let bundle: String
    static let local = Source(name: "MyPaste", bundle: "local.xsj.MyPaste")
}

struct Clip: Codable, Equatable, Sendable {
    let id: ClipID
    let kind: ClipKind
    let title: String
    let snippet: String
    let detail: String
    let source: Source
    let copied: Int64
    let board: ClipID?
    var heading: String { title.isEmpty ? kind.name : title }
}

struct Board: Codable, Equatable, Sendable {
    let id: ClipID
    let name: String
    let color: UInt32
}

struct Query: Codable, Equatable, Sendable {
    var board: ClipID?
    var text = ""
    var kind: ClipKind?
    var source: String?
    var since: Int64?
    var filtering: Bool { kind != nil || source != nil || since != nil }
    var searching: Bool { filtering || !text.isEmpty }
}

struct Settings: Codable, Equatable, Sendable {
    var direct: Bool
    var plain: Bool
    var days: Int
    var ignored: [String]
    var pauseUntil: Int64
    var height: Double
    var shortcut: Int
    var sound: Bool
    var doubleClick: Bool
    var hideIcon: Bool
    var keys: [String: UInt32]
    var paused: Bool { pauseUntil < 0 || pauseUntil > timestamp() }

    enum CodingKeys: String, CodingKey {
        case direct, plain, days, ignored, height, shortcut, sound
        case pauseUntil = "pause_until"
        case doubleClick = "double_click"
        case hideIcon = "hide_icon"
        case keys
    }
}

struct Request: Encodable, Sendable {
    let op: String
    var id: ClipID?
    var ids: [ClipID]?
    var board: ClipID?
    var name: String?
    var color: UInt32?
    var title: String?
    var settings: Settings?
    var query: Query?
    var offset: Int?
    var source: Source?
    var front: String?
    var time: Int64?
    var types: [[String]]?
    var plain: Bool?
    var before: ClipID?
}

struct Response: Decodable, Sendable {
    var error: String?
    var id: ClipID?
    var cards: [Clip]?
    var boards: [Board]?
    var sources: [[String]]?
    var count: Int?
    var order: [ClipID]?
    var settings: Settings?
    var allowed: Bool?
    var types: [[String]]?
    var data: ClipData = []

    enum CodingKeys: String, CodingKey {
        case error, id, cards, boards, sources, count, settings, allowed, types
    }
}

private final class CoreHandle {
    let pointer: OpaquePointer
    init(root: URL?) throws {
        var failure: OpaquePointer?
        let opened: OpaquePointer?
        if let path = root?.path {
            opened = path.withCString { mp_open($0, &failure) }
        } else {
            opened = mp_open(nil, &failure)
        }
        guard let opened else {
            defer { mp_free_reply(failure) }
            throw Failure(try Self.decode(failure).error ?? "无法启动本地历史库")
        }
        pointer = opened
    }

    static func decode(_ reply: OpaquePointer?) throws -> Response {
        guard let json = mp_json(reply) else { throw Failure("历史库未返回结果") }
        return try JSONDecoder().decode(Response.self, from: Data(bytes: json, count: strlen(json)))
    }

    deinit { mp_close(pointer) }
}

/// A single owner for the Rust connection. SQLite work and image copies stay
/// off the main actor. Rust owns the reply until all Data instances have copied it.
actor History {
    private let handle: CoreHandle
    init(root: URL?) throws { handle = try CoreHandle(root: root) }

    @discardableResult
    func call(_ input: Request, data: ClipData = []) throws -> Response {
        var request = input
        var retained: [NSData] = []
        if !data.isEmpty {
            request.types = data.map { part in
                let keys = part.keys.sorted()
                for key in keys { if let value = part[key] { retained.append(value as NSData) } }
                return keys
            }
        }
        let json = String(decoding: try JSONEncoder().encode(request), as: UTF8.self)
        let reply = withExtendedLifetime(retained) { objects in
            let views = objects.map { MPBytes(data: $0.bytes, len: $0.length) }
            return json.withCString { text in
                views.withUnsafeBufferPointer { mp_call(handle.pointer, text, $0.baseAddress, $0.count) }
            }
        }
        defer { mp_free_reply(reply) }
        var response = try CoreHandle.decode(reply)
        if let error = response.error { throw Failure(error) }
        if input.op == "list", let count = response.count {
            let buffer = mp_buffer(reply, 0)
            guard buffer.len == count * MemoryLayout<ClipID>.stride else { throw Failure("历史顺序读取不完整") }
            var ids = Array(repeating: ClipID(0), count: count)
            if count > 0 {
                guard let base = buffer.data else { throw Failure("历史顺序读取失败") }
                ids.withUnsafeMutableBytes {
                    $0.copyMemory(from: UnsafeRawBufferPointer(start: base, count: buffer.len))
                }
            }
            response.order = ids
        }
        var index = 0
        for keys in response.types ?? [] {
            var item: [String: Data] = [:]
            for key in keys {
                let buffer = mp_buffer(reply, index)
                guard let bytes = buffer.data, buffer.len > 0 else { throw Failure("剪贴板数据读取不完整") }
                item[key] = Data(bytes: bytes, count: buffer.len)
                index += 1
            }
            response.data.append(item)
        }
        return response
    }

    func settings() throws -> Settings {
        guard let s = try call(Request(op: "settings")).settings else { throw Failure("无法读取偏好设置") }
        return s
    }

    func read(_ ids: [ClipID], plain: Bool = false) async throws -> ClipData {
        let data = try call(Request(op: "get", ids: ids, plain: plain)).data
        if ids.count > 1 && !plain { return try await Rich.compose(data) }
        return data
    }
}
