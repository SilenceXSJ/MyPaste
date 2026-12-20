import AppKit
import Carbon.HIToolbox

enum PasteMode { case normal, plain, copy, copyPlain, copyFiles, copyImage }
enum Command {
    case send([Clip], PasteMode)
    case preview(Clip)
    case edit(Clip?)
    case rename(Clip)
    case remove([Clip])
    case addBoard
    case boardMenu(Board, NSView, NSEvent)
    case context([Clip], NSView, NSEvent)
    case menu(NSView)
    case filter(NSView)
    case pause
    case resized(CGFloat)
    case dismiss
    case error(String)
}

final class StripPanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
    var keyAction: ((NSEvent) -> Bool)?
    var flags: ((NSEvent.ModifierFlags) -> Void)?
    override func sendEvent(_ event: NSEvent) {
        if event.type == .flagsChanged { flags?(event.modifierFlags) }
        if event.type == .keyDown, keyAction?(event) == true { return }
        super.sendEvent(event)
    }
}

final class HorizontalScroll: NSScrollView {
    override func scrollWheel(with event: NSEvent) {
        guard let doc = documentView else { return }
        let dx = event.scrollingDeltaX
        let dy = event.scrollingDeltaY
        let change = (abs(dy) > abs(dx) ? dy : dx) * (event.hasPreciseScrollingDeltas ? 1 : 38)
        let left = max(0, min(doc.frame.width - contentSize.width, contentView.bounds.minX - change))
        contentView.scroll(to: NSPoint(x: left, y: 0))
        reflectScrolledClipView(contentView)
    }
    func jump(_ x: CGFloat) {
        guard let doc = documentView else { return }
        let limit = max(0, doc.frame.width - contentSize.width)
        contentView.scroll(to: .init(x: min(max(0, x), limit), y: 0))
        reflectScrolledClipView(contentView)
    }
}

final class Flip: NSView {
    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { true }
}

final class Grip: HoverView {
    var drag: ((CGFloat, Bool) -> Void)?
    override func resetCursorRects() { addCursorRect(bounds, cursor: .resizeUpDown) }
    override func draw(_ dirtyRect: NSRect) {
        Art.shape(
            NSRect(x: bounds.midX - 22, y: 2, width: 44, height: 3), 1.5,
            fill: .labelColor.withAlphaComponent(hovered ? 0.38 : 0.14))
    }
    override func mouseDragged(with event: NSEvent) {
        drag?(NSEvent.mouseLocation.y - (window?.frame.minY ?? 0), false)
    }
    override func mouseUp(with event: NSEvent) { drag?(window?.frame.height ?? 332, true) }
}

final class EmptyView: NSView {
    override var isFlipped: Bool { true }
    var symbol = "doc.on.clipboard"
    var title = ""
    var subtitle = ""
    func set(_ sf: String, _ title: String, _ subtitle: String) {
        self.symbol = sf
        self.title = title
        self.subtitle = subtitle
        needsDisplay = true
        setAccessibilityElement(true)
        setAccessibilityLabel("\(title)  \(subtitle)")
    }

    override func draw(_ dirtyRect: NSRect) {
        let frame = bounds
        let icon = NSRect(x: frame.midX - 23, y: frame.midY - 57, width: 46, height: 46)
        Art.symbol(symbol, in: icon, color: .secondaryLabelColor, size: 34, weight: .regular)
        Art.label(
            title, in: NSRect(x: 0, y: frame.midY - 2, width: frame.width, height: 25), size: 17, weight: .semibold,
            alignment: .center)
        Art.label(
            subtitle, in: NSRect(x: 0, y: frame.midY + 25, width: frame.width, height: 23), size: 13,
            color: .secondaryLabelColor, alignment: .center)
    }
}

