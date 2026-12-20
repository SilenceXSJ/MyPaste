import AppKit
import Carbon.HIToolbox
import PDFKit

extension PanelTest {
    static func exerciseHotkeys(_ c: Controller) async throws {
        let open = GlobalShortcut(signature: 0x5445_5341)
        let stack = GlobalShortcut(signature: 0x5445_5342)
        defer {
            open.stop()
            stack.stop()
        }
        let mods = Binding.command | Binding.option | Binding.control | Binding.shift
        let first = mods | UInt32(kVK_ANSI_J)
        let second = mods | UInt32(kVK_ANSI_K)
        try check(open.bind(first) && stack.bind(second), "two simultaneous custom Carbon registrations")
        var hits = [String]()
        open.onOpen = {
            hits.append("open")
            c.toggle()
        }
        stack.onOpen = { hits.append("stack") }
        func post(_ sig: UInt32) throws {
            var raw: EventRef?
            guard CreateEvent(nil, OSType(kEventClassKeyboard), UInt32(kEventHotKeyPressed), 0, 0, &raw) == noErr,
                let event = raw
            else { throw Failure("create custom hotkey event") }
            defer { ReleaseEvent(event) }
            var id = EventHotKeyID(signature: sig, id: 0)
            guard
                SetEventParameter(
                    event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID),
                    MemoryLayout<EventHotKeyID>.size, &id) == noErr,
                SendEventToEventTarget(event, GetApplicationEventTarget()) == noErr
            else { throw Failure("post local hotkey event") }
        }
        c.dismiss()
        try post(0x5445_5342)
        try post(0x5445_5341)
        try check(
            hits == ["stack", "open"] && c.strip.visible,
            "Carbon routes each event exactly once and opens the panel")
        open.stop()
        try check(stack.bind(first), "released Carbon shortcut can be reassigned")
        try await wait("custom shortcut cards") { c.strip.shownCells.contains { $0.preview != nil } }
    }

    static func advanced(_ c: Controller) async throws {
        let s = c.strip
        let db = c.history
        let board = c.clipboard.board
        c.dismiss()
        try await db.call(Request(op: "clear"))
        let source = Source(name: "验收", bundle: "local.test")
        func add(_ content: ClipData, _ i: Int) async throws -> ClipID {
            guard
                let id = try await db.call(
                    Request(op: "capture", source: source, front: source.bundle, time: Int64(i)), data: content
                ).id
            else { throw Failure("采集失败") }
            return id
        }
        func item(_ id: ClipID) async throws -> Clip {
            guard let card = try await db.call(Request(op: "cards", ids: [id])).cards?.first else {
                throw Failure("读取卡片失败")
            }
            return card
        }
        for i in 1...225 { _ = try await add(Formats.textData("Line \(i)"), i) }
        c.present()
        try await wait("first page") { s.count == 225 && s.clips.count == 96 }
        try key(kVK_DownArrow, "\u{f701}", s, .command)
        try await wait("last page") { s.current?.snippet == "Line 1" }
        try check(s.cursor == 224 && s.clips.count < 225, "jump to final item without fetching intervening pages")
        s.select(130)
        try await wait("middle page") { s.current?.snippet == "Line 95" }
        let id = s.current!.id
        try await db.call(Request(op: "rename", id: id, title: "改名"))
        s.select(131, toggle: true)
        s.refresh()
        try await wait("selection after refresh") { s.selected.count == 2 && s.selected.first?.title == "改名" }
        try check(s.current?.snippet == "Line 94", "refresh preserves selected IDs and cursor across pages")
        try key(kVK_Home, "\u{f729}", s)
        try key(kVK_End, "\u{f72b}", s)
        try key(kVK_Return, "\r", s)
        try await wait("end return") { !s.visible && !c.isSending }
        try check(board.string(forType: .string) == "Line 1", "immediate Return after End sends last item")
        c.present()
        try key(kVK_End, "\u{f72b}", s)
        try key(kVK_Return, "\r", s)
        try await wait("end during opening") { !s.visible && !c.isSending }
        try check(
            board.string(forType: .string) == "Line 2",
            "End and Return while opening use the new order after previous paste promotion")
        let a = try await db.call(Request(op: "setBoard", name: "卡片 A", color: 0x22AAFF)).id!
        let b = try await db.call(Request(op: "setBoard", name: "卡片 B", color: 0xFF22AA)).id!
        let one = try await add(Formats.textData("甲"), 500)
        let two = try await add(Formats.textData("乙"), 501)
        let origin = try await item(one)
        try await db.call(Request(op: "pin", ids: [one, two], board: a))
        c.present()
        try await wait("boards ready") { s.boards.contains(where: { $0.id == b }) }
        s.chooseBoard(a)
        try await wait("choose board") { s.count == 2 && s.current?.id == one }
        s.dragEnabled = true
        func tab(_ title: String) -> Tool? {
            s.root.subviews.compactMap { $0 as? Tool }.first { $0.title == title }
        }
        try check(
            s.shownCells.first { $0.clip.id == one }?.acceptMove?(.clips([two]), board, false) == true,
            "card accepts an internal drag on its left edge")
        try await wait("drop reorder") { s.current?.id == one && s.cursor == 1 }
        try check(s.clips.map(\.id) == [two, one], "drop to reorder pinboard items")
        try check(tab("卡片 A")?.acceptMove?(.board(b), board, false) == true, "tab receives board reorder")
        try await wait("tab reorder") { s.boards.last?.id == a }
        try check(s.boards.dropLast().last?.id == b, "board order persists after reload")
        try check(
            tab("卡片 B")?.acceptMove?(.clips([two]), board, false) == true, "tab receives cards from another board")
        s.dragEnabled = false
        try await wait("move between boards") { s.count == 1 }
        s.filterBy(Query(board: a, text: "乙"))
        try await wait("board-scoped filtering") { s.count == 0 }
        try check(s.query.board == a, "no cross-board search leak")
        let foreign = NSPasteboard.withUniqueName()
        defer { foreign.releaseGlobally() }
        foreign.clearContents()
        foreign.setString("外部拖入", forType: .string)
        let passwordSource = Source(name: "密码", bundle: "com.apple.Passwords")
        try check(
            !c.dropAllowed(passwordSource, front: source.bundle, types: [[Formats.text]])
                && !c.dropAllowed(
                    source, front: source.bundle, types: [[Formats.text, "com.apple.is-remote-clipboard"]]),
            "drop preflight rejects password sources and protected representations")
        c.importDrop(foreign, boardID: a, before: one)
        s.chooseBoard(a)
        try await wait("drag into pinboard") { s.count == 2 && s.clips.first?.snippet == "外部拖入" }
        try check(s.clips.last?.id == one, "foreign named pasteboard drop inserts before target")
        c.dismiss()

        let png = try Samples.landscape()
        let pic = try await add([["public.png": png]], 502)
        let picCard = try await item(pic)
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("MyPaste-check-\(UUID())")
        defer { try? FileManager.default.removeItem(at: tmp) }
        let drag = try FileDrag.prepare([["public.png": png]], folder: tmp)
        let file = Rich.files(drag)[0]
        let original = try Data(contentsOf: file)
        try check(drag[0]["public.png"] == png && original == png, "Finder drag exposes original bytes and URL")
        foreign.clearContents()
        let written = foreign.writeObjects(try Clipboard.writers(drag, markInternal: false))
        try check(
            written && foreign.data(forType: .png) == png
                && (foreign.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true])?.count
                    == 1),
            "real pasteboard consumes both file and image drag representations")
        s.thumbnails.clear()
        let initial = s.thumbnails.renders
        let first = try await s.thumbnails.obtain(picCard, history: db)
        let next = try await s.thumbnails.obtain(picCard, history: db)
        try check(
            first?.image === next?.image && s.thumbnails.renders == initial + 1,
            "second thumbnail reuses the same bitmap")
        c.settings.doubleClick = true
        c.settings.height = 186
        c.savePreferences()
        c.present()
        try await wait("compact ready") { s.visible && s.shownCells.count > 2 }
        try render(s, name: "compact")
        try check(s.height == 186 && s.innerCard < 158, "compact panel suppresses color headers")
        let second = s.shownCells[1]
        try click(second)
        try check(
            s.visible && s.current == second.clip && !c.isSending, "double-click mode single click selects only")
        try click(second, count: 2)
        try await wait("double click action") { !s.visible && !c.isSending }
        let settings = try await db.settings()
        try check(
            settings.doubleClick && settings.height == 186, "double-click preference and compact height persist")
        c.settings.height = 332
        c.settings.doubleClick = false
        try c.setBinding("next", UInt32(kVK_ANSI_J) | Binding.control)
        do {
            try c.setBinding("previous", UInt32(kVK_ANSI_J) | Binding.control)
            throw Failure("accepted a duplicate")
        } catch let error as Failure {
            try check(error.localizedDescription.contains("未占用"), "duplicate custom shortcut rejected")
        }
        c.present()
        try await wait("custom binding panel") { s.count > 2 }
        try key(kVK_ANSI_J, "j", s, .control)
        try await wait("custom shortcut") { s.query.board != nil && s.count == 1 }
        try check(s.query.board == s.boards.first?.id, "custom next pinboard shortcut")
        c.dismiss()
        let unmodified = board.changeCount
        c.showPreferences()
        guard let prefs = c.preferences else { throw Failure("no settings") }
        for i in 0...2 {
            prefs.showTab(i)
            try renderView(prefs.view, name: "prefs\(i)")
        }
        try check(
            prefs.visible && board.changeCount == unmodified,
            "three preferences tabs open without changing clipboard")
        prefs.close()

        let fileID = try await add([[Formats.file: Data(file.absoluteString.utf8)]], 510)
        c.present()
        try await wait("preview ready") { s.count > 2 }
        c.inspect(try await item(fileID), editing: false)
        try await wait("quick look") { c.inspector.fileView != nil }
        try check(
            c.inspector.fileView?.previewItem?.previewItemURL == file, "Quick Look gets the untruncated file URL")
        c.inspector.close()
        let pdf = PDFDocument()
        for _ in 0...1 { pdf.insert(PDFPage(image: NSImage(data: png)!)!, at: 0) }
        let bytes = pdf.dataRepresentation()!
        let pdfID = try await add([[NSPasteboard.PasteboardType.pdf.rawValue: bytes]], 511)
        c.inspect(try await item(pdfID), editing: false)
        try await wait("pdf preview") { c.inspector.pdfView != nil }
        try check(
            c.inspector.pdfView?.document?.pageCount == 2 && Thumbnails.pdf(bytes) != nil,
            "PDFKit preserves both pages and renders a card")
        c.inspector.close()
        let url = ProcessInfo.processInfo.environment["MYPASTE_LOCAL_TEST"] ?? "https://example.invalid/test"
        let linkID = try await add(Formats.textData(url), 512)
        c.inspect(try await item(linkID), editing: false)
        try await wait("link preview") { c.inspector.web != nil }
        try check(c.inspector.web?.loaded == false, "link preview waits for explicit network action")
        if url.hasPrefix("http://127.0.0.1:") {
            c.inspector.web?.load()
            try await wait("local web preview") { s.thumbnails.get(linkID)?.title == "MyPaste Web Fixture" }
            try check(
                s.thumbnails.get(linkID)?.picture.image.width ?? 0 > 0,
                "local WebKit returns a title and image preview")
        } else {
            print("SKIP web loading without local fixture")
        }
        c.inspector.close()

        let rich = try Rich.encode(
            NSAttributedString(string: "粗体文本", attributes: [.font: NSFont.boldSystemFont(ofSize: 17)]))
        let styled = try await add(rich, 513)
        c.inspect(try await item(styled), editing: true)
        try await wait("edit styled text") { c.inspector.editor?.isRichText == true }
        let editor = c.inspector.editor!
        editor.insertText("！", replacementRange: NSRange(location: 4, length: 0))
        let panel = c.inspector.panel!
        let save = NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: .command, timestamp: 0,
            windowNumber: panel.windowNumber, context: nil, characters: "\r", charactersIgnoringModifiers: "\r",
            isARepeat: false, keyCode: UInt16(kVK_Return))!
        panel.sendEvent(save)
        try await wait("save styled text") { !c.inspector.visible }
        let updated = try await db.read([styled])
        let attr = Rich.styled(updated[0])!
        let font = attr.attribute(.font, at: 0, effectiveRange: nil) as! NSFont
        try check(
            attr.string == "粗体文本！" && NSFontManager.shared.traits(of: font).contains(.boldFontMask),
            "editing keeps the original bold run")
        c.dismiss()
        try await stackWorkflows(c, first: origin, second: try await item(two))
        var last: ClipID?
        for i in 0..<30 {
            last = try await db.call(Request(op: "setBoard", name: "更多分类测试 \(i)", color: 0x224466)).id
        }
        c.present()
        try await wait("overflow boards") { s.boards.last?.id == last }
        s.chooseBoard(last)
        try await wait("active overflow board") { s.count == 0 }
        let tools = s.root.subviews.compactMap { $0 as? Tool }.filter { !$0.isHidden }
        try check(
            tools.contains { $0.toolTip == "全部分类" }
                && tools.contains { $0.title == "更多分类测试 29" && $0.selected && $0.frame.width > 70 },
            "overflow keeps active board and menu visible")
        c.dismiss()
    }

    static func stackWorkflows(_ c: Controller, first: Clip, second: Clip) async throws {
        let stack = c.stack
        let board = c.clipboard.board
        let a = StackItem(clip: first, parts: Formats.textData("甲"))
        let b = StackItem(clip: second, parts: Formats.textData("乙"))
        c.queueClips([first.id, second.id])
        try await wait("queue from selection") { stack.queue.rows.count == 2 }
        try check(
            stack.queue.rows.map(\.clip.id) == [first.id, second.id] && stack.active,
            "stack from history preserves visible order")
        stack.reverseRows()
        try check(stack.queue.rows.first?.clip.id == second.id, "reverse stack")
        stack.consume([stack.queue.rows[0].id])
        stack.restore()
        try check(stack.queue.rows.count == 2, "undo restores removed stack item")
        stack.stop()
        stack.start()
        for n in 1...2 {
            board.clearContents()
            board.setString("连续复制", forType: .string)
            try await wait("stack collects duplicate \(n)") { stack.queue.rows.count == n }
        }
        try check(
            stack.queue.rows[0].clip.id == stack.queue.rows[1].clip.id
                && stack.queue.rows[0].id != stack.queue.rows[1].id,
            "duplicate copies have independent queue positions")
        stack.stop()
        var sample = StackQueue()
        try sample.add([a, b])
        sample.move(from: 0, to: 2)
        try check(sample.rows.map(\.id) == [b.id, a.id], "drag reorders queue")
        let rich = try Rich.encode(
            NSAttributedString(string: "格式", attributes: [.font: NSFont.boldSystemFont(ofSize: 16)]))
        let plain = try StackQueue.output([StackItem(clip: first, parts: rich)], plain: true)
        try check(plain == Formats.textData("格式"), "stack plain mode strips formatting")
        try stack.add([a, b])
        try renderView(stack.view, name: "stack")
        c.testDelivery = { _, _ in .needsAccess }
        stack.sendNext()
        try await wait("stack access denial") { !c.isSending }
        try check(stack.queue.rows.count == 2, "missing authorization retains queue")
        c.testDelivery = { _, _ in .lostFocus }
        stack.sendNext()
        try await wait("stack lost focus") { !c.isSending }
        try check(stack.queue.rows.count == 2, "lost focus retains queue")
        var started = false
        var posted = false
        c.testDelivery = { _, _ in
            started = true
            do { try await Task.sleep(for: .milliseconds(200)) } catch { return .lostFocus }
            posted = true
            return .requested
        }
        stack.sendNext()
        try await wait("pending stack delivery") { started }
        stack.stop()
        try await wait("cancel pending stack delivery") { !c.isSending }
        try check(!posted && !stack.active, "closing the queue cancels delayed paste")
        try stack.add([a, b])
        c.testDelivery = nil
        stack.send(at: 1)
        try await wait("out of turn") { !c.isSending }
        try check(
            board.string(forType: .string) == "乙" && stack.queue.rows.count == 1,
            "manual out-of-turn copy consumes one")
        stack.stop()
        guard CGPreflightPostEventAccess() else {
            print("SKIP stack receiver without host event permission")
            return
        }
        let receiver = Process()
        let pipe = Pipe()
        receiver.executableURL = Bundle.main.executableURL!.deletingLastPathComponent().appendingPathComponent(
            "check-receiver")
        receiver.arguments = [board.name.rawValue, "--stack"]
        receiver.standardOutput = pipe
        try receiver.run()
        defer {
            c.testDelivery = nil
            if receiver.isRunning { receiver.terminate() }
        }
        func receipt(_ expected: String) throws {
            let msg = String(decoding: pipe.fileHandleForReading.availableData, as: UTF8.self).trimmingCharacters(
                in: .whitespacesAndNewlines)
            try check(msg == expected, "independent receiver \(expected)")
        }
        try receipt("ready")
        let pid = receiver.processIdentifier
        c.testDelivery = { change, pb in
            await DirectPaste.deliver(
                pid: pid, generation: change, board: pb, frontPID: { pid }, active: { receiver.isRunning },
                allowed: { CGPreflightPostEventAccess() })
        }
        try stack.add([
            a, b, StackItem(clip: second, parts: b.parts), StackItem(clip: first, parts: Formats.textData("丙")),
            StackItem(clip: first, parts: Formats.textData("丁")),
        ])
        for i in 1...4 {
            if i == 4 { stack.sendAll() } else { stack.sendNext() }
            try await wait("stack paste \(i)") { !c.isSending }
            try receipt("stack-\(i)")
        }
        receiver.waitUntilExit()
        try check(
            !stack.active && receiver.terminationStatus == 0,
            "last item closes panel and recipient gets correct order including duplicates and Paste All")
        stack.restore()
        try check(stack.active && stack.queue.rows.count == 2, "undo after Paste All restores remaining items")
        stack.stop()
    }
}
