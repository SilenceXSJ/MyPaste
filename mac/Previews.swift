import AppKit
import PDFKit
import QuickLookThumbnailing
import WebKit

@MainActor final class Thumbnails {
    final class Item {
        let picture: ImagePreview
        let title: String?
        init(_ pic: ImagePreview, title: String? = nil) {
            picture = pic
            self.title = title
        }
    }
    private let cache = NSCache<NSNumber, Item>()
    private(set) var renders = 0
    init() {
        cache.countLimit = 96
        cache.totalCostLimit = 64 * 1024 * 1024
    }
    func remove(_ id: ClipID) { cache.removeObject(forKey: NSNumber(value: id)) }
    func clear() { cache.removeAllObjects() }
    func get(_ id: ClipID) -> Item? { cache.object(forKey: NSNumber(value: id)) }
    func save(_ pic: ImagePreview, id: ClipID, title: String? = nil) {
        cache.setObject(
            Item(pic, title: title), forKey: NSNumber(value: id), cost: pic.image.bytesPerRow * pic.image.height)
    }
    func obtain(_ clip: Clip, history: History) async throws -> ImagePreview? {
        if let hit = get(clip.id) { return hit.picture }
        try Task.checkCancellation()
        let result: ImagePreview?
        if clip.kind == .pdf {
            guard let data = try await history.read([clip.id]).first?[NSPasteboard.PasteboardType.pdf.rawValue]
            else { return nil }
            result = await Task.detached { Self.pdf(data) }.value
        } else {
            result = try await ImagePreview.load(id: clip.id, store: history, limit: 700)
        }
        try Task.checkCancellation()
        if let result {
            renders += 1
            save(result, id: clip.id)
        }
        return result
    }
    nonisolated static func pdf(_ data: Data) -> ImagePreview? {
        guard let provider = CGDataProvider(data: data as CFData), let page = CGPDFDocument(provider)?.page(at: 1)
        else { return nil }
        let box = page.getBoxRect(.mediaBox)
        guard box.width > 0, box.height > 0 else { return nil }
        let scale = 700 / max(box.width, box.height)
        let w = Int(box.width * scale)
        let h = Int(box.height * scale)
        guard
            let ctx = CGContext(
                data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0,
                space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)
        else { return nil }
        let rect = CGRect(x: 0, y: 0, width: w, height: h)
        ctx.setFillColor(gray: 1, alpha: 1)
        ctx.fill(rect)
        ctx.concatenate(page.getDrawingTransform(.mediaBox, rect: rect, rotate: 0, preserveAspectRatio: true))
        ctx.drawPDFPage(page)
        guard let image = ctx.makeImage() else { return nil }
        return ImagePreview(image: image, width: w, height: h)
    }
}

extension ClipCard {
    func loadExtra(_ history: History, cache: Thumbnails) {
        let record: Clip = clip
        if record.kind == .link {
            let result = cache.get(record.id)
            pageTitle = result?.title
            preview = result?.picture
            return
        }
        previewJob = Task { [weak self] in
            guard !Task.isCancelled, let parts = try? await history.read([record.id]), !Task.isCancelled else {
                return
            }
            if record.kind == .rich, let first = parts.first, first.values.allSatisfy({ $0.count < 262144 }),
                let text = Rich.styled(first)
            {
                let short = NSMutableAttributedString(
                    attributedString: text.attributedSubstring(
                        from: NSRange(location: 0, length: min(640, text.length))))
                let range = NSRange(location: 0, length: short.length)
                short.enumerateAttribute(.font, in: range) { value, r, _ in
                    guard let font = value as? NSFont else { return }
                    short.addAttribute(
                        .font, value: NSFontManager.shared.convert(font, toSize: min(20, max(12, font.pointSize))),
                        range: r)
                }
                self?.styled = short
                self?.needsDisplay = true
            }
            if record.kind == .files, let file = Rich.files(parts).first,
                (file.host ?? "").isEmpty || file.host == "localhost",
                let info = try? file.resourceValues(forKeys: [
                    .isRegularFileKey, .isUbiquitousItemKey, .isSymbolicLinkKey,
                ]), info.isRegularFile == true, info.isUbiquitousItem != true, info.isSymbolicLink != true
            {
                let request = QLThumbnailGenerator.Request(
                    fileAt: file, size: .init(width: 320, height: 260), scale: 2, representationTypes: .thumbnail)
                if let rep = try? await QLThumbnailGenerator.shared.generateBestRepresentation(for: request),
                    !Task.isCancelled
                {
                    let image = rep.cgImage
                    self?.preview = ImagePreview(image: image, width: image.width, height: image.height)
                }
            }
        }
    }
}