@MainActor
final class Strip: NSObject, NSWindowDelegate, NSSearchFieldDelegate {
    private(set) var window = StripPanel(
        contentRect: NSRect(x: 0, y: 0, width: 1100, height: 332),
        styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
    private let base = NSVisualEffectView()
    let root = Flip()
    private let resize = Grip()
    let scroll = HorizontalScroll()
    private let canvas = Flip()
    private let hint = NSTextField(labelWithString: "")
    private let search = NSSearchField()
    private let magnify = Tool("magnifyingglass", tip: "搜索  ⌘F")
    private let filter = Tool("line.3.horizontal.decrease.circle", tip: "按类型、来源和时间筛选")
    private let create = Tool("plus", tip: "新建分类  ⇧⌘N")
    private let more = Tool("ellipsis", tip: "菜单与设置")
    private let pause = Tool("pause.circle", tip: "暂停记录")
    private let empty = EmptyView()
    private var tabs: [Tool] = []
    private(set) var boards: [Board] = []
    private let history: History
    var onCommand: ((Command) -> Void)?
    var locked = false
    private var selection: Set<Int> = []
    private(set) var cursor = 0
    private var anchor = 0
    private(set) var clips: [Clip] = []
    private(set) var count = 0
    private(set) var query = Query()
    private var cells: [Int: ClipCard] = [:]
    private var fetching = false
    private var pendingQuery = false
    private var pendingPaste: (Int?, PasteMode)?
    private var selectEverything = false
    private var revision = 0
    private var searchMode = false
    private var numbers = false
    private var shortcutName = ""
    private var isPaused = false
    private var isDenied = false
    private var destination = ""
    private var request: Task<Void, Never>?
    private var openingCapture: Task<Void, Never>?
    var waitingForCapture: Bool { openingCapture != nil }
    private var startup = false
    var visible: Bool { window.isVisible }
    var height: CGFloat { window.frame.height }
    var selected: [Clip] { selection.sorted().compactMap { clips.indices.contains($0) ? clips[$0] : nil } }
    var current: Clip? { clips.indices.contains(cursor) ? clips[cursor] : nil }
    var innerCard: CGFloat { floor(scroll.frame.height - 26) }
    var stride: CGFloat { innerCard + 20 }
    var shownCells: [ClipCard] { cells.keys.sorted().compactMap { cells[$0] } }
    var field: NSSearchField { search }

    init(history: History) {
        self.history = history
        super.init()
        window.delegate = self
        window.isReleasedWhenClosed = false
        window.isFloatingPanel = true
        window.level = .modalPanel
        window.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        window.hidesOnDeactivate = false
        window.isMovable = false
        window.backgroundColor = .clear
        window.isOpaque = false
        window.hasShadow = true
        window.animationBehavior = .none
        window.acceptsMouseMovedEvents = true
        window.title = "MyPaste"
        base.material = .sidebar
        base.blendingMode = .behindWindow
        base.state = .active
        base.wantsLayer = true
        window.contentView = base
        root.wantsLayer = true
        base.addSubview(root)
        for element in [scroll, empty, hint, magnify, filter, create, more, pause, search, resize] as [NSView] {
            root.addSubview(element)
        }
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = false
        scroll.hasHorizontalScroller = false
        scroll.borderType = .noBorder
        scroll.automaticallyAdjustsContentInsets = false
        scroll.documentView = canvas
        scroll.contentView.postsBoundsChangedNotifications = true
        NotificationCenter.default.addObserver(
            self, selector: #selector(scrolled), name: NSView.boundsDidChangeNotification,
            object: scroll.contentView)
        hint.font = .systemFont(ofSize: 12, weight: .medium)
        hint.textColor = .secondaryLabelColor
        hint.lineBreakMode = .byTruncatingTail
        search.placeholderString = "搜索内容、类型或来源应用"
        search.font = .systemFont(ofSize: 14)
        search.sendsSearchStringImmediately = true
        search.focusRingType = .none
        search.delegate = self
        search.isHidden = true
        magnify.action = { [weak self] in self?.toggleSearch() }
        filter.action = { [weak self] in if let self { onCommand?(.filter(filter)) } }
        create.action = { [weak self] in self?.onCommand?(.addBoard) }
        more.action = { [weak self] in if let self { onCommand?(.menu(more)) } }
        pause.action = { [weak self] in self?.onCommand?(.pause) }
        resize.drag = { [weak self] h, finished in
            guard let self else { return }
            if finished {
                onCommand?(.resized(height))
                return
            }
            var frame = window.frame
            frame.size.height = min(480, max(234, round(h)))
            window.setFrame(frame, display: false)
            layout()
            revealSelection()
        }
        window.keyAction = { [weak self] in self?.handle($0) ?? false }
        window.flags = { [weak self] flags in
            guard let self else { return }
            numbers = flags.contains(.command)
            for cell in cells.values { cell.numbers = numbers }
        }
    }

    func setStatus(paused: Bool, denied: Bool, shortcut: String, destination: String) {
        isPaused = paused
        isDenied = denied
        shortcutName = shortcut
        self.destination = destination
        pause.symbol = paused ? "play.circle.fill" : "pause.circle"
        pause.toolTip = paused ? "恢复记录" : "暂停记录"
        pause.emphasis = paused ? .systemOrange : nil
        status()
        emptyState()
    }

    private func status() {
        if isDenied {
            hint.stringValue = "未允许读取剪贴板"
        } else if isPaused {
            hint.stringValue = "已暂停记录"
        } else if selection.count > 1 {
            hint.stringValue = "已选 \(selection.count) 项"
        } else if query.searching {
            hint.stringValue = "\(count) 个结果"
        } else {
            hint.stringValue = destination
        }
        hint.toolTip = hint.stringValue
    }

    func show(height: CGFloat, animate: Bool = true, after capture: Task<Void, Never>? = nil) {
        guard let screen = NSScreen.underPointer else { return }
        openingCapture = capture
        request?.cancel()
        revision += 1
        searchMode = false
        search.stringValue = ""
        query = Query()
        cursor = 0
        anchor = 0
        selection.removeAll()
        numbers = false
        clips = []
        count = 0
        removeCells()
        let frame = screen.visibleFrame
        let size = NSSize(width: frame.width, height: min(480, max(234, height)))
        window.setFrame(NSRect(origin: frame.origin, size: size), display: false)
        root.frame = NSRect(origin: .zero, size: size)
        rebuildTabs()
        scroll.jump(0)
        startup = true
        empty.isHidden = true
        window.makeKeyAndOrderFront(nil)
        window.makeFirstResponder(root)
        if animate && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            root.layer?.removeAnimation(forKey: "enter")
            let entry = CABasicAnimation(keyPath: "transform.translation.y")
            entry.fromValue = -min(96, height * 0.44)
            entry.toValue = 0
            entry.duration = 0.17
            entry.timingFunction = CAMediaTimingFunction(name: .easeOut)
            root.layer?.add(entry, forKey: "enter")
        }
        refresh(reset: true, boards: true)
    }

