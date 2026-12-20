import AppKit
import Carbon.HIToolbox
import ServiceManagement

extension Controller {
    static var loginLaunch: Bool {
        NSAppleEventManager.shared().currentAppleEvent?.paramDescriptor(forKeyword: keyAEPropData)?.enumCodeValue
            == keyAELaunchedAsLogInItem
    }
    static let retentionOptions = [("1 天", 1), ("7 天", 7), ("30 天", 30), ("90 天", 90), ("1 年", 365), ("永久", 0)]

    func changeRetention(_ days: Int) {
        guard days != settings.days else { return }
        if days > 0 && (settings.days == 0 || days < settings.days) {
            guard confirm("缩短历史保留时间？", "到期的未固定内容将被删除。", "更改") else { return }
        }
        settings.days = days
        savePreferences(clean: true)
    }

    var loginEnabled: Bool { !demo && SMAppService.mainApp.status == .enabled }

    func toggleLogin() -> String {
        guard !demo else { return "" }
        let service = SMAppService.mainApp
        do {
            if service.status == .enabled {
                try service.unregister()
            } else if service.status == .requiresApproval {
                SMAppService.openSystemSettingsLoginItems()
            } else {
                try service.register()
                if service.status == .requiresApproval { return "请在系统设置的登录项中允许 MyPaste。" }
            }
        } catch { return error.localizedDescription }
        return ""
    }

    func showPreferences() {
        if guide.visible {
            guide.focus()
            return
        }
        guard !inspector.isEditing else { return }
        dismiss()
        if preferences == nil { preferences = Preferences(self) }
        preferences?.show()
        stack.updateKeys()
    }

    func setBinding(_ name: String, _ raw: UInt32) throws {
        let existing = ["open", "stack", "next", "previous"].filter { $0 != name }.map { id in
            id == "open" ? shortcut.binding ?? settings.key(id) : settings.key(id)
        }
        let reserved: Set<UInt32> = [
            Binding.paste, Binding.all, UInt32(kVK_ANSI_C) | Binding.command, UInt32(kVK_ANSI_Q) | Binding.command,
            UInt32(kVK_ANSI_W) | Binding.command, UInt32(kVK_ANSI_X) | Binding.command,
            UInt32(kVK_ANSI_A) | Binding.command, UInt32(kVK_ANSI_Z) | Binding.command,
            UInt32(kVK_ANSI_F) | Binding.command,
        ]
        guard raw & (Binding.command | Binding.control | Binding.option) != 0,
            !existing.contains(raw), !reserved.contains(raw)
        else { throw Failure("请使用未占用的组合键，包含 ⌘、⌃ 或 ⌥") }
        if !demo, name == "open" || name == "stack" {
            guard (name == "open" ? shortcut : stackKey).bind(raw) else { throw Failure("这个快捷键已被其他应用占用") }
        }
        settings.keys[name] = raw
        savePreferences()
    }
}
final class PrefWindow: NSPanel {
    var capture: ((NSEvent) -> Bool)?
    override var canBecomeKey: Bool { true }
    override func sendEvent(_ e: NSEvent) {
        if e.type == .keyDown, capture?(e) == true { return }
        super.sendEvent(e)
    }
}

@MainActor final class Preferences: NSObject, NSWindowDelegate {
    unowned let owner: Controller
    private let window = PrefWindow(
        contentRect: NSRect(x: 0, y: 0, width: 548, height: 430), styleMask: [.titled, .closable],
        backing: .buffered, defer: false)
    private let tabs = NSSegmentedControl(
        labels: ["通用", "快捷键", "隐私与权限"], trackingMode: .selectOne, target: nil, action: nil)
    private let body = NSView(frame: NSRect(x: 24, y: 20, width: 500, height: 345))
    private var recording: String?
    private var feedback = ""
    var visible: Bool { window.isVisible }
    var view: NSView { window.contentView! }

