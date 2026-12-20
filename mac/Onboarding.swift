import AppKit
import Carbon.HIToolbox

@MainActor final class Onboarding: NSObject, NSWindowDelegate {
    enum Page: Int { case welcome, setup, access }
    static let completionKey = "didFinishOnboarding"
    private static let requestKey = "pendingDirectPasteRequest"
    private unowned let owner: Controller
    private(set) var page: Page = .welcome
    private var accessOnly = false
    private var recording = false
    private var feedback = ""
    private var requested = false
    private(set) var allowed = false
    private var defaults: UserDefaults? {
        #if PANEL_TEST
            return testDefaults
        #else
            return owner.demo ? nil : .standard
        #endif
    }
    private let canvas = GuideCanvas(frame: NSRect(x: 0, y: 0, width: 600, height: 510))
    private lazy var window: PrefWindow = {
        let panel = PrefWindow(
            contentRect: canvas.bounds, styleMask: [.titled, .closable, .fullSizeContentView],
            backing: .buffered, defer: false)
        panel.titlebarAppearsTransparent = true
        panel.titleVisibility = .hidden
        panel.title = "MyPaste 使用引导"
        panel.isMovableByWindowBackground = true
        panel.hidesOnDeactivate = false
        panel.isReleasedWhenClosed = false
        panel.contentView = canvas
        panel.capture = { [weak self] e in self?.key(e) ?? false }
        panel.delegate = self
        panel.center()
        return panel
    }()
    private(set) var visible = false
    var view: NSView { canvas }
    var completed: Bool { defaults?.bool(forKey: Self.completionKey) == true }
    #if PANEL_TEST
        var testDefaults: UserDefaults?
        var simulateAccess = false
        var testRequest: (() -> Void)?
        var testRestart: (() -> Void)?
    #endif

    init(_ owner: Controller) { self.owner = owner }

    static func shouldShow(demo: Bool, args: [String], completed: Bool) -> Bool {
        if args.contains("--onboarding") { return true }
        return !demo && !completed && !args.contains("--request-direct-paste")
    }

    func show(accessOnly: Bool = false) {
        self.accessOnly = accessOnly
        visible = true
        navigate(accessOnly ? .access : .welcome)
        focus()
    }

    func focus() {
        if !owner.demo { NSApp.activate() }
        window.makeKeyAndOrderFront(nil)
    }

    // A grant is not an instruction to override manual mode. Only resume
    // a recent explicit enable action, and check the new process itself.
    func resumeIfGranted() -> Bool {
        guard let when = defaults?.object(forKey: Self.requestKey) as? Date else { return false }
        defaults?.removeObject(forKey: Self.requestKey)
        guard (0...600).contains(-when.timeIntervalSinceNow), hasAccess else { return false }
        enableDirectPaste()
        defaults?.set(true, forKey: Self.completionKey)
        return true
    }

    func cancelPendingActivation() { defaults?.removeObject(forKey: Self.requestKey) }

    private func enableDirectPaste() {
        if !owner.settings.direct {
            owner.settings.direct = true
            owner.savePreferences()
        }
    }

    private func finish() {
        enableDirectPaste()
        defaults?.removeObject(forKey: Self.requestKey)
        window.close()
        owner.notify("已启用直接粘贴 · 用 \(owner.shortcutName) 打开历史")
    }

    private func restartToCheck() {
        guard !owner.isSending, !owner.stack.active, !owner.inspector.isEditing,
            NSApp.modalWindow == nil
        else {
            feedback = "请先完成当前操作并关闭连续粘贴队列。"
            render()
            return
        }
        defaults?.set(Date(), forKey: Self.requestKey)
        #if PANEL_TEST
            testRestart?()
        #else
            guard !owner.demo else { return }
            do { try PermissionRestart.start() } catch {
                feedback = "请退出并重新打开 MyPaste，再检查授权。"
                render()
            }
        #endif
    }

    func windowWillClose(_ notification: Notification) {
        owner.pasteAccess.cancel()
        visible = false
        requested = false
        recording = false
        if !accessOnly { defaults?.set(true, forKey: Self.completionKey) }
        owner.stack.updateKeys()
        owner.refreshStatus()
    }

    func windowDidBecomeKey(_ notification: Notification) {
        if page == .access { refreshAccess() } else if page == .setup && !recording { render() }
    }

    private func navigate(_ next: Page) {
        owner.pasteAccess.cancel()
        if requested { defaults?.removeObject(forKey: Self.requestKey) }
        page = next
        requested = false
        recording = false
        feedback = ""
        allowed = next == .access && hasAccess
        render()
    }

    private var isPreview: Bool {
        #if PANEL_TEST
            return testRequest == nil
        #else
            return owner.demo
        #endif
    }