    func hide() {
        revision += 1
        request?.cancel()
        openingCapture = nil
        window.orderOut(nil)
        pendingQuery = false
        pendingPaste = nil
        selectEverything = false
        removeCells()
        clips.removeAll()
        count = 0
        selection.removeAll()
        query = Query()
        search.stringValue = ""
        locked = false
    }

    func windowDidResignKey(_ notification: Notification) {
        Task { [weak self] in
            guard let self, visible, !locked, !window.isKeyWindow,
                NSApp.modalWindow == nil
            else { return }
            onCommand?(.dismiss)
        }
    }

    private func layout() {
        root.frame = NSRect(origin: .zero, size: window.frame.size)
        let w = root.bounds.width
        let h = root.bounds.height
        let top: CGFloat = h < 270 ? 47 : 56
        let ty = round((top - 29) / 2) + 1
        resize.frame = .init(x: 0, y: 0, width: w, height: 8)
        scroll.frame = NSRect(x: 0, y: top, width: w, height: h - top)
        empty.frame = scroll.frame.insetBy(dx: 0, dy: 5)
        more.frame = .init(x: w - 48, y: ty, width: 31, height: 29)
        pause.frame = .init(x: w - 84, y: ty, width: 31, height: 29)
        let controls: [Tool] = [magnify] + tabs + [create]
        let total = controls.reduce(CGFloat(0)) { $0 + $1.preferredWidth + 6 } - 6
        let full = min(w - 190, total)
        var x = round((w - full) / 2)
        if searchMode {
            for item in controls { item.isHidden = true }
            let width = min(540, w - 330)
            x = (w - width - 42) / 2
            search.frame = .init(x: x, y: ty - 1, width: width, height: 31)
            filter.frame = .init(x: search.frame.maxX + 8, y: ty, width: 32, height: 29)
        } else {
            let compression = min(1, full / max(1, total))
            for item in controls {
                let width = floor((item.preferredWidth + 6) * compression) - 6
                item.frame = .init(x: x, y: ty, width: max(10, width), height: 29)
                item.isHidden = false
                x += width + 6
            }
            x = magnify.frame.minX
        }
        search.isHidden = !searchMode
        filter.isHidden = !searchMode
        filter.selected = query.filtering
        hint.frame = .init(x: 21, y: ty + 6, width: max(0, min(x - 33, 265)), height: 19)
        adjustCanvas()
    }

