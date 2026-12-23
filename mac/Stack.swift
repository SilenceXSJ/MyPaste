import AppKit
import Carbon.HIToolbox

struct StackItem: Identifiable {
    let id = UUID()
    let clip: Clip
    let parts: ClipData
    var size: Int { parts.reduce(0) { $0 + $1.values.reduce(0) { $0 + $1.count } } }
}

struct StackQueue {
    var rows: [StackItem] = []
    var reversed = false
    var plain = false
    private var undo: [StackItem]?
    var canUndo: Bool { undo != nil }

    mutating func add(_ entries: [StackItem]) throws {
        guard rows.count + entries.count <= 512, (rows + entries).reduce(0, { $0 + $1.size }) <= 256 * 1024 * 1024
        else { throw Failure("队列最多 512 项或 256 MB") }
        undo = nil
        if reversed { rows.append(contentsOf: entries) } else { rows.insert(contentsOf: entries, at: 0) }
    }
    mutating func remove(_ ids: Set<UUID>) {
        guard rows.contains(where: { ids.contains($0.id) }) else { return }
        undo = rows
        rows.removeAll { ids.contains($0.id) }
    }
    mutating func restore() {
        guard let undo else { return }
        rows = undo
        self.undo = nil
    }
    mutating func flip() {
        rows.reverse()
        undo = nil
        reversed.toggle()
    }
    mutating func move(from: Int, to: Int) {
        guard rows.indices.contains(from), (0...rows.count).contains(to) else { return }
        let entry = rows.remove(at: from)
        rows.insert(entry, at: to > from ? to - 1 : to)
        undo = nil
    }
    @MainActor static func output(_ entries: [StackItem], plain: Bool) throws -> ClipData {
        let parts = entries.flatMap(\.parts)
        guard !parts.isEmpty, parts.count <= 512, entries.reduce(0, { $0 + $1.size }) <= Formats.maxBytes else {
            throw Failure("请分批粘贴，每次最多 512 项或 64 MB")
        }
        if (plain || entries.count > 1) && entries.allSatisfy({ $0.clip.kind.editable }) {
            if !plain
                && parts.contains(where: { $0[Rich.rtf] != nil || $0[Rich.html] != nil || $0[Rich.rtfd] != nil })
            {
                return try Rich.compose(parts)
            }
            let strings = parts.compactMap {
                ($0[Formats.text] ?? $0[NSPasteboard.PasteboardType.URL.rawValue]).flatMap {
                    String(data: $0, encoding: .utf8)
                }
            }
            guard strings.count == parts.count else { throw Failure("无法转换为纯文本") }
            return Formats.textData(strings.joined(separator: "\n"))
        }
        if plain {
            return parts.map { part in
                if let data = part[Formats.text] ?? part[NSPasteboard.PasteboardType.URL.rawValue] {
                    return [Formats.text: data]
                }
                return part
            }
        }
        return parts
    }
}

private final class QueuePanel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