    init(_ owner: Controller) {
        self.owner = owner
        super.init()
        window.isReleasedWhenClosed = false
        window.hidesOnDeactivate = false
        window.title = "MyPaste 设置"
        window.delegate = self
        tabs.frame = NSRect(x: 98, y: 377, width: 352, height: 32)
        tabs.target = self
        tabs.action = #selector(tabChanged)
        tabs.selectedSegment = 0
        view.addSubview(tabs)
        view.addSubview(body)
        window.capture = { [weak self] e in self?.key(e) ?? false }
        window.center()
    }
    func show() {
        render()
        if !owner.demo { NSApp.activate() }
        window.makeKeyAndOrderFront(nil)
    }
    func close() { window.close() }
    func windowWillClose(_ notification: Notification) {
        recording = nil
        Task { [weak self] in self?.owner.stack.updateKeys() }
    }
    @objc func tabChanged() {
        recording = nil
        feedback = ""
        render()
    }
    func showTab(_ index: Int) {
        tabs.selectedSegment = index
        tabChanged()
    }
    private func key(_ e: NSEvent) -> Bool {
        if let name = recording {
            feedback = ""
            if e.keyCode != kVK_Escape {
                do { try owner.setBinding(name, Binding.value(e)) } catch { feedback = error.localizedDescription }
            }
            recording = nil
            render()
            return true
        }
        if e.keyCode == kVK_Escape || (e.modifierFlags.contains(.command) && e.keyCode == kVK_ANSI_W) {
            close()
            return true
        }
        return false
    }
    private func label(_ text: String, _ y: Int, small: Bool = false) {
        let field = NSTextField(wrappingLabelWithString: text)
        field.frame = NSRect(x: 8, y: y, width: 485, height: small ? 42 : 23)
        field.font = .systemFont(ofSize: small ? 12 : 13, weight: small ? .regular : .medium)
        field.textColor = small ? .secondaryLabelColor : .labelColor
        body.addSubview(field)
    }
    @discardableResult private func button(_ id: String, _ text: String, _ y: Int, checked: Bool? = nil) -> NSButton
    {
        let b: NSButton
        if let checked {
            b = NSButton(checkboxWithTitle: text, target: self, action: #selector(action(_:)))
            b.state = checked ? .on : .off
            b.frame = NSRect(x: 8, y: y, width: 480, height: 25)
        } else {
            b = NSButton(title: text, target: self, action: #selector(action(_:)))
            b.frame = NSRect(x: 310, y: y, width: 183, height: 31)
        }
        b.identifier = NSUserInterfaceItemIdentifier(id)
        body.addSubview(b)
        return b
    }
    private func popup(_ id: String, _ values: [String], _ index: Int, _ y: Int) {
        let pop = NSPopUpButton(frame: NSRect(x: 310, y: y, width: 182, height: 30))
        pop.addItems(withTitles: values)
        pop.selectItem(at: index)
        pop.identifier = NSUserInterfaceItemIdentifier(id)
        pop.target = self
        pop.action = #selector(action(_:))
        body.addSubview(pop)
    }
    private func render() {
        for v in body.subviews { v.removeFromSuperview() }
        let s: Settings = owner.settings
        switch tabs.selectedSegment {
        case 0:
            label("选中卡片后", 309)
            popup("direct", ["自动粘贴到原应用", "仅复制，手动 ⌘V"], s.direct ? 0 : 1, 309)
            label("自动粘贴缺少权限时会先复制。手动粘贴和拖放不需要控制其他应用。", 263, small: true)
            button("click", "双击粘贴，单击只选中", 237, checked: s.doubleClick)
            button("plain", "始终以纯文本粘贴文字", 202, checked: s.plain)
            button("sound", "复制与粘贴音效", 167, checked: s.sound)
            button("icon", "显示菜单栏图标", 132, checked: !s.hideIcon).isEnabled = !owner.demo
            let login = owner.loginEnabled
            button("login", "登录时启动 MyPaste", 97, checked: login).isEnabled = !owner.demo
            label("保留历史", 54)
            popup(
                "days", Controller.retentionOptions.map { $0.0 },
                Controller.retentionOptions.firstIndex { $0.1 == s.days } ?? 2, 54)
            label(feedback.isEmpty ? "固定内容不会因历史过期而被删除。" : feedback, 0, small: true)
        case 1:
            for (i, pair) in [
                ("open", "打开或收起 MyPaste"), ("stack", "连续粘贴"), ("previous", "上一个分类"), ("next", "下一个分类"),
            ].enumerated() {
                let (id, name) = pair
                let y = 308 - i * 43
                label(name, y)
                let key = id == "open" ? owner.shortcut.binding ?? s.key(id) : s.key(id)
                button(id, recording == id ? "按下快捷键…" : Binding.label(key), y)
            }
            for (i, id) in ["quick", "plainMod"].enumerated() {
                label(i == 0 ? "快速粘贴 1–9" : "纯文本模式", 133 - i * 42)
                popup(
                    id, ["⌘ Command", "⇧ Shift", "⌃ Control", "⌥ Option"],
                    Binding.modifiers.firstIndex(of: s.key(i == 0 ? id : "plain")) ?? 0, 133 - i * 42)
            }
            button("reset", "恢复默认快捷键", 51)
            label(feedback.isEmpty ? "录制时按 Esc 取消。⌥⌘C 复制为纯文本，⌃⌥⌘V 粘贴整个队列。" : feedback, 0, small: true)
        default:
            label("剪贴板读取", 308)
            button("read", "打开隐私设置…", 308).isEnabled = !owner.demo
            label("历史只保存在本机。密码管理器和带保密、临时标记的内容默认跳过，普通文本中的密码仍可能被记录。", 254, small: true)
            let ready = !owner.demo && CGPreflightPostEventAccess()
            label(ready ? "自动粘贴  ·  所有 App 已授权" : "自动粘贴", 217)
            button("access", ready && s.direct ? "已启用" : "启用自动粘贴…", 217).isEnabled =
                !owner.demo && !(ready && s.direct)
            label("允许 MyPaste 在所有 App 中发送 ⌘V 和连续粘贴时的 ⌘C。点「启用」查看系统授权步骤。", 161, small: true)
            label("忽略的应用  ·  \(s.ignored.count)", 126)
            button("ignore", "管理忽略列表…", 126).isEnabled = !owner.demo
            label("记录状态", 80)
            button("pause", s.paused ? "恢复记录" : "暂停记录", 80)
            label(feedback.isEmpty ? "本地数据库未单独加密。复制敏感内容前可先暂停记录。" : feedback, 8, small: true)
        }
    }
    @objc private func action(_ control: NSControl) {
        guard let id = control.identifier?.rawValue else { return }
        feedback = ""
        let i = (control as? NSPopUpButton)?.indexOfSelectedItem ?? 0
        switch id {
        case "open", "stack", "previous", "next":
            recording = id
            render()
            return
        case "reset":
            owner.settings.keys = [:]
            owner.settings.shortcut = 1
            owner.register()
        case "direct":
            owner.guide.cancelPendingActivation()
            owner.settings.direct = i == 0
        case "plain": owner.settings.plain.toggle()
        case "click": owner.settings.doubleClick.toggle()
        case "sound": owner.settings.sound.toggle()
        case "icon":
            if owner.shortcut.index == 0 && !owner.settings.hideIcon {
                feedback = "先设置可用的激活快捷键，才能隐藏图标。"
            } else {
                owner.settings.hideIcon.toggle()
            }
        case "login":
            feedback = owner.toggleLogin()
            render()
            return
        case "days":
            owner.changeRetention(Controller.retentionOptions[i].1)
            render()
            return
        case "quick", "plainMod":
            let key = id == "quick" ? "quick" : "plain"
            if owner.settings.key(key == "quick" ? "plain" : "quick") == Binding.modifiers[i] {
                feedback = "快速粘贴与纯文本请选择不同的修饰键。"
            } else {
                owner.settings.keys[key] = Binding.modifiers[i]
            }
        case "pause": owner.setPause(owner.settings.paused ? 0 : -1)
        case "access":
            owner.requestPasteAccess()
            return
        case "read":
            if let url = URL(string: "x-apple.systempreferences:com.apple.settings.PrivacySecurity.extension") {
                NSWorkspace.shared.open(url)
            }
        case "ignore": owner.manageIgnored(at: control)
        default: break
        }
        owner.savePreferences()
        render()
    }
}