    private func rebuildTabs() {
        for tab in tabs { tab.removeFromSuperview() }
        let all = Tool("clock.arrow.circlepath", "剪贴板", tip: "剪贴板历史记录")
        all.action = { [weak self] in self?.chooseBoard(nil) }
        all.selected = query.board == nil
        tabs = [all]
        for board in boards {
            let item = Tool(nil, board.name, tip: board.name)
            item.dot = .init(rgb: board.color)
            item.selected = board.id == query.board
            item.action = { [weak self] in self?.chooseBoard(board.id) }
            item.menuAction = { [weak self, weak item] event in
                if let item { self?.onCommand?(.boardMenu(board, item, event)) }
            }
            tabs.append(item)
        }
        for tab in tabs { root.addSubview(tab) }
        layout()
    }

    func chooseBoard(_ id: ClipID?) {
        query = Query(board: id)
        searchMode = false
        search.stringValue = ""
        window.makeFirstResponder(root)
        rebuildTabs()
        refresh(reset: true)
    }

    private func toggleSearch() {
        if searchMode {
            closeSearch()
            return
        }
        searchMode = true
        layout()
        window.makeFirstResponder(search)
    }

    private func closeSearch() {
        window.makeFirstResponder(root)
        searchMode = false
        search.stringValue = ""
        query = Query(board: query.board)
        layout()
        refresh(reset: true)
    }

    func filterBy(_ new: Query) {
        query = new
        searchMode = true
        layout()
        window.makeFirstResponder(root)
        refresh(reset: true)
    }

    func controlTextDidChange(_ obj: Notification) {
        guard searchMode else { return }
        query.text = search.stringValue
        refresh(reset: true, debounce: true)
    }
    func refresh(reset: Bool = false, boards updateBoards: Bool = false, debounce: Bool = false) {
        guard visible else { return }
        revision += 1
        let token = revision
        pendingQuery = true
        pendingPaste = nil
        selectEverything = false
        let oldID = reset ? nil : current?.id
        request?.cancel()
        fetching = true
        request = Task { [weak self] in
            guard let self else { return }
            do {
                if debounce { try await Task.sleep(for: .milliseconds(60)) }
                // Show the panel immediately, but don't list or paste a stale
                // first card if the shortcut arrived just after a copy.
                if let capture = openingCapture {
                    await capture.value
                    guard !Task.isCancelled, token == revision else { return }
                    openingCapture = nil
                }
                if updateBoards || startup {
                    let fresh = try await history.call(Request(op: "boards")).boards ?? []
                    guard !Task.isCancelled, token == revision else { return }
                    boards = fresh
                    if let id = query.board, !boards.contains(where: { $0.id == id }) { query.board = nil }
                    rebuildTabs()
                }
                let response = try await history.call(Request(op: "list", query: query, offset: 0))
                guard !Task.isCancelled, token == revision else { return }
                let oldCursor = cursor
                removeCells()
                clips = response.cards ?? []
                count = response.count ?? 0
                startup = false
                pendingQuery = false
                if reset {
                    cursor = 0
                } else {
                    cursor = clips.firstIndex(where: { $0.id == oldID }) ?? min(oldCursor, max(0, clips.count - 1))
                }
                anchor = cursor
                selection = clips.isEmpty ? [] : [cursor]
                fetching = false
                if reset { scroll.jump(0) }
                adjustCanvas()
                revealSelection()
                status()
                emptyState()
                if let (number, mode) = pendingPaste {
                    pendingPaste = nil
                    send(mode, at: number)
                }
            } catch {
                guard token == revision, !Task.isCancelled else { return }
                fetching = false
                pendingQuery = false
                pendingPaste = nil
                selectEverything = false
                onCommand?(.error(error.localizedDescription))
            }
        }
    }

