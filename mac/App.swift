import AppKit

@main
enum MyPasteMain {
    @MainActor static func main() {
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        do {
            #if PANEL_TEST
                let controller = try Controller(root: nil)
                controller.onReady = { [weak controller] in
                    if let controller { Task { await PanelTest.run(controller) } }
                }
            #else
                let root = try FileManager.default.url(
                    for: .applicationSupportDirectory, in: .userDomainMask,
                    appropriateFor: nil, create: false
                ).appendingPathComponent("MyPaste")
                let demo =
                    CommandLine.arguments.contains("--demo")
                    || Bundle.main.bundleIdentifier == "local.xsj.MyPaste.demo"
                let controller = try Controller(root: demo ? nil : root)
            #endif
            app.delegate = controller
            withExtendedLifetime(controller) { app.run() }
        } catch {
            NSAlert(error: error).runModal()
        }
    }
}

@MainActor
final class Controller: NSObject, NSApplicationDelegate {
    let history: History
    let clipboard: Clipboard
    let strip: Strip
    let shortcut = GlobalShortcut()
    let toast = Toast()
    let pasteAccess = PasteAuthorization()
    let demo: Bool
    let inspector = Inspector()
    var status: NSStatusItem?
    var settings: Settings!
    var destination: NSRunningApplication?
    private(set) var outsideClickMonitor: Any?
    var timer: Timer?
    private var nextShortcutCheck = Date.distantPast
    private var capture: Task<Void, Never>?
    var lastCleanup = Date()
    var isSending = false
    var shortcutName: String { demo ? "演示模式" : shortcut.name }
    var needsDirectPasteAccess = false
    #if PANEL_TEST
        var testDelivery: (@MainActor (Int, NSPasteboard) async -> DirectPaste.Delivery)?
    #endif
    var onReady: (() -> Void)?

    init(root: URL?) throws {
        demo = root == nil
        history = try History(root: root)
        clipboard = Clipboard(board: root == nil ? .withUniqueName() : .general, history: history)
        strip = Strip(history: history)
        super.init()
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        Task {
            do {
                settings = try await history.settings()
                try await history.call(Request(op: "clean"))
                if demo { try await Samples.populate(history) }
                setup()
            } catch {
                NSAlert(error: error).runModal()
                NSApp.terminate(nil)
            }
        }
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if settings != nil && !strip.visible { present() }
        return true
    }

    private func setup() {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        status = item
        if let button = item.button {
            button.action = #selector(statusClick)
            button.target = self
            button.sendAction(on: [.leftMouseUp, .rightMouseUp])
        }
        strip.onCommand = { [weak self] cmd in self?.dispatch(cmd) }
        clipboard.paused = settings.paused
        if !demo {
            DirectPaste.reportAccess()
            pasteAccess.onReady = { [weak self] in
                self?.refreshStatus()
                self?.notify("直接粘贴已获授权")
            }
            pasteAccess.onSettings = { [weak self] opened in
                self?.notify(opened ? "点「＋」选择 MyPaste，再选「选取App」" : "请在隐私与安全性中打开「系统与App保护覆盖」")
            }
            toast.onRequestAccess = { [weak self] in self?.requestPasteAccess() }
            Task.detached(priority: .background) { ImageFiles.cleanup() }
            shortcut.onOpen = { [weak self] in self?.toggle() }
            register()
            let center = NSWorkspace.shared.notificationCenter
            center.addObserver(
                self, selector: #selector(appChanged(_:)), name: NSWorkspace.didLaunchApplicationNotification,
                object: nil)
            center.addObserver(
                self, selector: #selector(appChanged(_:)), name: NSWorkspace.didTerminateApplicationNotification,
                object: nil)
            startObserving()
        }
        pasteAccess.startIfNeeded(demo: demo, direct: settings.direct)
        refreshStatus()
        if demo || !CommandLine.arguments.contains("--background") { present() }
        onReady?()
    }

