import AppKit
import Carbon.HIToolbox

@MainActor
enum PanelTest {
    static func check(_ condition: Bool, _ label: String) throws {
        guard condition else { throw Failure("FAIL \(label)") }
        print("PASS \(label)")
    }

    static func wait(_ label: String, until block: () -> Bool) async throws {
        for _ in 0..<140 {
            if block() { return }
            try await Task.sleep(for: .milliseconds(25))
        }
        throw Failure("Timed out waiting for \(label)")
    }

    static func render(_ strip: Strip, name: String) throws {
        try renderView(strip.root, name: name)
    }
    @discardableResult static func renderView(_ v: NSView, name: String) throws -> NSBitmapImageRep {
        v.layoutSubtreeIfNeeded()
        v.displayIfNeeded()
        guard let bitmap = v.bitmapImageRepForCachingDisplay(in: v.bounds) else {
            throw Failure("cannot create view bitmap")
        }
        v.cacheDisplay(in: v.bounds, to: bitmap)
        if let graphics = NSGraphicsContext(bitmapImageRep: bitmap) {
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = graphics
            v.effectiveAppearance.performAsCurrentDrawingAppearance {
                NSColor.windowBackgroundColor.setFill()
                v.bounds.fill(using: .destinationOver)
            }
            NSGraphicsContext.restoreGraphicsState()
        }
        guard let bytes = bitmap.representation(using: .png, properties: [:]) else {
            throw Failure("cannot encode view bitmap")
        }
        try bytes.write(to: URL(fileURLWithPath: "target/screens/\(name).png"))
        return bitmap
    }

    static func key(_ key: Int, _ chars: String, _ strip: Strip, _ modifier: NSEvent.ModifierFlags = []) throws {
        guard
            let e = NSEvent.keyEvent(
                with: .keyDown, location: .zero, modifierFlags: modifier, timestamp: 0,
                windowNumber: strip.window.windowNumber, context: nil, characters: chars,
                charactersIgnoringModifiers: chars,
                isARepeat: false, keyCode: UInt16(key))
        else { throw Failure("cannot make test event") }
        strip.window.sendEvent(e)
    }

    static func run(_ c: Controller) async {
        do {
            try await exercise(c)
            print("All window checks passed")
            NSApp.terminate(nil)
        } catch {
            print(error.localizedDescription)
            print(
                "NOTE visible", c.strip.visible, "key window", c.strip.window.isKeyWindow, "count", c.strip.count,
                "inspector", c.inspector.visible)
            c.shortcut.stop()
            exit(1)
        }
    }