    private func moreCards() {
        guard !fetching, clips.count < count else { return }
        let token = revision
        fetching = true
        request = Task { [weak self] in
            guard let self else { return }
            do {
                let page = try await history.call(Request(op: "list", query: query, offset: clips.count))
                guard token == revision, !Task.isCancelled else { return }
                let ids = Set(clips.map(\.id))
                let new = (page.cards ?? []).filter { !ids.contains($0.id) }
                clips.append(contentsOf: new)
                count = new.isEmpty ? clips.count : page.count ?? clips.count
                fetching = false
                adjustCanvas()
                if selectEverything { selectAllCards() }
            } catch {
                guard token == revision, !Task.isCancelled else { return }
                fetching = false
                pendingQuery = false
                pendingPaste = nil
                selectEverything = false
                onCommand?(.error(error.localizedDescription))
            }
        }
    }

    private func emptyState() {
        empty.isHidden = !clips.isEmpty || startup
        guard !empty.isHidden else { return }
        if query.searching {
            empty.set("magnifyingglass", "没有找到匹配的内容", "换一个关键词，或按 Esc 清除筛选")
        } else if query.board != nil {
            empty.set("pin", "这里还没有固定内容", "在剪贴板里右键点按卡片，选择「固定到」")
        } else if isDenied {
            empty.set("lock", "未允许访问剪贴板", "在系统设置中允许 MyPaste 从其他应用粘贴")
        } else if isPaused {
            empty.set("pause.circle", "已暂停记录", "点击右上角的播放按钮，继续记录新复制的内容")
        } else {
            empty.set(
                "doc.on.clipboard", "复制文字或图片，它们就会出现在这里",
                "按 \(shortcutName) 打开历史，按 ← → 选择，回车粘贴")
        }
    }

    private func adjustCanvas() {
        let w = max(scroll.contentSize.width, CGFloat(clips.count) * stride + 24)
        canvas.frame = .init(x: 0, y: 0, width: w, height: scroll.contentSize.height)
        scrolled()
    }

    private func removeCells() {
        for view in cells.values {
            view.previewJob?.cancel()
            view.removeFromSuperview()
        }
        cells.removeAll()
    }

    @objc private func scrolled() {
        guard !clips.isEmpty, stride > 30 else { return }
        let area = scroll.contentView.bounds
        let start = max(0, Int(area.minX / stride) - 1)
        let end = min(clips.count, Int(area.maxX / stride) + 3)
        guard start < end else { return }
        let range = start..<end
        for i in Array(cells.keys) where !range.contains(i) {
            let view = cells.removeValue(forKey: i)
            view?.previewJob?.cancel()
            view?.removeFromSuperview()
        }
        for i in range {
            let item = cells[i] ?? makeCell(i)
            item.frame = NSRect(x: 17 + CGFloat(i) * stride, y: 1, width: innerCard + 10, height: innerCard + 10)
            item.selected = selection.contains(i)
        }
        if end >= clips.count - 8 { moreCards() }
    }

