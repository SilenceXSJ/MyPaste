import AppKit
import Carbon.HIToolbox
import PDFKit
import Quartz

@MainActor
final class Inspector: NSObject, NSWindowDelegate {
    private(set) var panel: StripPanel?
    private var done: (() -> Void)?
    private var commit: ((ClipData) async throws -> Void)?
    private var paste: (() -> Void)?
    private(set) var editor: NSTextView?
    private(set) var web: LinkPreview?
    private(set) var fileView: QLPreviewView?
    private(set) var pdfView: PDFView?
    private var files: [URL] = []
    private var original: ClipData?
    private var dirty = false
    private(set) var isEditing = false
    private var busy = false
    private var pictureTask: Task<Void, Never>?
    private var message: NSTextField?
    var visible: Bool { panel?.isVisible == true }

    func show(
        clip: Clip?, data: ClipData, editing: Bool, above strip: NSPanel, cache: Thumbnails,
        cancel: @escaping () -> Void, save: @escaping (ClipData) async throws -> Void,
        paste: @escaping () -> Void
    ) {
        done = cancel
        commit = save
        self.paste = paste
        isEditing = editing && (clip?.kind.editable ?? true)
        let area = strip.screen?.visibleFrame ?? NSScreen.main?.visibleFrame ?? strip.frame
        let width = min(area.width - 60, 720)
        let height = min(510, max(225, area.maxY - strip.frame.maxY - 69))
        let frame = NSRect(x: area.midX - width / 2, y: strip.frame.maxY + 14, width: width, height: height)
        let window = StripPanel(
            contentRect: frame, styleMask: [.titled, .closable, .nonactivatingPanel],
            backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.hidesOnDeactivate = false
        window.level = NSWindow.Level(rawValue: strip.level.rawValue + 1)
        window.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient]
        window.delegate = self
        window.title = clip.map { "\(isEditing ? "编辑" : "预览") · \($0.heading)" } ?? "新建文本项"
        window.keyAction = { [weak self] event in self?.handle(event) ?? false }
        panel = window
        let root = NSView(frame: NSRect(origin: .zero, size: frame.size))
        window.contentView = root
        let body = NSRect(x: 15, y: 60, width: width - 30, height: height - 74)
        let label = NSTextField(labelWithString: clip.map { "\($0.source.name)  ·  \($0.detail)" } ?? "按 ⌘↩ 保存")
        label.textColor = .secondaryLabelColor
        label.font = .systemFont(ofSize: 12)
        label.frame = NSRect(x: 20, y: 20, width: width - 250, height: 19)
        message = label
        root.addSubview(label)
        let button = NSButton(title: isEditing ? "保存" : "粘贴", target: self, action: #selector(confirm))
        button.bezelStyle = .rounded
        button.frame = .init(x: width - 103, y: 14, width: 86, height: 31)
        button.keyEquivalent = "\r"
        if isEditing { button.keyEquivalentModifierMask = .command }
        root.addSubview(button)
        let cancelButton = NSButton(title: isEditing ? "取消" : "关闭", target: self, action: #selector(close))
        cancelButton.bezelStyle = .rounded
        cancelButton.frame = .init(x: width - 194, y: 14, width: 86, height: 31)
        root.addSubview(cancelButton)

        original = data
        dirty = false
        if !isEditing, clip?.kind == .files, !Rich.files(data).isEmpty {
            files = Rich.files(data)
            let rect = NSRect(x: body.minX, y: body.minY, width: body.width, height: body.height - 35)
            let view = QLPreviewView(frame: rect, style: .normal)!
            root.addSubview(view)
            fileView = view
            let choices = NSPopUpButton(
                frame: NSRect(x: body.minX, y: body.maxY - 32, width: body.width, height: 30))
            for url in files { choices.menu?.addItem(withTitle: url.path, action: nil, keyEquivalent: "") }
            choices.selectItem(at: 0)
            choices.target = self
            choices.action = #selector(switchFile(_:))
            root.addSubview(choices)
            switchFile(choices)
        } else if !isEditing, clip?.kind == .pdf, let bytes = data.first?[NSPasteboard.PasteboardType.pdf.rawValue],
            let doc = PDFDocument(data: bytes)
        {
            let view = PDFView(frame: body)
            view.document = doc
            view.displayMode = .singlePageContinuous
            view.autoScales = true
            root.addSubview(view)
            pdfView = view
        } else if !isEditing, let clip, clip.kind == .link, let url = Rich.link(data) {
            let view = LinkPreview(frame: body, url: url, clip: clip, cache: cache)
            root.addSubview(view)
            web = view
        } else if let clip, clip.kind.isImage {
            let imageView = NSImageView(frame: body)
            imageView.imageScaling = .scaleProportionallyUpOrDown
            root.addSubview(imageView)
            let bytes = data.first?.values.first
            pictureTask = Task { [weak imageView, weak label] in
                guard let bytes else { return }
                let art = await Task.detached(priority: .userInitiated) { ImagePreview.render(bytes, limit: 2400) }
                    .value
                guard !Task.isCancelled else { return }
                if let art {
                    imageView?.image = NSImage(
                        cgImage: art.image, size: .init(width: art.image.width, height: art.image.height))
                    label?.stringValue = "\(clip.source.name)   ·   \(art.pixels)   ·   \(clip.detail)"
                } else {
                    label?.stringValue = "此格式无法预览，仍可粘贴原始内容"
                }
            }
        } else {
            let scroll = NSScrollView(frame: body)
            scroll.hasVerticalScroller = true
            scroll.autohidesScrollers = true
            scroll.borderType = .noBorder
            scroll.wantsLayer = true
            scroll.layer?.cornerRadius = 9
            scroll.layer?.masksToBounds = true
            let view = NSTextView(frame: NSRect(origin: .zero, size: scroll.contentSize))
            view.isEditable = isEditing
            view.isSelectable = true
            view.isRichText = false
            view.allowsUndo = true
            view.isAutomaticQuoteSubstitutionEnabled = false
            view.isAutomaticDashSubstitutionEnabled = false
            view.isAutomaticTextReplacementEnabled = false
            view.font = .systemFont(ofSize: 16)
            view.textColor = .textColor
            view.textContainerInset = .init(width: 13, height: 15)
            view.isVerticallyResizable = true
            view.isHorizontallyResizable = false
            view.autoresizingMask = [.width]
            view.textContainer?.widthTracksTextView = true
            view.textContainer?.containerSize = .init(
                width: scroll.contentSize.width, height: CGFloat.greatestFiniteMagnitude)
            view.string = data.compactMap { item -> String? in
                if let file = item[Formats.file] { return URL(dataRepresentation: file, relativeTo: nil)?.path }
                return (item[Formats.text] ?? item[NSPasteboard.PasteboardType.URL.rawValue]).flatMap {
                    String(data: $0, encoding: .utf8)
                }
            }.joined(separator: "\n")
            if let first = data.first, let rich = Rich.styled(first) {
                view.isRichText = true
                view.layoutManager?.delegate = self
                view.textStorage?.setAttributedString(rich)
                if isEditing { label.stringValue = "保留格式   ·   ⌘B 粗体   ⌘I 斜体   ⌘U 下划线" }
            }
            if isEditing { view.delegate = self }
            scroll.documentView = view
            root.addSubview(scroll)
            editor = view
            window.initialFirstResponder = view
        }
        window.makeKeyAndOrderFront(nil)
        if let editor { window.makeFirstResponder(editor) }
    }

    @objc private func switchFile(_ sender: NSPopUpButton) {
        guard files.indices.contains(sender.indexOfSelectedItem) else { return }
        let url = files[sender.indexOfSelectedItem]
        fileView?.previewItem = url as NSURL
        message?.stringValue =
            FileManager.default.fileExists(atPath: url.path) ? url.lastPathComponent : "原文件已移动或删除"
    }
    private func handle(_ e: NSEvent) -> Bool {
        if editor?.hasMarkedText() == true { return false }
        let cmd = e.modifierFlags.contains(.command)
        if e.keyCode == kVK_Escape || (!isEditing && e.keyCode == kVK_Space) || (cmd && e.keyCode == kVK_ANSI_W) {
            close()
            return true
        }
        if e.keyCode == kVK_Return && (!isEditing || cmd) {
            confirm()
            return true
        }
        if cmd, let editor {
            switch Int(e.keyCode) {
            case kVK_ANSI_A: editor.selectAll(nil)
            case kVK_ANSI_C: editor.copy(nil)
            case kVK_ANSI_V: if isEditing { editor.paste(nil) }
            case kVK_ANSI_B, kVK_ANSI_I:
                if isEditing {
                    editor.isRichText = true
                    let trait: NSFontTraitMask = Int(e.keyCode) == kVK_ANSI_B ? .boldFontMask : .italicFontMask
                    let selection = editor.selectedRange()
                    let font = editor.typingAttributes[.font] as? NSFont ?? editor.font ?? .systemFont(ofSize: 16)
                    let manager = NSFontManager.shared
                    let remove = manager.traits(of: font).contains(trait)
                    let converted =
                        remove
                        ? manager.convert(font, toNotHaveTrait: trait) : manager.convert(font, toHaveTrait: trait)
                    if selection.length == 0 {
                        editor.typingAttributes[.font] = converted
                    } else if editor.shouldChangeText(in: selection, replacementString: nil) {
                        editor.textStorage?.addAttribute(.font, value: converted, range: selection)
                        editor.didChangeText()
                    }
                }
            case kVK_ANSI_U:
                if isEditing {
                    editor.isRichText = true
                    editor.underline(nil)
                }
            case kVK_ANSI_X: if isEditing { editor.cut(nil) }
            case kVK_ANSI_Z:
                if e.modifierFlags.contains(.shift) {
                    editor.undoManager?.redo()
                } else {
                    editor.undoManager?.undo()
                }
            default: return false
            }
            return true
        }
        return false
    }

    @objc private func confirm() {
        guard !busy else { return }
        if !isEditing {
            let action = paste
            close()
            action?()
            return
        }
        guard let body = editor?.string, !body.isEmpty else {
            message?.stringValue = "请填写文本"
            return
        }
        busy = true
        Task {
            do {
                if dirty || original?.isEmpty != false {
                    let value: ClipData
                    if let editor, editor.isRichText, let storage = editor.textStorage {
                        value = try Rich.encode(storage)
                    } else {
                        value = Formats.textData(body)
                    }
                    try await commit?(value)
                }
                busy = false
                close()
            } catch {
                busy = false
                message?.stringValue = error.localizedDescription
                message?.textColor = .systemRed
            }
        }
    }

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        close()
        return false
    }
    @objc func close() {
        guard !busy else { return }
        pictureTask?.cancel()
        original = nil
        editor?.delegate = nil
        web?.close()
        web = nil
        fileView?.close()
        fileView = nil
        files = []
        pdfView = nil
        panel?.orderOut(nil)
        panel = nil
        isEditing = false
        editor = nil
        message = nil
        commit = nil
        paste = nil
        let action = done
        done = nil
        action?()
    }
}

extension Inspector: NSTextViewDelegate {
    func textDidChange(_ notification: Notification) { dirty = true }
}

extension Inspector: NSLayoutManagerDelegate {
    // Temporary drawing attributes never enter the text storage used by copy, edit and save.
    nonisolated func layoutManager(
        _ manager: NSLayoutManager,
        shouldUseTemporaryAttributes attrs: [NSAttributedString.Key: Any],
        forDrawingToScreen toScreen: Bool, atCharacterIndex index: Int, effectiveRange range: NSRangePointer?
    ) -> [NSAttributedString.Key: Any]? {
        guard let storage = manager.textStorage, index < storage.length, let range else { return attrs }
        var run = NSRange()
        let original = storage.attributes(at: index, effectiveRange: &run)
        range.pointee = NSIntersectionRange(range.pointee, run)
        var display = attrs
        if display[.foregroundColor] == nil {
            display[.foregroundColor] = RichDisplay.ink(original, surface: .textBackgroundColor)
        }
        return display
    }
}