// Web access is opt-in per preview. No cookies, persistent browsing history,
// scripts, custom schemes or background link fetching.
@MainActor final class LinkPreview: NSView, WKNavigationDelegate {
    private var web: WKWebView?
    private let address: URL
    private let clip: Clip
    private let cache: Thumbnails
    private let info = NSTextField(wrappingLabelWithString: "")
    private let button = NSButton()
    init(frame: NSRect, url: URL, clip: Clip, cache: Thumbnails) {
        self.address = url
        self.clip = clip
        self.cache = cache
        super.init(frame: frame)
        let label = NSTextField(labelWithString: url.host ?? "链接")
        label.alignment = .center
        label.font = .systemFont(ofSize: 20, weight: .semibold)
        label.frame = NSRect(x: 16, y: bounds.midY + 39, width: bounds.width - 32, height: 32)
        addSubview(label)
        info.stringValue = url.absoluteString
        info.isSelectable = true
        info.textColor = .secondaryLabelColor
        info.alignment = .center
        info.frame = NSRect(x: 24, y: bounds.midY - 13, width: bounds.width - 48, height: 45)
        addSubview(info)
        button.title = "联网预览网页"
        button.bezelStyle = .rounded
        button.target = self
        button.action = #selector(load)
        button.frame = NSRect(x: bounds.midX - 78, y: bounds.midY - 65, width: 156, height: 34)
        addSubview(button)
    }
    required init?(coder: NSCoder) { nil }
    var loaded: Bool { web != nil }
    @objc func load() {
        let cfg = WKWebViewConfiguration()
        cfg.websiteDataStore = .nonPersistent()
        cfg.defaultWebpagePreferences.allowsContentJavaScript = false
        let browser = WKWebView(frame: bounds, configuration: cfg)
        browser.navigationDelegate = self
        addSubview(browser)
        web = browser
        browser.load(URLRequest(url: address, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 15))
    }
    func webView(
        _ webView: WKWebView, decidePolicyFor action: WKNavigationAction,
        decisionHandler: @escaping @MainActor @Sendable (WKNavigationActionPolicy) -> Void
    ) {
        let allowed = ["http", "https"].contains(action.request.url?.scheme?.lowercased() ?? "")
        decisionHandler(allowed && action.navigationType != .linkActivated ? .allow : .cancel)
    }
    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        let cfg = WKSnapshotConfiguration()
        cfg.snapshotWidth = 320
        webView.takeSnapshot(with: cfg) { [weak self] image, _ in
            guard let self, web != nil, let image = image?.cgImage(forProposedRect: nil, context: nil, hints: nil)
            else { return }
            cache.save(
                ImagePreview(image: image, width: image.width, height: image.height), id: clip.id, title: web?.title
            )
        }
    }
    func webView(
        _ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error
    ) { fail(error) }
    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) { fail(error) }
    private func fail(_ error: Error) {
        close()
        info.stringValue = error.localizedDescription
        button.title = "重试"
    }
    func close() {
        web?.navigationDelegate = nil
        web?.stopLoading()
        web?.removeFromSuperview()
        web = nil
    }
}