    private func requestAccess() {
        #if PANEL_TEST
            testRequest?()
        #else
            if !owner.demo { owner.pasteAccess.request() }
        #endif
    }

    private var hasAccess: Bool {
        #if PANEL_TEST
            return simulateAccess
        #else
            return !owner.demo && CGPreflightPostEventAccess()
        #endif
    }

    func refreshAccess() {
        guard visible, page == .access else { return }
        let current = hasAccess
        if current != allowed {
            owner.pasteAccess.cancel()
            allowed = current
            if current && requested {
                finish()
                return
            }
            requested = false
            feedback = ""
            render()
        }
    }

    func settingsOpened(_ opened: Bool) {
        guard visible, page == .access else { return }
        feedback = opened ? "" : "请打开「系统设置 → 隐私与安全性 → 系统与 App 保护覆盖」。"
        render()
    }

    private func key(_ e: NSEvent) -> Bool {
        if recording {
            recording = false
            feedback = ""
            if e.keyCode != kVK_Escape {
                do { try owner.setBinding("open", Binding.value(e)) } catch {
                    feedback = error.localizedDescription
                }
            }
            render()
            return true
        }
        if e.keyCode == kVK_Escape || (e.keyCode == kVK_ANSI_W && e.modifierFlags.contains(.command)) {
            window.close()
            return true
        }
        return false
    }

    @objc private func act(_ control: NSControl) {
        feedback = ""
        recording = false
        switch control.identifier?.rawValue {
        case "back":
            navigate(page == .access ? .setup : .welcome)
            return
        case "skip":
            window.close()
            return
        case "hotkey": recording = true
        case "days":
            if let field = control as? NSPopUpButton, let item = field.selectedItem {
                owner.changeRetention(item.tag)
            }
        case "login": feedback = owner.toggleLogin()
        case "privacy":
            if !owner.demo,
                let url = URL(string: "x-apple.systempreferences:com.apple.settings.PrivacySecurity.extension")
            {
                NSWorkspace.shared.open(url)
            }
        case "settings":
            if !owner.demo { settingsOpened(DirectPaste.openPrivacy()) }
            return
        case "manual":
            defaults?.removeObject(forKey: Self.requestKey)
            owner.settings.direct = false
            owner.savePreferences()
            window.close()
            return
        case "next":
            switch page {
            case .welcome: navigate(.setup)
            case .setup: navigate(.access)
            case .access:
                // A change in system consent can arrive while our UI isn't key.
                // Show the new state before interpreting a changed button.
                guard allowed == hasAccess else {
                    refreshAccess()
                    return
                }
                if allowed {
                    finish()
                } else if !isPreview {
                    if requested {
                        restartToCheck()
                    } else {
                        defaults?.set(Date(), forKey: Self.requestKey)
                        requested = true
                        render()
                        requestAccess()
                    }
                }
            }
            return
        default: return
        }
        render()
    }

    private func label(
        _ text: String, _ y: CGFloat, _ size: CGFloat, _ weight: NSFont.Weight = .regular,
        color: NSColor = .labelColor, x: CGFloat = 30, width: CGFloat = 540, height: CGFloat = 26,
        left: Bool = false
    ) {
        let field = NSTextField(wrappingLabelWithString: text)
        field.frame = NSRect(x: x, y: y, width: width, height: height)
        field.font = .systemFont(ofSize: size, weight: weight)
        field.textColor = color
        field.alignment = left ? .left : .center
        canvas.addSubview(field)
    }