    private func makeCell(_ i: Int) -> ClipCard {
        let clip = clips[i]
        let item = ClipCard(frame: .zero)
        item.clip = clip
        item.number = i + 1
        item.numbers = numbers
        item.setAccessibilityElement(true)
        item.setAccessibilityRole(.button)
        item.setAccessibilityLabel("\(clip.heading)，\(clip.source.name)，\(clip.detail)")
        item.toolTip = "\(clip.source.name) · \(clip.detail)   单击粘贴，⌘ 点按多选，空格预览"
        item.pick = { [weak self, weak item] e in
            guard let self, let item, visible, !locked, !pendingQuery, cells[i] === item,
                clips.indices.contains(i), clips[i].id == clip.id
            else { return }
            window.makeFirstResponder(root)
            let shift = e.modifierFlags.contains(.shift)
            let command = e.modifierFlags.contains(.command)
            if shift && e.clickCount == 2 {
                send(.plain, at: i)
            } else if command || shift {
                select(i, range: shift, toggle: command)
            } else {
                send(.normal, at: i)
            }
        }
        item.activate = { [weak self, weak item] in
            guard let self, let item, visible, !locked, !pendingQuery, cells[i] === item else { return }
            send(.normal, at: i)
        }
        item.openMenu = { [weak self, weak item] event in
            guard let self, let item else { return }
            if !selection.contains(i) { select(i) }
            onCommand?(.context(selected, item, event))
        }
        cells[i] = item
        canvas.addSubview(item)
        if clip.kind.isImage {
            item.previewJob = Task { [weak item, history] in
                let thumbnail = try? await ImagePreview.load(id: clip.id, store: history, limit: 700)
                guard !Task.isCancelled, let item else { return }
                item.preview = thumbnail
                item.displayFailure = thumbnail == nil
            }
        }
        return item
    }

    func select(_ index: Int, range: Bool = false, toggle: Bool = false) {
        guard clips.indices.contains(index) else { return }
        selectEverything = false
        cursor = index
        if range {
            selection = Set(min(anchor, index)...max(anchor, index))
        } else if toggle {
            if selection.contains(index) && selection.count > 1 {
                selection.remove(index)
                cursor = selection.min() ?? index
            } else {
                selection.insert(index)
            }
            anchor = cursor
        } else {
            selection = [index]
            anchor = index
        }
        revealSelection()
        for (i, c) in cells { c.selected = selection.contains(i) }
        status()
    }

    private func revealSelection() {
        guard clips.indices.contains(cursor) else { return }
        let left = CGFloat(cursor) * stride
        let right = left + stride + 24
        let frame = scroll.contentView.bounds
        if left < frame.minX { scroll.jump(left) } else if right > frame.maxX { scroll.jump(right - frame.width) }
        scrolled()
    }

    private func selectAllCards() {
        guard count <= 512 else {
            onCommand?(.error("一次最多选取 512 项，请先搜索或筛选"))
            return
        }
        if clips.count < count {
            selectEverything = true
            moreCards()
            return
        }
        selectEverything = false
        selection = Set(clips.indices)
        for cell in cells.values { cell.selected = true }
        status()
        if let (number, mode) = pendingPaste {
            pendingPaste = nil
            send(mode, at: number)
        }
    }

    private func send(_ mode: PasteMode, at index: Int? = nil) {
        // Return can precede the debounced search result. Wait for its exact
        // generation rather than pasting a selection from the previous query.
        if pendingQuery || selectEverything {
            pendingPaste = (index, mode)
            return
        }
        if let index {
            guard clips.indices.contains(index) else { return }
            select(index)
        }
        if !selected.isEmpty { onCommand?(.send(selected, mode)) }
    }