    func register() {
        guard !demo else { return }
        let chosen = shortcut.configure(preferred: settings.shortcut)
        if !chosen && shortcut.index == 0 && settings.shortcut != GlobalShortcut.pasteIndex {
            _ = shortcut.configure(preferred: 0)
        }
        if !chosen { notify("快捷键已占用，请使用\(shortcut.name)") }
    }

    @objc private func appChanged(_ note: Notification) {
        guard settings.shortcut == 0 || settings.shortcut == GlobalShortcut.pasteIndex,
            let application = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
            application.bundleIdentifier == "com.wiheads.paste"
        else { return }
        Task {
            try? await Task.sleep(for: .milliseconds(350))
            register()
            refreshStatus()
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        stopWatchingOutsideClicks()
        timer?.invalidate()
        shortcut.stop()
        if demo { clipboard.board.releaseGlobally() }
    }

    func notify(_ text: String) { toast.show(text, above: strip.visible ? strip.height : 0) }

    func perform(_ work: @escaping @MainActor () async throws -> Void) {
        Task {
            do { try await work() } catch { notify(error.localizedDescription) }
        }
    }

    func startObserving() {
        guard timer == nil else { return }
        let poll = Timer(
            timeInterval: 0.14, target: self, selector: #selector(tick), userInfo: nil, repeats: true)
        poll.tolerance = 0.022
        RunLoop.main.add(poll, forMode: .common)
        timer = poll
    }

    @objc func tick() {
        // Menu bar apps may terminate without a workspace notification. Only
        // retry while the fixed shortcut is missing, never on the normal path.
        if !demo, settings.shortcut == GlobalShortcut.pasteIndex, shortcut.index == 0,
            Date() >= nextShortcutCheck
        {
            nextShortcutCheck = Date().addingTimeInterval(1)
            if !GlobalShortcut.pasteRunning {
                let previous = shortcut.name
                _ = shortcut.configure(preferred: settings.shortcut, pasteIsRunning: false)
                if previous != shortcut.name { refreshStatus() }
            }
        }
        if settings.pauseUntil > 0 && !settings.paused {
            settings.pauseUntil = 0
            clipboard.paused = false
            savePreferences()
        }
        if Date().timeIntervalSince(lastCleanup) > 3600 {
            lastCleanup = Date()
            perform { [self] in
                try await history.call(Request(op: "clean"))
                strip.refresh()
            }
        }
        guard capture == nil, clipboard.board.changeCount != clipboard.lastChange else { return }
        capture = Task { [self] in
            defer { capture = nil }
            var recorded = false
            do {
                // A second copy may replace the first while SQLite is busy.
                // Consume the new generation before displaying the first card.
                for attempt in 0..<3 {
                    let generation = clipboard.board.changeCount
                    guard generation != clipboard.lastChange else { break }
                    let source =
                        demo
                        ? Source(name: "演示", bundle: "local.xsj.MyPaste.fixture")
                        : NSWorkspace.shared.frontmostApplication?.clipSource ?? Source(name: "Mac", bundle: "")
                    if try await clipboard.poll(front: source) != nil { recorded = true }
                    if generation == clipboard.board.changeCount {
                        if generation == clipboard.lastChange || attempt == 2 { break }
                        try await Task.sleep(for: .milliseconds(45))
                    }
                }
            } catch {
                notify(error.localizedDescription)
            }
            if recorded {
                if settings.sound { NSSound(named: "Pop")?.play() }
                if !strip.waitingForCapture { strip.refresh(reset: strip.query == Query()) }
            }
            if clipboard.denied { refreshStatus() }
        }
    }

    @objc private func statusClick() {
        guard let button = status?.button else { return }
        if NSApp.currentEvent?.type == .rightMouseUp || NSEvent.modifierFlags.contains(.control) {
            mainMenu(at: button)
        } else {
            toggle()
        }
    }

    func toggle() {
        if inspector.visible {
            inspector.close()
            return
        }
        if strip.visible { dismiss() } else { present() }
    }

    func present() {
        guard !isSending else { return }
        toast.dismiss()
        destination = demo ? nil : DirectPaste.front()
        refreshStatus()
        if timer != nil { tick() }
        strip.show(height: settings.height, animate: onReady == nil, after: capture)
        // A nonactivating panel can stay key when the user clicks back into
        // the same app. AppKit sends this monitor only other apps' clicks.
        if strip.visible, outsideClickMonitor == nil {
            outsideClickMonitor = NSEvent.addGlobalMonitorForEvents(
                matching: [.leftMouseDown, .rightMouseDown, .otherMouseDown]
            ) { [weak self] _ in
                self?.clickedOutside()
            }
        }
    }

    func clickedOutside() {
        guard strip.visible, NSApp.modalWindow == nil else { return }
        // Leave menus, modal actions and unsaved text alone. A read-only
        // preview belongs to the strip and can be dismissed with it.
        guard inspector.visible ? !inspector.isEditing : !strip.locked else { return }
        dismiss()
    }

    private func stopWatchingOutsideClicks() {
        if let outsideClickMonitor {
            NSEvent.removeMonitor(outsideClickMonitor)
            self.outsideClickMonitor = nil
        }
    }

    func requestPasteAccess() {
        guard !demo else { return }
        let target = destination ?? DirectPaste.front()
        dismiss()
        pasteAccess.request(for: target?.bundleIdentifier)
    }

    func dismiss() {
        stopWatchingOutsideClicks()
        strip.hide()
        // Closing the inspector normally restores the strip's key focus.
        if inspector.visible { inspector.close() }
        destination = nil
    }

    func refreshStatus() {
        let paused = settings.paused
        let icon = paused ? "pause.circle" : "doc.on.clipboard"
        status?.button?.image = NSImage(systemSymbolName: icon, accessibilityDescription: "MyPaste")
        status?.button?.toolTip = "MyPaste  \(shortcutName) · 右键打开设置" + (paused ? " · 已暂停" : "")
        let target = destination?.clipSource
        let destinationID = target?.bundle ?? DirectPaste.front()?.bundleIdentifier
        needsDirectPasteAccess =
            !demo && settings.direct
            && !(destinationID.map { DirectPaste.authorized($0) } ?? CGPreflightPostEventAccess())
        let hint: String
        if demo {
            hint = "演示模式 · 独立剪贴板"
        } else if settings.direct, let target, needsDirectPasteAccess {
            hint = "直接粘贴到 \(target.name) 需要授权"
        } else if settings.direct, let target {
            hint = "\(shortcutName)   粘贴到 \(target.name)"
        } else {
            hint = "\(shortcutName)   复制后按 ⌘V 粘贴"
        }
        strip.setStatus(paused: paused, denied: clipboard.denied, shortcut: shortcutName, destination: hint)
    }

    func savePreferences(clean: Bool = false) {
        clipboard.paused = settings.paused
        let current: Settings = settings
        refreshStatus()
        perform { [self] in
            try await history.call(Request(op: "configure", settings: current))
            if clean {
                try await history.call(Request(op: "clean"))
                strip.refresh()
            }
        }
    }

    func dispatch(_ cmd: Command) {
        switch cmd {
        case .send(let clips, let mode): send(clips, mode: mode)
        case .preview(let clip): inspect(clip, editing: false)
        case .edit(let clip): inspect(clip, editing: true)
        case .rename(let clip): rename(clip)
        case .remove(let clips): delete(clips)
        case .addBoard: changeBoard(nil)
        case .boardMenu(let board, let view, let event): boardMenu(board, at: view, event: event)
        case .context(let clips, let view, let event): context(clips, at: view, event: event)
        case .menu(let view): mainMenu(at: view)
        case .filter(let view): filterMenu(at: view)
        case .pause: setPause(settings.paused ? 0 : -1)
        case .resized(let height):
            settings.height = height
            savePreferences()
        case .dismiss: dismiss()
        case .error(let message): notify(message)
        }
    }

    func send(_ clips: [Clip], mode: PasteMode) {
        guard !isSending, !clips.isEmpty else { return }
        let ids = clips.map(\.id)
        let direct = (mode == .normal || mode == .plain) && settings.direct
        let plain =
            ((mode == .plain || mode == .copyPlain) && !clips.contains { $0.kind.isImage })
            || (settings.plain && mode == .normal && clips.allSatisfy { $0.kind.editable })
        let target = destination
        let asFiles =
            mode == .copyFiles
            || (settings.direct && mode == .normal && target?.bundleIdentifier == "com.apple.finder"
                && clips.allSatisfy { $0.kind == .image })
        let expected = clipboard.board.changeCount
        isSending = true
        perform { [self] in
            defer { isSending = false }
            let original = try await history.read(ids, plain: plain)
            let data: ClipData
            if asFiles {
                data = try await Task.detached { try ImageFiles.toFiles(original) }.value
            } else if mode == .copyImage {
                data = try await Task.detached { try ImageFiles.contents(original) }.value
            } else {
                data = original
            }
            guard expected == clipboard.board.changeCount else { throw Failure("剪贴板已变化，请重新选择") }
            guard strip.visible else { return }
            let generation = try clipboard.write(data)
            dismiss()
            if settings.sound { NSSound(named: "Tink")?.play() }
            let result: DirectPaste.Delivery
            if direct {
                result = await deliver(to: target, generation: generation)
            } else {
                result = .manual
            }
            switch result {
            case .requested: break
            case .manual:
                if demo {
                    notify("演示内容已写入独立剪贴板")
                } else if asFiles {
                    notify("已复制为图片文件，按 ⌘V 粘贴")
                } else {
                    notify("已复制，按 ⌘V 粘贴")
                }
            case .needsAccess:
                if let id = target?.bundleIdentifier {
                    _ = DirectPaste.authorized(id, prompt: true)
                }
                let name = target?.localizedName ?? "原应用"
                toast.show("已复制，按 ⌘V 粘贴。自动粘贴到\(name)需要授权", needsAccess: true)
            case .noTarget: notify("没有找到原应用，已复制，请按 ⌘V 粘贴")
            case .unavailable: notify("已复制，无法发送粘贴按键，请按 ⌘V")
            case .lostFocus: notify("目标已切换，已复制到剪贴板")
            case .changed: notify("剪贴板已变化，未自动粘贴")
            }
            if result != .changed { try await history.call(Request(op: "promote", ids: ids)) }
        }
    }

    private func deliver(to target: NSRunningApplication?, generation: Int) async -> DirectPaste.Delivery {
        #if PANEL_TEST
            if let testDelivery { return await testDelivery(generation, clipboard.board) }
        #endif
        guard !demo else { return .manual }
        return await DirectPaste.send(to: target, generation: generation, board: clipboard.board)
    }

    func inspect(_ clip: Clip?, editing: Bool) {
        guard !inspector.visible else { return }
        strip.locked = true
        let board = strip.query.board
        perform { [self] in
            do {
                let data: ClipData
                if let clip { data = try await history.read([clip.id]) } else { data = [] }
                guard strip.visible else {
                    strip.locked = false
                    return
                }
                inspector.show(
                    clip: clip, data: data, editing: editing, above: strip.window,
                    cancel: { [weak self] in
                        guard let self else { return }
                        strip.locked = false
                        if strip.visible { strip.window.makeKeyAndOrderFront(nil) }
                    },
                    save: { [weak self] data in
                        guard let self else { return }
                        let request =
                            clip.map { Request(op: "edit", id: $0.id) } ?? Request(op: "new", board: board)
                        try await history.call(request, data: data)
                        strip.refresh(reset: clip == nil)
                    },
                    paste: { [weak self] in
                        if let clip { self?.send([clip], mode: .normal) }
                    })
            } catch {
                strip.locked = false
                throw error
            }
        }
    }
}