    @discardableResult private func button(_ id: String, _ title: String, x: CGFloat, y: CGFloat, width: CGFloat)
        -> NSButton
    {
        let b = NSButton(title: title, target: self, action: #selector(act))
        b.identifier = .init(id)
        b.bezelStyle = .rounded
        b.controlSize = .large
        b.frame = NSRect(x: x, y: y, width: width, height: 38)
        if id == "next" {
            if !requested { b.keyEquivalent = "\r" }
            b.bezelColor = .controlAccentColor
            b.isEnabled = !recording && !(isPreview && page == .access && !allowed)
        } else if id == "skip" || id == "manual" || id == "privacy" || id == "settings" {
            b.isBordered = false
            b.contentTintColor = .linkColor
            b.font = .systemFont(ofSize: 13)
        }
        canvas.addSubview(b)
        return b
    }

    private func render() {
        for child in canvas.subviews { child.removeFromSuperview() }
        canvas.page = page
        canvas.allowed = allowed
        canvas.singlePage = accessOnly
        canvas.needsDisplay = true
        if page != .welcome && !accessOnly { button("back", "上一步", x: 26, y: 24, width: 92) }
        switch page {
        case .welcome:
            label("欢迎使用 MyPaste", 226, 32, .bold, height: 45)
            label("复制过的文字、图片和文件，随时都能找回来。", 179, 17, .medium, height: 32)
            label("历史记录只保存在这台 Mac 上，可随时暂停记录或忽略指定 App。", 146, 14, color: .secondaryLabelColor)
            button("skip", "跳过引导", x: 24, y: 24, width: 96)
            button("next", "开始使用", x: 406, y: 24, width: 166)
        case .setup:
            label("快速设置", 387, 29, .bold, height: 43)
            label("从你习惯的方式开始。以后可以在菜单栏右键打开设置。", 353, 14, color: .secondaryLabelColor)
            let items = [
                ("打开剪贴板", recording ? "按下新组合键，或按 Esc 取消" : "按快捷键调出历史记录"),
                ("保留历史", "已固定的项目会一直保留"),
                ("登录时启动", "登录 Mac 后在菜单栏中运行"),
            ]
            for (i, item) in items.enumerated() {
                let y = CGFloat(292 - 72 * i)
                label(item.0, y, 15, .semibold, x: 125, width: 226, left: true)
                label(item.1, y - 22, 13, color: .secondaryLabelColor, x: 125, width: 260, left: true)
            }
            let shortcut = owner.demo ? Binding.label(owner.settings.key("open")) : owner.shortcut.name
            button("hotkey", recording ? "请按键…" : shortcut, x: 358, y: 274, width: 176).setAccessibilityLabel(
                "更改打开剪贴板快捷键")
            let days = NSPopUpButton(frame: NSRect(x: 406, y: 202, width: 128, height: 38))
            for (title, value) in Controller.retentionOptions {
                days.addItem(withTitle: title)
                days.lastItem?.tag = value
            }
            days.selectItem(withTag: owner.settings.days)
            days.identifier = .init("days")
            days.target = self
            days.action = #selector(act)
            days.controlSize = .large
            days.setAccessibilityLabel("保留历史")
            canvas.addSubview(days)
            let login = NSSwitch(frame: NSRect(x: 487, y: 136, width: 42, height: 28))
            login.identifier = .init("login")
            login.target = self
            login.action = #selector(act)
            login.state = owner.loginEnabled ? .on : .off
            login.isEnabled = !owner.demo
            login.setAccessibilityLabel("登录时启动")
            canvas.addSubview(login)
            if owner.clipboard.denied && feedback.isEmpty {
                button("privacy", "剪贴板读取已被关闭，前往隐私设置…", x: 82, y: 78, width: 436)
            }
            button("next", "继续", x: 406, y: 24, width: 166)
        case .access:
            renderAccess()
        }
        if !feedback.isEmpty { label(feedback, 76, 13, color: .systemRed, height: 38) }
        window.recalculateKeyViewLoop()
    }

    private func renderAccess() {
        label(allowed ? "已允许粘贴到所有 App" : "粘贴到所有 App", 337, 28, .bold, height: 42)
        let gesture = owner.settings.doubleClick ? "双击" : "单击"
        let shortcut = owner.demo ? Binding.label(owner.settings.key("open")) : owner.shortcut.name
        if allowed {
            label("回到输入框，用 \(shortcut) 打开 MyPaste。", 276, 16, .medium, height: 35)
            label("\(gesture)一张卡片，内容就会粘贴到当前光标处。", 243, 16, .medium, height: 35)
            label("你可以随时在「设置 → 通用」中切换到仅复制。", 173, 14, color: .secondaryLabelColor)
            button("next", owner.settings.direct ? "完成" : "启用直接粘贴", x: 406, y: 24, width: 166)
        } else {
            label("\(gesture)卡片时，MyPaste 会向当前 App 发送 ⌘V。启动连续粘贴时会发送 ⌘C。", 304, 13, color: .secondaryLabelColor)
            let instructions = [
                "在「系统与 App 保护覆盖」中点 ＋，添加 MyPaste。",
                "点「覆盖系统保护」，允许控制整台 Mac 和所有 App。",
                "逐项确认后，点「允许系统与 App 保护覆盖」。",
            ]
            for (i, line) in instructions.enumerated() {
                label(line, 253 - CGFloat(i * 41), 14, .medium, x: 104, width: 441, height: 24, left: true)
            }
            if requested && feedback.isEmpty {
                button("settings", "打开系统设置…", x: 211, y: 81, width: 178)
            }
            if feedback.isEmpty {
                let note =
                    isPreview
                    ? "演示模式不会请求系统权限。"
                    : (requested
                        ? "已允许但还在这里？重启 MyPaste 检测权限，无需移除授权。"
                        : "该权限可访问所有数据、监控输入和控制 Mac。仅在信任 MyPaste 时允许。")
                label(note, 108, 13, color: .secondaryLabelColor, height: 32)
            }
            button("manual", "仅复制，手动 ⌘V", x: 212, y: 24, width: 176)
            button("next", requested ? "重启并检测" : "允许直接粘贴…", x: 406, y: 24, width: 166)
        }
    }
}