    func handle(_ e: NSEvent) -> Bool {
        let code = Int(e.keyCode)
        let cmd = e.modifierFlags.contains(.command)
        let shift = e.modifierFlags.contains(.shift)
        let editing = search.currentEditor() as? NSTextView
        if editing?.hasMarkedText() == true { return false }
        if code == kVK_Escape {
            if searchMode { closeSearch() } else { onCommand?(.dismiss) }
            return true
        }
        if cmd && code == kVK_ANSI_F {
            if !searchMode {
                toggleSearch()
            } else if editing == nil {
                window.makeFirstResponder(search)
            } else {
                onCommand?(.filter(filter))
            }
            return true
        }
        if code == kVK_Tab {
            if !searchMode { toggleSearch() } else { window.makeFirstResponder(editing == nil ? search : root) }
            return true
        }
        if code == kVK_Return || code == kVK_ANSI_KeypadEnter {
            if !e.isARepeat { send(shift ? .plain : .normal) }
            return true
        }
        if cmd, let n = Int(e.charactersIgnoringModifiers ?? ""), (1...9).contains(n) {
            if !e.isARepeat { send(shift ? .plain : .normal, at: n - 1) }
            return true
        }
        if let editing {
            if code == kVK_DownArrow {
                window.makeFirstResponder(root)
                return true
            }
            if cmd {
                switch code {
                case kVK_ANSI_A: editing.selectAll(nil)
                case kVK_ANSI_X: editing.cut(nil)
                case kVK_ANSI_C: editing.copy(nil)
                case kVK_ANSI_V: editing.pasteAsPlainText(nil)
                case kVK_ANSI_Z: if shift { editing.undoManager?.redo() } else { editing.undoManager?.undo() }
                default: return false
                }
                return true
            }
            return false
        }
        if pendingQuery
            && (code == kVK_Delete || code == kVK_ForwardDelete || code == kVK_Space || (cmd && code != kVK_ANSI_C))
        {
            return true
        }
        if cmd {
            switch code {
            case kVK_ANSI_A: selectAllCards()
            case kVK_ANSI_C: send(shift ? .copyPlain : .copy)
            case kVK_ANSI_E: if let current { onCommand?(.edit(current)) }
            case kVK_ANSI_R: if let current { onCommand?(.rename(current)) }
            case kVK_ANSI_N: onCommand?(shift ? .addBoard : .edit(nil))
            case kVK_ANSI_W: onCommand?(.dismiss)
            case kVK_ANSI_Comma: onCommand?(.menu(more))
            case kVK_UpArrow: select(0)
            case kVK_DownArrow: select(clips.count - 1)
            case kVK_LeftArrow, kVK_RightArrow, kVK_ANSI_LeftBracket, kVK_ANSI_RightBracket:
                let back = code == kVK_LeftArrow || code == kVK_ANSI_LeftBracket
                let ids: [ClipID?] = [nil] + boards.map { $0.id }
                let idx = ids.firstIndex(of: query.board) ?? 0
                chooseBoard(ids[(idx + ids.count + (back ? -1 : 1)) % ids.count])
            case kVK_Delete, kVK_ForwardDelete: if !selected.isEmpty { onCommand?(.remove(selected)) }
            default: return false
            }
            return true
        }
        switch code {
        case kVK_LeftArrow, kVK_UpArrow: select(max(0, cursor - 1), range: shift)
        case kVK_RightArrow, kVK_DownArrow: select(min(clips.count - 1, cursor + 1), range: shift)
        case kVK_Home: select(0)
        case kVK_End: select(clips.count - 1)
        case kVK_Delete, kVK_ForwardDelete: if !selected.isEmpty { onCommand?(.remove(selected)) }
        case kVK_Space: if let current, !e.isARepeat { onCommand?(.preview(current)) }
        default:
            if let chars = e.characters, !chars.isEmpty, !e.modifierFlags.contains(.control),
                chars.unicodeScalars.allSatisfy({
                    !CharacterSet.controlCharacters.contains($0) && $0.value < 0xF700
                })
            {
                if !searchMode { toggleSearch() } else { window.makeFirstResponder(search) }
                // Route the first key to the native field editor, preserving IME composition.
                if let editor = search.currentEditor() as? NSTextView { editor.keyDown(with: e) }
            } else {
                return false
            }
        }
        return true
    }
}