    static func exercise(_ c: Controller) async throws {
        let s = c.strip
        try check(c.demo && c.clipboard.board.name != NSPasteboard.general.name, "isolated test mode")
        try await wait("cards and downsampled image") {
            s.visible && s.clips.count == 7 && s.shownCells.contains { $0.preview != nil }
        }
        try check(s.window.isKeyWindow, "nonactivating panel receives keys")
        try check(s.height == 332, "installed Paste height")
        try check(s.selected.first?.kind == .link, "first card selected")
        try check(DirectPaste.targetKey != nil, "macOS 27.3 scoped AX key resolved")
        let ask = PasteAuthorization.shouldAskAtLaunch
        try check(!ask(false, true, true, false), "ordinary launch never opens system settings")
        try check(!ask(true, true, true, true), "demo never prompts")
        try check(!ask(false, false, true, true), "manual mode never prompts")
        try check(!ask(false, true, false, true), "uninstalled build skips automatic request")
        try check(ask(false, true, true, true), "explicit installed request remains available")
        let hotkey = GlobalShortcut()
        let preferred = c.settings.shortcut
        try check(
            preferred == GlobalShortcut.pasteIndex
                && GlobalShortcut.presets[preferred].flags == UInt32(shiftKey | cmdKey),
            "default shortcut is Shift-Command-V")
        try check(
            hotkey.configure(preferred: preferred, pasteIsRunning: true) && hotkey.waitingForPaste
                && hotkey.index == 0,
            "wait for Paste without assigning an alternate shortcut")
        if !GlobalShortcut.pasteRunning, hotkey.configure(preferred: preferred) {
            try check(
                hotkey.index == preferred && hotkey.name == "⇧⌘V", "register OS shortcut ⇧⌘V after Paste exits")
            var presses = 0
            hotkey.onOpen = {
                presses += 1
                c.toggle()
            }
            c.dismiss()
            var event: EventRef?
            let eventClass = OSType(kEventClassKeyboard)
            guard CreateEvent(nil, eventClass, UInt32(kEventHotKeyPressed), 0, 0, &event) == noErr, let event else {
                throw Failure("create local hotkey event")
            }
            defer { ReleaseEvent(event) }
            var identity = EventHotKeyID(signature: 0x4D59_5054, id: UInt32(preferred))
            let param = SetEventParameter(
                event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID),
                MemoryLayout<EventHotKeyID>.size, &identity)
            try check(
                param == noErr && SendEventToEventTarget(event, GetApplicationEventTarget()) == noErr
                    && presses == 1 && s.visible,
                "Carbon activation opens the MyPaste panel exactly once")
            try await wait("shortcut loaded panel") {
                s.clips.count == 7 && s.shownCells.contains { $0.preview != nil }
            }
        } else {
            print("SKIP ⇧⌘V registration test while in use by another application")
        }
        hotkey.stop()
        try await exerciseHotkeys(c)
        try await Task.sleep(for: .milliseconds(180))
        try render(s, name: "strip")
        c.dismiss()
        c.settings.height = 186
        c.present()
        try await wait("compact demo") { s.shownCells.contains { $0.preview != nil } }
        try render(s, name: "compact-demo")
        c.dismiss()
        c.settings.height = 332
        c.present()
        try await wait("large demo again") { s.window.isKeyWindow && s.clips.count == 7 }
        try key(kVK_RightArrow, "\u{f703}", s)
        try check(s.current?.kind == .image, "right arrow selects image")
        try key(kVK_Space, " ", s)
        try await wait("preview") { c.inspector.visible }
        c.inspector.close()
        try check(s.visible, "panel remains after preview")
        let source = try Samples.landscape()
        try key(kVK_Return, "\r", s)
        try await wait("image paste") { !c.isSending && !s.visible }
        try check(
            c.clipboard.board.data(forType: .png) == source, "Return put full image on private macOS clipboard")
        try check(NSImage(pasteboard: c.clipboard.board) != nil, "NSImage can consume card")
        c.present()
        try await wait("reopen") { s.clips.count == 7 }
        try check(s.current?.kind == .image, "last item promoted after paste")
        try key(kVK_ANSI_F, "f", s, .command)
        try check(s.field.currentEditor() != nil, "search receives focus")
        s.field.stringValue = "备忘录 评审"
        s.controlTextDidChange(Notification(name: NSControl.textDidChangeNotification, object: s.field))
        try await wait("search") { s.count == 1 && s.current?.title == "设计评审" }
        try render(s, name: "search")
        try key(kVK_Escape, "\u{1b}", s)
        try await wait("clear search") { s.count == 7 }
        try key(kVK_RightArrow, "\u{f703}", s, .command)
        try await wait("pinboard") { s.count == 1 && s.current?.title == "常用回复" }
        try key(kVK_ANSI_1, "1", s, .command)
        try await wait("number paste") { !c.isSending && !s.visible }
        try check(
            c.clipboard.board.string(forType: .string) == "好的，已收到。\n我整理完会同步给大家。", "⌘1 returns original Chinese text"
        )
        try check(
            DirectPaste.check(1234, frontPID: 1234, copied: 1, current: 1, allowed: false) == .needsAccess,
            "identify missing permission separately from copy-only mode")
        try check(
            DirectPaste.check(1234, frontPID: 1235, copied: 1, current: 1, allowed: true) == .lostFocus,
            "reject focus change")
        try check(
            DirectPaste.check(1234, frontPID: 1234, copied: 1, current: 2, allowed: true) == .changed,
            "reject late clipboard replacement")
        try check(
            DirectPaste.check(1234, frontPID: 1234, copied: 1, current: 1, allowed: true) == .requested,
            "paste conditions match")
        c.present()
        try await wait("second reopen") { s.clips.count == 7 }
        try key(kVK_ANSI_F, "f", s, .command)
        s.field.stringValue = "图片"
        s.controlTextDidChange(Notification(name: NSControl.textDidChangeNotification, object: s.field))
        try key(kVK_Return, "\r", s)
        try check(s.visible && s.field.currentEditor() == nil, "first Return selects results without pasting")
        try key(kVK_Return, "\r", s)
        try await wait("paste on immediate Return") { !c.isSending && !s.visible }
        try check(c.clipboard.board.data(forType: .png) == source, "Return during debounce waits for correct image")
        c.present()
        try await wait("third reopen") { s.clips.count == 7 }
        try key(kVK_Escape, "\u{1b}", s)
        try check(!s.visible, "Escape dismisses")
        try await outsideClicks(c)

