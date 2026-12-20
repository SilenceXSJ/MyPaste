import AppKit

enum LocalDrag {
    case clips([ClipID])
    case board(ClipID)
}

extension HoverView {
    static let boardType = NSPasteboard.PasteboardType("local.xsj.MyPaste.pinboard")
    static var dropTypes: [NSPasteboard.PasteboardType] {
        [.string, .URL, .fileURL, .rtf, .html, .rtfd, .color, .pdf, boardType] + Formats.images
    }
    func start(_ drag: LocalDrag, writers: [NSPasteboardItem], event: NSEvent) {
        guard window != nil, !writers.isEmpty else { return }
        moving = drag
        let snapshot = NSImage(size: bounds.size)
        if let rep = bitmapImageRepForCachingDisplay(in: bounds) {
            cacheDisplay(in: bounds, to: rep)
            snapshot.addRepresentation(rep)
        }
        let items = writers.enumerated().map { index, writer in
            let item = NSDraggingItem(pasteboardWriter: writer)
            let d = CGFloat(min(index, 3) * 3)
            item.setDraggingFrame(bounds.offsetBy(dx: d, dy: d), contents: snapshot)
            return item
        }
        beginDraggingSession(with: items, event: event, source: self)
    }
}

enum FileDrag {
    // Finder and browser upload areas want file URLs. Image-aware editors
    // can still use the original representation from the same item.
    static func prepare(_ parts: ClipData, folder: URL = ImageFiles.directory) throws -> ClipData {
        try parts.map { part in
            if part[Formats.file] == nil, Formats.images.contains(where: { part[$0.rawValue] != nil }) {
                let file = try ImageFiles.toFiles([part], in: folder)[0]
                return part.merging(file) { a, _ in a }
            }
            return part
        }
    }
}

extension Strip {
    func connectBoard(_ view: Tool, board: Board) {
        view.beginMove = { [weak self, weak view] event in
            guard let self, let view, !locked, dragEnabled else { return }
            let item = NSPasteboardItem()
            item.setString("board", forType: HoverView.boardType)
            locked = true
            view.start(.board(board.id), writers: [item], event: event)
        }
        view.finishMove = { [weak self] _ in self?.locked = false }
        view.registerForDraggedTypes(HoverView.dropTypes)
        view.acceptMove = { [weak self] move, pb, right in
            guard let self, dragEnabled else { return false }
            if case .board = move {
                guard let i = boards.firstIndex(of: board) else { return false }
                let index = i + (right ? 1 : 0)
                onCommand?(.drop(move, pb, nil, boards.indices.contains(index) ? boards[index].id : nil))
            } else {
                droppingInside = true
                onCommand?(.drop(move, pb, board.id, nil))
            }
            return true
        }
    }

    func connectDrag(_ item: ClipCard, index: Int) {
        item.beginMove = { [weak self, weak item] event in
            guard let self, let item, !locked, dragEnabled, !stackSelection.isEmpty else { return }
            if !stackSelection.contains(where: { $0.id == item.clip.id }) { select(index) }
            let ids = stackSelection.map(\.id)
            guard !ids.isEmpty else { return }
            locked = true
            droppingInside = false
            Task {
                do {
                    let contents = try await history.read(ids)
                    let prepared = try await Task.detached { try FileDrag.prepare(contents) }.value
                    let writers = try Clipboard.writers(prepared, markInternal: false)
                    guard visible, item.window != nil, NSEvent.pressedMouseButtons & 1 != 0 else {
                        locked = false
                        return
                    }
                    item.start(.clips(ids), writers: writers, event: event)
                } catch {
                    locked = false
                    onCommand?(.error(error.localizedDescription))
                }
            }
        }
        item.finishMove = { [weak self] operation in
            guard let self else { return }
            locked = false
            if !operation.isEmpty && !droppingInside { onDragEnd?() }
            droppingInside = false
        }
        guard let b = query.board, !query.searching else { return }
        item.registerForDraggedTypes(HoverView.dropTypes)
        item.acceptMove = { [weak self] move, pb, right in
            guard let self, dragEnabled, let id = itemID(at: index) else { return false }
            if case .board = move { return false }
            droppingInside = true
            onCommand?(.drop(move, pb, b, right ? nextID(index) : id))
            return true
        }
    }
}

extension Controller {
    func dropAllowed(_ source: Source, front: String, types: [[String]]) -> Bool {
        let request = Request(op: "check", settings: settings, source: source, front: front, types: types)
        guard let data = try? JSONEncoder().encode(request) else { return false }
        return String(decoding: data, as: UTF8.self).withCString { mp_drop_allowed($0) }
    }

    // Snapshot a foreign drag while AppKit still owns the drag pasteboard.
    func drop(_ move: LocalDrag?, from board: NSPasteboard, into folder: ClipID?, before: ClipID?) {
        switch move {
        case .board(let id):
            guard folder == nil else { return }
            reorder([id], folder: nil, before: before)
        case .clips(let ids):
            guard let folder else { return }
            reorder(ids, folder: folder, before: before)
        default:
            guard let folder else { return }
            importDrop(board, boardID: folder, before: before)
        }
    }

    func reorder(_ ids: [ClipID], folder: ClipID?, before: ClipID?) {
        perform { [self] in
            try await history.call(Request(op: "reorder", ids: ids, board: folder, before: before))
            strip.refresh(boards: folder == nil)
        }
    }
    func importDrop(_ pb: NSPasteboard, boardID: ClipID?, before: ClipID? = nil) {
        guard !settings.paused else {
            notify("已暂停记录")
            return
        }
        let front =
            demo
            ? Source(name: "拖入", bundle: "local.test")
            : DirectPaste.front()?.clipSource ?? Source(name: "拖入", bundle: "")
        var source = front
        let offered = pb.pasteboardItems?.map { $0.types.map(\.rawValue) } ?? []
        guard (1...512).contains(offered.count), dropAllowed(front, front: front.bundle, types: offered) else {
            return
        }
        if offered.joined().contains(Formats.source.rawValue), let id = pb.string(forType: Formats.source),
            !id.isEmpty, id.count <= 255, id != front.bundle
        {
            source = Source(
                name: NSRunningApplication.runningApplications(withBundleIdentifier: id).first?.localizedName ?? id,
                bundle: id)
            guard dropAllowed(source, front: front.bundle, types: offered) else { return }
        }
        do {
            let parts = try Clipboard.dropContents(pb)
            let currentStack = stack.session
            perform { [self] in
                guard !parts.isEmpty, !settings.paused,
                    try await history.call(
                        Request(op: "check", source: source, front: front.bundle, types: offered)
                    ).allowed == true
                else { return }
                if boardID == nil && (currentStack != stack.session || !stack.active) { return }
                guard
                    let id = try await history.call(
                        Request(op: "capture", source: source, front: front.bundle, time: timestamp()), data: parts
                    ).id
                else { return }
                if let boardID {
                    try await history.call(Request(op: "reorder", ids: [id], board: boardID, before: before))
                } else if currentStack == stack.session && stack.active {
                    try await stack.collect(id)
                }
                strip.refresh()
            }
        } catch { notify(error.localizedDescription) }
    }
}
