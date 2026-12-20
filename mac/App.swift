import AppKit

@main
enum MyPasteMain {
    @MainActor static func main() {
        #if !PANEL_TEST
            PermissionRestart.handleIfNeeded()
        #endif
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
    let stackKey = GlobalShortcut(signature: 0x4D50_5343)
    lazy var stack = PasteStack(self)
    var preferences: Preferences?
    lazy var guide = Onboarding(self)
    var pendingGuide = false
    var lastUndo: (() async throws -> Void)?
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
    private var shownAccessHint = false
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
        let login = Self.loginLaunch
        Task {
            do {
                settings = try await history.settings()
                try await history.call(Request(op: "clean"))
                if demo { try await Samples.populate(history) }
                let resumed = !demo && guide.resumeIfGranted()
                setup(login: login, resumed: resumed)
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

    private func setup(login: Bool, resumed: Bool) {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        status = item
        if let button = item.button {
            button.action = #selector(statusClick)
            button.target = self
            button.sendAction(on: [.leftMouseUp, .rightMouseUp])
        }
        strip.dragEnabled = !demo
        strip.onDragEnd = { [weak self] in self?.dismiss() }
        strip.onCommand = { [weak self] cmd in self?.dispatch(cmd) }
        clipboard.paused = settings.paused
        if !demo {
            DirectPaste.reportAccess()
            pasteAccess.onReady = { [weak self] in
                self?.stack.updateKeys()
                self?.refreshStatus()
                if self?.guide.visible == true { self?.guide.refreshAccess() } else { self?.notify("已允许粘贴到所有 App") }
            }
            pasteAccess.onSettings = { [weak self] in
                let opened = DirectPaste.openPrivacy()
                if self?.guide.visible == true {
                    self?.guide.settingsOpened(opened)
                    return
                }
                self?.notify(opened ? "添加 MyPaste，选择允许控制所有 App" : "请在隐私与安全性中打开「系统与 App 保护覆盖」")
            }
            toast.onRequestAccess = { [weak self] in self?.requestPasteAccess() }
            Task.detached(priority: .background) { ImageFiles.cleanup() }
            stackKey.onOpen = { [weak self] in self?.activateStack() }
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
        let args = CommandLine.arguments
        pendingGuide = Onboarding.shouldShow(demo: demo, args: args, completed: guide.completed)
        if resumed {
            notify("已启用直接粘贴 · 用 \(shortcutName) 打开历史")
        } else if !demo && args.contains(PermissionRestart.resumeArgument) {
            showGuide(accessOnly: true)
            guide.settingsOpened(false)
        } else if demo || (!args.contains("--background") && !login) {
            present()
        }
        onReady?()
    }

    func register() {
        guard !demo else { return }
        if !stackKey.bind(settings.key("stack")) { notify("连续粘贴快捷键被占用，可在设置中更改") }
        let chosen =
            settings.keys["open"].map { shortcut.bind($0) } ?? shortcut.configure(preferred: settings.shortcut)
        if settings.keys["open"] == nil && !chosen && shortcut.index == 0
            && settings.shortcut != GlobalShortcut.pasteIndex
        {
            _ = shortcut.configure(preferred: 0)
        }
        status?.isVisible = !settings.hideIcon || shortcut.index == 0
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
        timer = nil
        shortcut.stop()
        stack.stop()
        stackKey.stop()
        if demo { clipboard.board.releaseGlobally() }
    }

    func notify(_ text: String) { toast.show(text, above: strip.visible ? strip.height : 0) }

    @discardableResult func perform(_ work: @escaping @MainActor () async throws -> Void) -> Task<Void, Never> {
        Task {
            do { try await work() } catch { notify(error.localizedDescription) }
        }
    }

    func updatePolling() {
        guard timer != nil else { return }
        timer?.invalidate()
        timer = nil
        startObserving()
    }
    func startObserving() {
        guard timer == nil else { return }
        let poll = Timer(
            timeInterval: stack.active ? 0.055 : 0.14, target: self, selector: #selector(tick), userInfo: nil,
            repeats: true)
        poll.tolerance = stack.active ? 0.006 : 0.022
        RunLoop.main.add(poll, forMode: .common)
        timer = poll
    }

    @objc func tick() {
        // Menu bar apps may terminate without a workspace notification. Only
        // retry while the fixed shortcut is missing, never on the normal path.
        if !demo, settings.keys["open"] == nil, settings.shortcut == GlobalShortcut.pasteIndex, shortcut.index == 0,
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
                lastUndo = nil
                strip.thumbnails.clear()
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
                    let token = stack.active ? stack.session : nil
                    if let id = try await clipboard.poll(front: source) {
                        recorded = true
                        if token == stack.session { try await stack.collect(id) }
                    }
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
                if !strip.waitingForCapture {
                    strip.refresh(reset: strip.query == Query() && strip.cursor == 0 && strip.selected.count <= 1)
                }
            }
            if clipboard.denied { refreshStatus() }
        }
    }

    @objc private func statusClick() {
        if guide.visible {
            guide.focus()
            return
        }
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
        if guide.visible {
            guide.focus()
            return
        }
        if pendingGuide {
            showGuide()
            return
        }
        toast.dismiss()
        destination = demo ? nil : DirectPaste.front()
        refreshStatus()
        if timer != nil { tick() }
        strip.show(height: settings.height, animate: onReady == nil, after: capture)
        stack.updateKeys()
        // A nonactivating panel can stay key when the user clicks back into
        // the same app. AppKit sends this monitor only other apps' clicks.
        if strip.visible, outsideClickMonitor == nil {
            outsideClickMonitor = NSEvent.addGlobalMonitorForEvents(
                matching: [.leftMouseDown, .rightMouseDown, .otherMouseDown]
            ) { [weak self] _ in
                #if PANEL_TEST
                    print("NOTE outside event while panel is open")
                #endif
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
        showGuide(accessOnly: true)
    }

    func showGuide(accessOnly: Bool = false) {
        guard !isSending, !inspector.isEditing else { return }
        if guide.visible {
            guide.focus()
            return
        }
        pendingGuide = false
        toast.dismiss()
        if preferences?.visible == true { preferences?.close() }
        dismiss()
        guide.show(accessOnly: accessOnly)
        stack.updateKeys()
    }

    func dismiss() {
        stopWatchingOutsideClicks()
        strip.hide()
        // Closing the inspector normally restores the strip's key focus.
        if inspector.visible { inspector.close() }
        destination = nil
        stack.updateKeys()
    }

    func refreshStatus() {
        strip.doubleClick = settings.doubleClick
        strip.bindings = Binding.defaults.merging(settings.keys) { _, new in new }
        status?.isVisible = demo || !settings.hideIcon || shortcut.index == 0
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
            hint = "拖到 \(target.name) 或复制后按 ⌘V"
        } else if settings.direct, let target {
            hint = "\(shortcutName)   粘贴到 \(target.name)"
        } else {
            hint = "\(shortcutName)   复制后按 ⌘V 粘贴"
        }
        strip.setStatus(paused: paused, denied: clipboard.denied, shortcut: shortcutName, destination: hint)
    }

    func savePreferences(clean: Bool = false) {
        clipboard.paused = settings.paused
        stack.updateKeys()
        let current: Settings = settings
        refreshStatus()
        perform { [self] in
            try await history.call(Request(op: "configure", settings: current))
            if clean {
                try await history.call(Request(op: "clean"))
                lastUndo = nil
                strip.thumbnails.clear()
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
        case .stack(let clips): queueClips(clips.map(\.id))
        case .settings: showPreferences()
        case .open(let clip): openClip(clip)
        case .undo: undoLast()
        case .drop(let move, let board, let folder, let before):
            drop(move, from: board, into: folder, before: before)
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
        let session = strip.presentation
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
            guard strip.visible, strip.presentation == session else { return }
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
                if !shownAccessHint {
                    shownAccessHint = true
                    toast.show("已复制，按 ⌘V 粘贴。可开启所有 App 直接粘贴", needsAccess: true)
                } else {
                    notify("已复制，按 ⌘V 粘贴")
                }
            case .noTarget: notify("没有找到原应用，已复制，请按 ⌘V 粘贴")
            case .unavailable: notify("已复制，无法发送粘贴按键，请按 ⌘V")
            case .lostFocus: notify("目标已切换，已复制到剪贴板")
            case .changed: notify("剪贴板已变化，未自动粘贴")
            }
            if result == .requested || result == .manual {
                try await history.call(Request(op: "promote", ids: ids))
            }
        }
    }

    func deliver(to target: NSRunningApplication?, generation: Int) async -> DirectPaste.Delivery {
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
        let session = strip.presentation
        perform { [self] in
            do {
                let data: ClipData
                if let clip { data = try await history.read([clip.id]) } else { data = [] }
                guard strip.visible, strip.presentation == session, !inspector.visible else { return }
                inspector.show(
                    clip: clip, data: data, editing: editing, above: strip.window, cache: strip.thumbnails,
                    cancel: { [weak self] in
                        guard let self else { return }
                        strip.locked = false
                        strip.refreshPreview(clip?.id)
                        if strip.visible { strip.window.makeKeyAndOrderFront(nil) }
                    },
                    save: { [weak self] data in
                        guard let self else { return }
                        let request =
                            clip.map { Request(op: "edit", id: $0.id) } ?? Request(op: "new", board: board)
                        try await history.call(request, data: data)
                        if let clip { strip.thumbnails.remove(clip.id) }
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