        // Exercise the production timer and controller without the system clipboard.
        try await c.history.call(Request(op: "clear"))
        c.present()
        try await wait("empty history") { s.root.subviews.contains { $0 is EmptyView && !$0.isHidden } }
        try check(s.current == nil && s.count == 0, "empty history has no phantom selection")
        c.startObserving()
        let board = c.clipboard.board
        board.clearContents()
        try check(board.setString("定时器 · 第一次复制", forType: .string), "write text to named pasteboard")
        try await wait("timer captured text") { s.count == 1 && s.current?.kind == .text }
        try check(s.current?.snippet == "定时器 · 第一次复制", "timer refreshes first text card")
        board.clearContents()
        try check(board.setData(source, forType: .png), "write image to named pasteboard")
        try await wait("timer captured image") {
            s.count == 2 && s.current?.kind == .image && s.shownCells.first?.preview != nil
        }
        try check(s.clips.last?.kind == .text, "timer places image before earlier text")
        try key(kVK_LeftArrow, "\u{f702}", s)
        try key(kVK_ANSI_C, "c", s, .command)
        try await wait("copy image only") { !c.isSending && !s.visible }
        try check(board.data(forType: .png) == source, "⌘C on captured image returns original bytes")
        c.present()
        try await wait("previous item") { s.clips.count == 2 }
        try key(kVK_RightArrow, "\u{f703}", s)
        try key(kVK_Return, "\r", s)
        try await wait("restore first text") { !c.isSending && !s.visible }
        try check(board.string(forType: .string) == "定时器 · 第一次复制", "Return restores earlier text after image")

