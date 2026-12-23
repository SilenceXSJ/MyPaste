import AppKit

@MainActor enum Rich {
    static let rtf = NSPasteboard.PasteboardType.rtf.rawValue
    static let html = NSPasteboard.PasteboardType.html.rawValue
    static let rtfd = NSPasteboard.PasteboardType.rtfd.rawValue

    static func files(_ parts: ClipData) -> [URL] {
        parts.compactMap { $0[Formats.file].flatMap { URL(dataRepresentation: $0, relativeTo: nil) } }.filter(
            \.isFileURL)
    }
    static func link(_ data: ClipData) -> URL? {
        guard let part = data.first else { return nil }
        for key in [NSPasteboard.PasteboardType.URL.rawValue, Formats.text] {
            if let bytes = part[key], let string = String(data: bytes, encoding: .utf8),
                let url = URL(string: string.trimmingCharacters(in: .whitespacesAndNewlines)),
                ["http", "https"].contains(url.scheme?.lowercased() ?? ""), url.host != nil
            {
                return url
            }
        }
        return nil
    }

    // Rebuild inline text declarations from a small grammar. Never forward a
    // style attribute verbatim: CSS may contain external images, fonts or imports.
    private static let inlineStyle = try! NSRegularExpression(
        pattern: #"(?i)\sstyle\s*=\s*(?:"([^"]*)"|'([^']*)')"#)
    private static let textStyle = try! NSRegularExpression(
        pattern: #"""
            (?ix) \A (?:
                (?:color|background-color|background):(?:\x23[0-9a-f]{3,8}|[a-z]+|rgba?\([0-9.,%\s/]+\)) |
                font-weight:(?:normal|bold|bolder|lighter|[1-9]00) |
                font-style:(?:normal|italic|oblique) |
                font-size:(?:[0-9]{1,3}(?:\.[0-9]+)?(?:pt|px|em|rem|%)) |
                font-family:[\p{L}\p{N}\x20,'"\-_]+ |
                text-decoration(?:-line)?:(?:none|underline|line-through|underline\s+line-through) |
                text-align:(?:left|right|center|justify|start|end)
            ) \z
            """#)

    static func formattingAttribute(_ tag: Substring) -> String {
        guard tag.utf8.count <= 8192, tag.localizedCaseInsensitiveContains("style") else { return "" }
        let string = String(tag)
        guard let match = inlineStyle.firstMatch(in: string, range: NSRange(string.startIndex..., in: string)),
            let range = Range(match.range(at: 1), in: string) ?? Range(match.range(at: 2), in: string)
        else { return "" }
        let safe = string[range].split(separator: ";").compactMap { item -> String? in
            guard let colon = item.firstIndex(of: ":") else { return nil }
            let key = item[..<colon].trimmingCharacters(in: .whitespacesAndNewlines)
            let value = item[item.index(after: colon)...].trimmingCharacters(in: .whitespacesAndNewlines)
            let rule = "\(key):\(value)"
            guard textStyle.firstMatch(in: rule, range: NSRange(rule.startIndex..., in: rule)) != nil else {
                return nil
            }
            return rule.replacingOccurrences(of: "\"", with: "&quot;")
        }
        return safe.isEmpty ? "" : " style=\"\(safe.joined(separator:";"))\""
    }

    // Only feed local formatting tags to the HTML importer. Never let the
    // clipboard initiate resource loads via styles, images, frames or scripts.
    static func offlineHTML(_ bytes: Data) -> NSAttributedString? {
        guard bytes.count <= 2_000_000, var input = String(data: bytes, encoding: .utf8) else { return nil }
        input = input.replacingOccurrences(
            of: "(?is)<(script|style|head)\\b[^>]*>.*?</\\1\\s*>", with: "", options: .regularExpression)
        let allowed: Set<String> = [
            "b", "strong", "em", "i", "u", "s", "br", "p", "div", "pre", "code", "ul", "ol", "li", "h1", "h2", "h3",
            "blockquote", "sub", "sup", "a", "span", "table", "tr", "td", "th",
        ]
        var output = ""
        let parts = input.split(separator: "<", omittingEmptySubsequences: false)
        for (i, part) in parts.enumerated() {
            guard i > 0, let stop = part.firstIndex(of: ">") else {
                output += (i > 0 ? "&lt;" : "") + part
                continue
            }
            let tag = part[..<stop]
            let close = tag.hasPrefix("/")
            let name = tag.dropFirst(close ? 1 : 0).prefix(while: { $0.isLetter || $0.isNumber }).lowercased()
            if allowed.contains(name) {
                if close {
                    output += "</\(name)>"
                } else {
                    output += "<\(name)"
                    if name == "a",
                        let range = tag.range(
                            of: #"(?i)\bhref\s*=\s*["']https?://[^"'<> ]+["']"#, options: .regularExpression)
                    {
                        output += " " + tag[range]
                    }
                    output += formattingAttribute(tag) + ">"
                }
            }
            output += part[part.index(after: stop)...]
        }
        return try? NSAttributedString(
            data: Data(output.utf8),
            options: [
                .documentType: NSAttributedString.DocumentType.html,
                .characterEncoding: String.Encoding.utf8.rawValue,
            ], documentAttributes: nil)
    }
    static func styled(_ part: [String: Data]) -> NSAttributedString? {
        if let d = part[rtfd], let s = NSAttributedString(rtfd: d, documentAttributes: nil) { return s }
        if let d = part[rtf], let s = NSAttributedString(rtf: d, documentAttributes: nil) { return s }
        if let d = part[html] { return offlineHTML(d) }
        return nil
    }
    static func encode(_ value: NSAttributedString) throws -> ClipData {
        let range = NSRange(location: 0, length: value.length)
        var part = [Formats.text: Data(value.string.utf8)]
        if value.containsAttachments {
            guard let d = value.rtfd(from: range, documentAttributes: [:]) else { throw Failure("无法保存附件") }
            part[rtfd] = d
        } else {
            guard let d = value.rtf(from: range, documentAttributes: [:]) else { throw Failure("无法保存样式") }
            part[rtf] = d
            if let d = try? value.data(
                from: range, documentAttributes: [.documentType: NSAttributedString.DocumentType.html])
            {
                part[html] = d
            }
        }
        guard part.values.reduce(0, { $0 + $1.count }) <= Formats.maxBytes else { throw Failure("富文本超过 64 MB") }
        return [part]
    }
    static func compose(_ parts: ClipData) throws -> ClipData {
        guard parts.count > 1, parts.contains(where: { $0[rtf] != nil || $0[html] != nil || $0[rtfd] != nil }),
            parts.allSatisfy({
                $0[Formats.file] == nil && $0[NSPasteboard.PasteboardType.pdf.rawValue] == nil
                    && $0[NSPasteboard.PasteboardType.color.rawValue] == nil
                    && Set($0.keys).isDisjoint(with: Formats.images.map(\.rawValue))
            })
        else { return parts }
        let full = NSMutableAttributedString()
        for (i, part) in parts.enumerated() {
            if i > 0 { full.append(NSAttributedString(string: "\n")) }
            if let rich = styled(part) {
                full.append(rich)
            } else if let d = part[Formats.text] ?? part[NSPasteboard.PasteboardType.URL.rawValue],
                let s = String(data: d, encoding: .utf8)
            {
                full.append(NSAttributedString(string: s))
            } else {
                return parts
            }
        }
        return try encode(full)
    }
}