@MainActor
final class PasteStack: NSObject, NSTableViewDataSource, NSTableViewDelegate, NSWindowDelegate {
    unowned let owner: Controller
    private(set) var queue = StackQueue()
    private(set) var session = UUID()
    private let pasteKey = GlobalShortcut(signature: 0x4D50_5356)
    private let allKey = GlobalShortcut(signature: 0x4D50_5341)
    private let hint = NSTextField(labelWithString: "")
    private let table = NSTableView()
    private let plain = NSButton(checkboxWithTitle: "纯文本", target: nil, action: nil)
    private let undo = NSButton()
    private let panel = QueuePanel(
        contentRect: NSRect(x: 0, y: 0, width: 356, height: 330),
        styleMask: [.nonactivatingPanel, .titled, .closable, .utilityWindow], backing: .buffered, defer: false)
    private var dragging: UUID?
    private var internalDrop = false
    private var previews: [UUID: NSImage] = [:]
    private var busy = false
    private var sending: Task<Void, Never>?
    var active: Bool { panel.isVisible }
    var view: NSView { panel.contentView! }
    init(_ owner: Controller) {
        self.owner = owner
        super.init()
        panel.title = "连续粘贴"
        panel.isReleasedWhenClosed = false
        panel.isFloatingPanel = true
        panel.becomesKeyOnlyIfNeeded = true
        panel.level = .floating
        panel.hidesOnDeactivate = false
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        panel.delegate = self
        panel.isMovableByWindowBackground = true
        hint.textColor = .secondaryLabelColor
        hint.font = .systemFont(ofSize: 12)
        hint.frame = NSRect(x: 14, y: 299, width: 330, height: 20)
        view.addSubview(hint)
        let scroll = NSScrollView(frame: NSRect(x: 10, y: 48, width: 336, height: 244))
        scroll.hasVerticalScroller = true
        scroll.wantsLayer = true
        scroll.layer?.cornerRadius = 9
        scroll.layer?.masksToBounds = true
        let column = NSTableColumn(identifier: .init("item"))
        column.width = 314
        table.addTableColumn(column)
        table.headerView = nil
        table.rowHeight = 45
        table.usesAlternatingRowBackgroundColors = false
        table.style = .plain
        table.dataSource = self
        table.delegate = self
        table.target = self
        table.doubleAction = #selector(sendRow)
        table.registerForDraggedTypes(HoverView.dropTypes)
        table.setDraggingSourceOperationMask(.copy, forLocal: false)
        table.setDraggingSourceOperationMask([.move, .copy], forLocal: true)
        scroll.documentView = table
        view.addSubview(scroll)
        for (button, name, x, w, action) in [
            (NSButton(), "倒序", 9, 56, #selector(reverseRows)), (undo, "撤销", 68, 56, #selector(restore)),
            (plain, "纯文本", 132, 70, #selector(togglePlain)), (NSButton(), "全部", 205, 59, #selector(sendAll)),
            (NSButton(), "下一条", 269, 78, #selector(sendNext)),
        ] {
            button.frame = NSRect(x: x, y: 10, width: w, height: 29)
            button.title = name
            if button !== plain { button.bezelStyle = .rounded }
            if name == "下一条" { button.bezelColor = .controlAccentColor }
            button.target = self
            button.action = action
            view.addSubview(button)
        }
        pasteKey.onOpen = { [weak self] in self?.sendNext() }
        allKey.onOpen = { [weak self] in self?.sendAll() }
        NSWorkspace.shared.notificationCenter.addObserver(
            self, selector: #selector(updateKeys), name: NSWorkspace.didActivateApplicationNotification, object: nil
        )
    }
    func start() {
        if !active {
            session = UUID()
            if let area = NSScreen.underPointer?.visibleFrame {
                panel.setFrameTopLeftPoint(NSPoint(x: area.maxX - panel.frame.width - 22, y: area.maxY - 34))
            }
            panel.orderFrontRegardless()
            owner.updatePolling()
        }
        refresh()
    }
    func stop(keepUndo: Bool = false) {
        sending?.cancel()
        session = UUID()
        pasteKey.stop()
        allKey.stop()
        panel.orderOut(nil)
        owner.updatePolling()
        previews.removeAll()
        if !keepUndo { queue = StackQueue() }
        table.reloadData()
    }
    func windowShouldClose(_ sender: NSWindow) -> Bool {
        stop()
        return false
    }
    @objc func updateKeys() {
        guard active else { return }
        guard !queue.rows.isEmpty else {
            hint.stringValue = "复制内容或拖入此处，双击一项即可粘贴"
            pasteKey.stop()
            allKey.stop()
            return
        }
        let app = DirectPaste.front()?.bundleIdentifier
        let direct =
            !owner.demo && owner.settings.direct && !owner.strip.visible && owner.preferences?.visible != true
            && !owner.guide.visible
            && app.map { DirectPaste.authorized($0) } == true
        if direct && pasteKey.bind(Binding.paste) {
            let canAll = allKey.bind(Binding.all)
            hint.stringValue = canAll ? "⌘V 依次粘贴   ·   ⌃⌥⌘V 全部粘贴" : "⌘V 依次粘贴   ·   点击「全部」粘贴全部"
        } else {
            pasteKey.stop()
            allKey.stop()
            hint.stringValue = direct ? "快捷键被占用，请双击或点击下一条" : "双击或点「下一条」复制，再按 ⌘V 粘贴"
        }
    }
    func refresh() {
        panel.title = "连续粘贴  ·  \(queue.rows.count) 项"
        table.reloadData()
        plain.state = queue.plain ? .on : .off
        undo.isEnabled = queue.canUndo
        if active { updateKeys() }
    }
    func add(_ entries: [StackItem]) throws {
        guard !entries.isEmpty else { return }
        try queue.add(entries)
        start()
        table.scrollRowToVisible(queue.reversed ? queue.rows.count - 1 : 0)
        let live = Set(queue.rows.map(\.id))
        previews = previews.filter { live.contains($0.key) }
        for entry in entries where entry.clip.kind.isImage {
            Task { [weak self] in
                guard let self,
                    let pic = try? await owner.strip.thumbnails.obtain(entry.clip, history: owner.history),
                    queue.rows.contains(where: { $0.id == entry.id })
                else { return }
                previews[entry.id] = NSImage(
                    cgImage: pic.image, size: NSSize(width: pic.image.width, height: pic.image.height))
                table.reloadData()
            }
        }
    }
    func collect(_ id: ClipID) async throws {
        let token = session
        let card = try await owner.history.call(Request(op: "cards", ids: [id])).cards?.first
        let parts = try await owner.history.read([id])
        guard let card, token == session, active else { return }
        try add([StackItem(clip: card, parts: parts)])
    }
    @objc func restore() {
        guard !busy, queue.canUndo else { return }
        queue.restore()
        start()
    }
    @objc func reverseRows() {
        guard !busy else { return }
        queue.flip()
        refresh()
    }
    @objc func togglePlain() { queue.plain = plain.state == .on }
    @objc private func sendRow() { send(at: table.clickedRow) }
    @objc func sendNext() { send(at: 0) }
    @objc func sendAll() { send(at: 0, all: true) }
    @objc private func remove(_ button: NSButton) {
        guard !busy, queue.rows.indices.contains(button.tag) else { return }
        consume([queue.rows[button.tag].id])
    }
    func consume(_ ids: Set<UUID>) {
        queue.remove(ids)
        if queue.rows.isEmpty { stop(keepUndo: true) } else { refresh() }
    }
    func send(at index: Int, all: Bool = false) {
        guard active, !busy, !owner.isSending, queue.rows.indices.contains(index), !owner.inspector.visible else {
            return
        }
        if owner.strip.visible { owner.dismiss() }
        let target = DirectPaste.front()
        let entries = all ? queue.rows : [queue.rows[index]]
        let token = session
        #if PANEL_TEST
            let direct = owner.settings.direct && owner.testDelivery != nil
        #else
            let direct =
                owner.settings.direct && !owner.demo
                && target?.bundleIdentifier.map { DirectPaste.authorized($0) } == true
        #endif
        let generation = owner.clipboard.board.changeCount
        busy = true
        owner.isSending = true
        sending = owner.perform { [self] in
            defer {
                busy = false
                owner.isSending = false
                sending = nil
            }
            guard !Task.isCancelled else { return }
            var data = try StackQueue.output(entries, plain: queue.plain || owner.settings.plain)
            if direct, target?.bundleIdentifier == "com.apple.finder",
                entries.allSatisfy({ $0.clip.kind == .image })
            {
                let originals = data
                data = try await Task.detached { try ImageFiles.toFiles(originals) }.value
            }
            guard active, token == session, generation == owner.clipboard.board.changeCount else { return }
            let change = try owner.clipboard.write(data)
            if direct {
                let result = await owner.deliver(to: target, generation: change)
                guard token == session else { return }
                if result != .requested {
                    if result == .needsAccess {
                        owner.toast.show("已复制，可按 ⌘V 手动粘贴。队列保留", needsAccess: true)
                    } else {
                        owner.notify("未自动粘贴，已保留队列")
                    }
                    updateKeys()
                    return
                }
            } else {
                owner.notify("已复制，按 ⌘V 粘贴")
            }
            consume(Set(entries.map(\.id)))
        }
    }
    func numberOfRows(in tableView: NSTableView) -> Int { queue.rows.count }
    func tableView(_ tableView: NSTableView, viewFor column: NSTableColumn?, row: Int) -> NSView? {
        let entry = queue.rows[row]
        let cell = NSTableCellView()
        let icon = NSImageView(frame: NSRect(x: 4, y: 6, width: 33, height: 33))
        icon.image =
            previews[entry.id]
            ?? NSImage(systemSymbolName: entry.clip.kind.symbol, accessibilityDescription: entry.clip.kind.name)
        icon.contentTintColor = .controlAccentColor
        cell.addSubview(icon)
        let body = entry.clip.snippet.replacingOccurrences(of: "\n", with: " ")
        let label = NSTextField(labelWithString: body.isEmpty ? entry.clip.heading : body)
        label.lineBreakMode = .byTruncatingTail
        label.frame = NSRect(x: 44, y: 22, width: 229, height: 18)
        if entry.clip.kind == .rich, let part = entry.parts.first, part.values.allSatisfy({ $0.count < 32000 }),
            let text = Rich.styled(part)
        {
            label.attributedStringValue = RichDisplay.preview(
                text, surface: tableView.backgroundColor, maxFontSize: 14)
        }
        cell.addSubview(label)
        let detail = NSTextField(labelWithString: "\(row+1)  ·  \(entry.clip.source.name)  ·  \(entry.clip.detail)")
        detail.textColor = .secondaryLabelColor
        detail.font = .systemFont(ofSize: 11)
        detail.frame = NSRect(x: 44, y: 4, width: 229, height: 16)
        cell.addSubview(detail)
        let remove = NSButton(
            image: NSImage(systemSymbolName: "xmark.circle", accessibilityDescription: "移除")!, target: self,
            action: #selector(remove(_:)))
        remove.tag = row
        remove.isBordered = false
        remove.frame = NSRect(x: 282, y: 9, width: 25, height: 25)
        cell.addSubview(remove)
        return cell
    }
    func tableView(_ tableView: NSTableView, pasteboardWriterForRow row: Int) -> (any NSPasteboardWriting)? {
        let entry = queue.rows[row]
        guard !busy, let data = try? FileDrag.prepare(entry.parts), data.count == 1,
            let writer = try? Clipboard.writers(data, markInternal: false).first
        else { return nil }
        dragging = entry.id
        internalDrop = false
        return writer
    }
    func tableView(
        _ tableView: NSTableView, validateDrop info: any NSDraggingInfo, proposedRow row: Int,
        proposedDropOperation op: NSTableView.DropOperation
    ) -> NSDragOperation {
        table.setDropRow(max(0, row), dropOperation: .above)
        return (info.draggingSource as? NSTableView) === table ? .move : .copy
    }
    func tableView(
        _ tableView: NSTableView, acceptDrop info: any NSDraggingInfo, row: Int,
        dropOperation op: NSTableView.DropOperation
    ) -> Bool {
        guard !busy else { return false }
        if (info.draggingSource as? NSTableView) === table,
            let i = queue.rows.firstIndex(where: { $0.id == dragging })
        {
            internalDrop = true
            queue.move(from: i, to: row)
            refresh()
        } else if let source = info.draggingSource as? HoverView, case .clips(let ids) = source.moving {
            owner.queueClips(ids)
        } else {
            owner.importDrop(info.draggingPasteboard, boardID: nil)
        }
        return true
    }
    func tableView(
        _ tableView: NSTableView, draggingSession session: NSDraggingSession, endedAt screenPoint: NSPoint,
        operation: NSDragOperation
    ) {
        if !internalDrop, !operation.isEmpty, let dragging { consume([dragging]) }
        dragging = nil
    }
}

extension Controller {
    func queueClips(_ ids: [ClipID]) {
        guard !ids.isEmpty, !isSending else { return }
        let token = stack.session
        perform { [self] in
            let clips = try await history.call(Request(op: "cards", ids: ids)).cards ?? []
            var items: [StackItem] = []
            var bytes = 0
            for clip in clips {
                let item = StackItem(clip: clip, parts: try await history.read([clip.id]))
                bytes += item.size
                guard bytes <= 256 * 1024 * 1024 else { throw Failure("所选内容超过 256 MB") }
                items.append(item)
            }
            guard token == stack.session else { return }
            if strip.visible { dismiss() }
            try stack.add(items)
        }
    }
    func activateStack() {
        guard !isSending, !inspector.visible, preferences?.visible != true, !guide.visible else { return }
        if strip.visible {
            queueClips(strip.stackSelection.map(\.id))
            return
        }
        guard !settings.paused else {
            notify("请先恢复记录，或从历史中创建队列")
            return
        }
        let target = DirectPaste.front()
        stack.start()
        guard !demo, settings.direct, let target, let bundle = target.bundleIdentifier,
            DirectPaste.authorized(bundle),
            DirectPaste.front()?.processIdentifier == target.processIdentifier
        else {
            notify("按 ⌘C 复制，内容将加入队列")
            return
        }
        if !DirectPaste.postPaste(to: target.processIdentifier, key: kVK_ANSI_C) { notify("按 ⌘C 复制到队列") }
    }
}