        // A copy and global shortcut can both occur within a single poll interval.
        let fresh = NSPasteboardItem()
        fresh.setString("连续操作 · 最新文字", forType: .string)
        fresh.setString("local.xsj.MyPaste.writer", forType: Formats.source)
        board.clearContents()
        try check(board.writeObjects([fresh]), "copy while panel is hidden")
        c.tick()
        c.present()
        try key(kVK_Return, "\r", s)
        try await wait("Return while copy is in flight") { !c.isSending && !s.visible }
        try check(
            board.string(forType: .string) == "连续操作 · 最新文字" && board.types?.contains(Formats.local) == true,
            "immediate Return pastes new content after in-flight copy")
        board.clearContents()
        try check(board.setData(source, forType: .png), "copy image immediately before opening")
        c.present()
        try key(kVK_Return, "\r", s)
        try await wait("Return before next timer tick") { !c.isSending && !s.visible }
        try check(
            board.data(forType: .png) == source && board.types?.contains(Formats.local) == true,
            "immediate Return pastes latest image before next timer tick")
        try await clickDelivery(c, png: source)
        try await advanced(c)
        try await onboarding(c)
        try await richAppearance(c)
    }

    static func outsideClicks(_ c: Controller) async throws {
        let s = c.strip
        let generation = c.clipboard.board.changeCount
        try check(c.outsideClickMonitor == nil, "hidden panel removes outside click monitor")
        c.present()
        try await wait("outside click test") { s.count == 7 && s.window.isKeyWindow }
        try check(c.outsideClickMonitor != nil, "visible panel watches other apps' mouse presses")
        s.locked = true
        c.clickedOutside()
        try check(s.visible, "menu tracking protects the strip")
        s.locked = false
        try key(kVK_ANSI_F, "f", s, .command)
        s.field.stringValue = "图片"
        s.controlTextDidChange(Notification(name: NSControl.textDidChangeNotification, object: s.field))
        try key(kVK_Return, "\r", s)
        c.clickedOutside()
        try check(
            !s.visible && c.outsideClickMonitor == nil && c.destination == nil,
            "outside click dismisses while search still has key focus")

        c.present()
        try await wait("reopen without pending paste") { s.count == 7 && s.window.isKeyWindow }
        try check(
            s.field.stringValue.isEmpty && s.query == Query() && c.outsideClickMonitor != nil,
            "reopening clears the search and restores outside dismissal")
        try key(kVK_Space, " ", s)
        try await wait("read-only preview for outside click") { c.inspector.visible }
        c.clickedOutside()
        try check(!s.visible && !c.inspector.visible, "outside click closes preview and panel together")
        c.present()
        try await wait("new text test") { s.count == 7 && s.window.isKeyWindow }
        try key(kVK_ANSI_N, "n", s, .command)
        try await wait("text editor") { c.inspector.visible && c.inspector.isEditing }
        c.clickedOutside()
        try check(s.visible && c.inspector.visible, "outside click preserves the text editor")
        c.inspector.close()
        c.clickedOutside()
        try check(!s.visible && c.outsideClickMonitor == nil, "outside click works again after editing")
        try check(
            !c.isSending && generation == c.clipboard.board.changeCount,
            "dismissing cancels queued paste without rewriting the clipboard")
    }

    static func click(_ view: ClipCard, flags: NSEvent.ModifierFlags = [], drag: Bool = false, count: Int = 1)
        throws
    {
        guard let window = view.window else { throw Failure("missing card window") }
        let center = view.convert(NSPoint(x: view.bounds.midX, y: view.bounds.midY), to: nil)
        func post(_ type: NSEvent.EventType, _ offset: CGFloat = 0) throws {
            guard
                let event = NSEvent.mouseEvent(
                    with: type, location: NSPoint(x: center.x + offset, y: center.y),
                    modifierFlags: flags, timestamp: ProcessInfo.processInfo.systemUptime,
                    windowNumber: window.windowNumber, context: nil, eventNumber: 12, clickCount: count, pressure: 1
                )
            else { throw Failure("missing mouse event") }
            window.sendEvent(event)
        }
        try post(.leftMouseDown)
        if drag { try post(.leftMouseDragged, 20) }
        try post(.leftMouseUp)
    }

    static func clickDelivery(_ c: Controller, png: Data) async throws {
        let s = c.strip
        let board = c.clipboard.board
        let text = "MyPaste 接收测试"
        try await c.history.call(Request(op: "new"), data: Formats.textData(text))
        c.present()
        try await wait("click test cards") { s.shownCells.count >= 3 && s.current?.snippet == text }
        let first = s.shownCells[0]
        let second = s.shownCells[1]
        let generation = board.changeCount
        try click(second, flags: .command)
        try check(s.selected.count == 2 && s.visible && !c.isSending, "command-click only changes selection")
        try click(first, flags: .shift)
        try check(s.selected.count == 2 && !c.isSending, "shift-click keeps range selection")
        try click(first, drag: true)
        try check(!c.isSending && s.visible && generation == board.changeCount, "drag does not paste")
        try click(first, count: 2)
        try check(!c.isSending && s.visible, "second mouse-up cannot send a duplicate paste")
        var contextOpened = false
        second.openMenu = { _ in contextOpened = true }
        try click(second, flags: .control)
        try check(contextOpened && !c.isSending && s.visible, "control-click opens context menu only")

        var requested = 0
        c.testDelivery = { _, _ in
            requested += 1
            return .needsAccess
        }
        c.settings.direct = false
        try click(first)
        try await wait("manual copy click") { !s.visible && !c.isSending }
        try check(
            board.string(forType: .string) == text && requested == 0, "copy-only click respects user preference")
        c.settings.direct = true
        c.present()
        try await wait("permission fallback cards") { !s.shownCells.isEmpty }
        try click(s.shownCells[0])
        try await wait("permission fallback") { !s.visible && !c.isSending }
        try check(
            requested == 1 && board.string(forType: .string) == text,
            "one click requests paste and keeps content without access")
        try check(c.toast.showingAccessHint, "first denied paste offers opt-in from the toast")
        c.present()
        try await wait("next fallback cards") { !s.shownCells.isEmpty }
        try click(s.shownCells[0])
        try await wait("second fallback") { !s.visible && !c.isSending }
        try check(
            requested == 2 && !c.toast.showingAccessHint && board.string(forType: .string) == text,
            "second denied paste stays manual without repeated global authorization hint")
        c.testDelivery = nil
        guard CGPreflightPostEventAccess() else {
            print("SKIP test host lacks permission to post to the isolated child")
            return
        }
        // Only simulate the foreground identity. Exercise the production
        // focus wait, event delivery and real NSTextView in a dedicated process.
        let receiver = Process()
        let pipe = Pipe()
        receiver.executableURL = Bundle.main.executableURL?.deletingLastPathComponent().appendingPathComponent(
            "check-receiver")
        receiver.arguments = [board.name.rawValue, "--click"]
        receiver.standardOutput = pipe
        try receiver.run()
        defer {
            c.testDelivery = nil
            if receiver.isRunning { receiver.terminate() }
        }
        func receipt(_ expected: String) throws {
            let value = String(decoding: pipe.fileHandleForReading.availableData, as: UTF8.self)
            try check(
                value.trimmingCharacters(in: .whitespacesAndNewlines) == expected,
                "single-click receiver \(expected)")
        }
        try receipt("ready")
        let pid = receiver.processIdentifier
        var delivered: [DirectPaste.Delivery] = []
        c.testDelivery = { copied, pb in
            var polls = 0
            let result = await DirectPaste.deliver(
                pid: pid, generation: copied, board: pb,
                frontPID: {
                    polls += 1
                    return polls < 3 ? nil : pid
                }, active: { receiver.isRunning }, allowed: { CGPreflightPostEventAccess() })
            delivered.append(result)
            return result
        }
        c.present()
        try await wait("click text card") { s.shownCells.first?.clip.snippet == text }
        try click(s.shownCells[0])
        try await wait("single click sent text") { !c.isSending && !s.visible }
        try check(delivered == [.requested], "single text click posts exactly once after focus settles")
        try receipt("text-ok")
        c.present()
        try await wait("click image card") { s.shownCells.contains { $0.clip.kind == .image } }
        guard let image = s.shownCells.first(where: { $0.clip.kind == .image }) else {
            throw Failure("missing image card")
        }
        try click(image)
        try await wait("single click sent image") { !c.isSending && !s.visible }
        try check(
            delivered == [.requested, .requested] && board.data(forType: .png) == png,
            "single click pastes exact clicked image once")
        try receipt("image-ok")
        receiver.waitUntilExit()
        try check(receiver.terminationStatus == 0, "click receiver exit")
    }
}
