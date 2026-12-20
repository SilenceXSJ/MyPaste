import Foundation
import ImageIO
import UniformTypeIdentifiers

/// A raw screenshot can be pasted as a file in Finder. Conversely, loading
/// an image file's contents only occurs on an explicit command.
enum ImageFiles {
    private static let extensions: [String: String] = [
        "public.png": "png", "public.tiff": "tiff", "public.jpeg": "jpg", "public.heic": "heic",
        "com.compuserve.gif": "gif", "org.webmproject.webp": "webp",
    ]

    static var directory: URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("local.xsj.MyPaste-images", isDirectory: true)
    }

    static func cleanup(in folder: URL = directory, now: Date = Date()) {
        let fm = FileManager.default
        guard let info = try? folder.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey]),
            info.isDirectory == true, info.isSymbolicLink != true,
            let files = try? fm.contentsOfDirectory(
                at: folder, includingPropertiesForKeys: [.contentModificationDateKey])
        else { return }
        for file in files where file.lastPathComponent.hasPrefix("MyPaste-") {
            guard
                let values = try? file.resourceValues(forKeys: [
                    .isRegularFileKey, .isSymbolicLinkKey, .contentModificationDateKey,
                ]),
                values.isRegularFile == true, values.isSymbolicLink != true,
                let modified = values.contentModificationDate, now.timeIntervalSince(modified) > 86400
            else { continue }
            try? fm.removeItem(at: file)
        }
    }

    static func toFiles(_ data: ClipData, in folder: URL = directory) throws -> ClipData {
        let fm = FileManager.default
        try fm.createDirectory(
            at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let info = try folder.resourceValues(forKeys: [.isSymbolicLinkKey, .isDirectoryKey])
        guard info.isDirectory == true && info.isSymbolicLink != true else { throw Failure("图片临时目录不可用") }
        cleanup(in: folder)
        return try data.map { part in
            guard let (key, bytes) = part.first(where: { extensions[$0.key] != nil }),
                let ext = extensions[key]
            else { throw Failure("未找到可导出的图片") }
            let file = folder.appendingPathComponent("MyPaste-\(UUID().uuidString.prefix(12)).\(ext)")
            try bytes.write(to: file, options: .withoutOverwriting)
            try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
            return [Formats.file: Data(file.absoluteString.utf8)]
        }
    }

    static func isImagePath(_ path: String) -> Bool {
        guard let type = UTType(filenameExtension: (path as NSString).pathExtension) else { return false }
        return extensions[type.identifier] != nil
    }

    static func contents(_ data: ClipData) throws -> ClipData {
        guard data.count == 1, let address = data.first?[Formats.file],
            let file = URL(dataRepresentation: address, relativeTo: nil), file.isFileURL,
            file.host == nil || file.host == "" || file.host == "localhost", isImagePath(file.path)
        else {
            throw Failure("请选择一个本地图片文件")
        }
        let props = try file.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey, .isSymbolicLinkKey])
        guard props.isRegularFile == true, props.isSymbolicLink != true, let size = props.fileSize,
            size <= Formats.maxBytes
        else { throw Failure("请选择 64 MB 以内的图片文件") }
        let handle = try FileHandle(forReadingFrom: file)
        defer { try? handle.close() }
        guard let bytes = try handle.read(upToCount: Formats.maxBytes + 1), bytes.count <= Formats.maxBytes,
            let source = CGImageSourceCreateWithData(bytes as CFData, nil),
            let type = CGImageSourceGetType(source) as String?, extensions[type] != nil
        else {
            throw Failure("无法读取这张图片")
        }
        return [[type: bytes]]
    }
}
