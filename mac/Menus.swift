import AppKit

private final class ActionItem: NSMenuItem {
    var run: (() -> Void)?
    @objc func fire() { run?() }
}

@MainActor
extension NSMenu {
    @discardableResult func option(
        _ title: String, symbol: String? = nil, checked: Bool = false, enabled: Bool = true,
        perform: @escaping () -> Void
    ) -> NSMenuItem {
        let item = ActionItem(title: title, action: #selector(ActionItem.fire), keyEquivalent: "")
        item.target = item
        item.run = perform
        if let symbol { item.image = NSImage(systemSymbolName: symbol, accessibilityDescription: title) }
        item.state = checked ? .on : .off
        item.isEnabled = enabled
        addItem(item)
        return item
    }
    func child(_ title: String, symbol: String? = nil) -> NSMenu {
        let child = NSMenu(title: title)
        child.autoenablesItems = false
        let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        if let symbol { item.image = NSImage(systemSymbolName: symbol, accessibilityDescription: title) }
        item.submenu = child
        addItem(item)
        return child
    }
    func separator() { addItem(.separator()) }
}

extension Controller {
    private func popup(_ menu: NSMenu, at view: NSView, event: NSEvent? = nil) {
        let wasLocked = strip.locked
        strip.locked = true
        defer { strip.locked = wasLocked }
        if let event {
            NSMenu.popUpContextMenu(menu, with: event, for: view)
        } else {
            menu.popUp(positioning: nil, at: NSPoint(x: 0, y: view.isFlipped ? view.bounds.maxY + 5 : -4), in: view)
        }
    }

    func setPause(_ until: Int64) {
        settings.pauseUntil = until
        savePreferences()
        notify(settings.paused ? "已暂停记录" : "已恢复记录")
    }

    func mainMenu(at view: NSView) {
        let menu = NSMenu()
        menu.autoenablesItems = false
        menu.option("MyPaste    \(shortcutName)", symbol: "doc.on.clipboard") { [self] in toggle() }
        menu.option("设置…    ⌘,", symbol: "gearshape") { [self] in showPreferences() }
        menu.option("使用引导…", symbol: "sparkles") { [self] in showGuide() }
        menu.option("连续粘贴    \(Binding.label(settings.key("stack")))", symbol: "square.stack.3d.up") { [self] in
            if strip.visible { queueClips(strip.stackSelection.map(\.id)) } else { stack.start() }
        }
        if stack.queue.canUndo {
            menu.option("撤销移出队列", symbol: "arrow.uturn.backward") { [self] in stack.restore() }
        }
        if lastUndo != nil { menu.option("撤销上次修改    ⌘Z") { [self] in undoLast() } }
        menu.option("新建文本项…    ⌘N", symbol: "square.and.pencil") { [self] in
            if !strip.visible { present() }
            inspect(nil, editing: true)
        }
        menu.option("新建分类…    ⇧⌘N", symbol: "plus.circle") { [self] in changeBoard(nil) }
        menu.separator()
        if settings.paused {
            menu.option("恢复记录", symbol: "play") { [self] in setPause(0) }
        } else {
            let pause = menu.child("暂停记录", symbol: "pause")
            for (name, mins) in [("5 分钟", 5), ("15 分钟", 15), ("1 小时", 60), ("直到手动恢复", 0)] {
                pause.option(name) { [self] in setPause(mins == 0 ? -1 : timestamp() + Int64(mins) * 60_000) }
            }
        }
        let output = menu.child("粘贴方式", symbol: "arrow.turn.down.left")
        output.option("粘贴到原应用", checked: settings.direct) { [self] in
            settings.direct = true
            savePreferences()
        }
        output.option("只复制到剪贴板", checked: !settings.direct) { [self] in
            guide.cancelPendingActivation()
            settings.direct = false
            savePreferences()
        }
        output.separator()
        output.option("始终以纯文本粘贴文字", checked: settings.plain) { [self] in
            settings.plain.toggle()
            savePreferences()
        }
        if !demo {
            output.separator()
            output.option("在所有 App 中直接粘贴…") { [self] in
                requestPasteAccess()
            }
        }
        if !demo && settings.direct && !CGPreflightPostEventAccess() {
            menu.option("启用直接粘贴…", symbol: "hand.raised") { [self] in
                requestPasteAccess()
            }
        }
        let preferences = menu.child("快速设置", symbol: "gearshape")
        let keys = preferences.child("激活快捷键")
        for (idx, preset) in GlobalShortcut.presets.enumerated() {
            keys.option(
                preset.name, checked: settings.keys["open"] == nil && idx == settings.shortcut, enabled: !demo
            ) { [self] in
                if shortcut.configure(preferred: idx) {
                    settings.keys["open"] = nil
                    settings.shortcut = idx
                    savePreferences()
                } else {
                    notify("快捷键已被占用，仍使用 \(shortcut.name)")
                }
            }
        }
        preferences.option("复制与粘贴音效", checked: settings.sound) { [self] in
            settings.sound.toggle()
            savePreferences()
        }
        let retention = preferences.child("保留历史")
        for (name, days) in Self.retentionOptions {
            retention.option(name, checked: days == settings.days) { [self] in
                changeRetention(days)
            }
        }
        let ignored = preferences.child("忽略应用")
        populateIgnored(ignored)
        if clipboard.denied && !demo {
            menu.option("打开剪贴板隐私设置…", symbol: "lock") { [self] in
                dismiss()
                if let url = URL(string: "x-apple.systempreferences:com.apple.settings.PrivacySecurity.extension") {
                    NSWorkspace.shared.open(url)
                }
            }
        }
        menu.separator()
        menu.option("清除历史记录…", symbol: "trash") { [self] in
            guard confirm("清除 MyPaste 历史记录？", "分类中的固定内容仍会保留。不会清除系统剪贴板或原版 Paste 的数据。", "清除") else { return }
            perform { [self] in
                try await history.call(Request(op: "clear"))
                lastUndo = nil
                stack.stop()
                strip.thumbnails.clear()
                strip.refresh(reset: true)
            }
        }
        menu.option("退出 MyPaste", symbol: "power") { NSApp.terminate(nil) }
        popup(menu, at: view)
    }

    func context(_ clips: [Clip], at view: NSView, event: NSEvent) {
        guard let first = clips.first else { return }
        let menu = NSMenu()
        menu.autoenablesItems = false
        let count = clips.count == 1 ? "" : " \(clips.count) 项"
        menu.option("粘贴\(count)    ↩", symbol: "arrow.turn.down.left") { [self] in send(clips, mode: .normal) }
        menu.option("复制\(count)    ⌘C", symbol: "doc.on.doc") { [self] in send(clips, mode: .copy) }
        menu.option(stack.active ? "加入连续粘贴队列" : "创建连续粘贴队列", symbol: "square.stack.3d.up") { [self] in
            queueClips(clips.map(\.id))
        }
        if clips.allSatisfy({ $0.kind == .image }) && !demo {
            menu.option("复制为图片文件", symbol: "photo.on.rectangle") { [self] in send(clips, mode: .copyFiles) }
        }
        if clips.count == 1, first.kind == .files, !first.snippet.contains("\n"),
            ImageFiles.isImagePath(first.snippet), !demo
        {
            menu.option("复制图片内容", symbol: "photo") { [self] in send(clips, mode: .copyImage) }
        }
        if clips.allSatisfy({ !$0.kind.isImage }) {
            menu.option("以纯文本粘贴    ⇧↩") { [self] in send(clips, mode: .plain) }
            menu.option("复制为纯文本    ⌥⌘C") { [self] in send(clips, mode: .copyPlain) }
        }
        menu.separator()
        let pin = menu.child("固定到", symbol: "pin")
        for board in strip.boards {
            pin.option(board.name, checked: clips.allSatisfy { $0.board == board.id }) { [self] in
                pinClips(clips, to: board.id)
            }
        }
        pin.option("新建分类…") { [self] in changeBoard(nil, clips: clips) }
        if clips.contains(where: { $0.board != nil }) {
            menu.option("取消固定", symbol: "pin.slash") { [self] in pinClips(clips, to: nil) }
        }
        if clips.count == 1 {
            menu.separator()
            menu.option("预览    空格", symbol: "eye") { [self] in inspect(first, editing: false) }
            if first.kind.editable {
                menu.option("编辑文本…    ⌘E", symbol: "pencil") { [self] in inspect(first, editing: true) }
            }
            menu.option("重命名…    ⌘R") { [self] in rename(first) }
            if (first.kind == .link || first.kind == .files) && !demo {
                menu.option("打开    ⌘O", symbol: "arrow.up.right.square") { [self] in openClip(first) }
            }
            if first.kind == .files && !demo {
                menu.option("在 Finder 中显示", symbol: "folder") { [self] in
                    perform { [self] in
                        let parts = try await history.read([first.id])
                        let files = parts.compactMap {
                            $0[Formats.file].flatMap { URL(dataRepresentation: $0, relativeTo: nil) }
                        }.filter(\.isFileURL)
                        dismiss()
                        NSWorkspace.shared.activateFileViewerSelecting(files)
                    }
                }
            }
        }
        menu.separator()
        menu.option("删除\(count)…    ⌫", symbol: "trash") { [self] in delete(clips) }
        popup(menu, at: view, event: event)
    }

    func filterMenu(at view: NSView) {
        perform { [self] in
            let sources = try await history.call(Request(op: "sources")).sources ?? []
            guard strip.visible else { return }
            let menu = NSMenu()
            let q = strip.query
            if q.board != nil {
                menu.option("搜索所有分类") { [self] in
                    var next = q
                    next.board = nil
                    strip.filterBy(next)
                }
            }
            let typeMenu = menu.child("类型", symbol: "square.stack")
            let sourceMenu = menu.child("来源应用", symbol: "app")
            let ageMenu = menu.child("复制时间", symbol: "clock")
            for kind in ClipKind.allCases {
                typeMenu.option(kind.name, symbol: kind.symbol, checked: q.kind == kind) { [self] in
                    var next = q
                    next.kind = q.kind == kind ? nil : kind
                    strip.filterBy(next)
                }
            }
            for source in sources where source.count == 2 {
                sourceMenu.option(source[1], checked: q.source == source[0]) { [self] in
                    var next = q
                    next.source = q.source == source[0] ? nil : source[0]
                    strip.filterBy(next)
                }
            }
            for days in [1, 7, 30] {
                ageMenu.option("最近 \(days) 天") { [self] in
                    var next = q
                    next.since = timestamp() - Int64(days) * 86_400_000
                    strip.filterBy(next)
                }
            }
            menu.separator()
            menu.option("清除筛选") { [self] in strip.filterBy(Query(board: q.board, text: q.text)) }
            popup(menu, at: view)
        }
    }
}
extension Controller {
    private func withDialog<T>(_ action: () -> T) -> T {
        let wasLocked = strip.locked
        strip.locked = true
        defer {
            strip.locked = wasLocked
            if strip.visible { strip.window.makeKeyAndOrderFront(nil) }
        }
        return action()
    }

    func confirm(_ title: String, _ details: String, _ ok: String) -> Bool {
        withDialog {
            let alert = NSAlert()
            alert.messageText = title
            alert.informativeText = details
            alert.addButton(withTitle: ok).hasDestructiveAction = true
            alert.addButton(withTitle: "取消")
            alert.window.level = .popUpMenu
            return alert.runModal() == .alertFirstButtonReturn
        }
    }

    private func prompt(_ title: String, value: String, placeholder: String) -> String? {
        withDialog {
            let alert = NSAlert()
            alert.messageText = title
            alert.addButton(withTitle: "保存")
            alert.addButton(withTitle: "取消")
            let input = NSTextField(frame: NSRect(x: 0, y: 0, width: 290, height: 28))
            input.placeholderString = placeholder
            input.stringValue = value
            alert.accessoryView = input
            alert.window.level = .popUpMenu
            alert.window.initialFirstResponder = input
            guard alert.runModal() == .alertFirstButtonReturn else { return nil }
            return input.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        }
    }

    func changeBoard(_ board: Board?, clips: [Clip] = []) {
        guard
            let name = prompt(
                board == nil ? "新建分类" : "重命名分类", value: board?.name ?? "", placeholder: "例如「常用」或「设计素材」")
        else { return }
        let color = board?.color ?? Art.pinColors[strip.boards.count % Art.pinColors.count]
        perform { [self] in
            let response = try await history.call(Request(op: "setBoard", id: board?.id, name: name, color: color))
            if !clips.isEmpty {
                try await history.call(Request(op: "pin", ids: clips.map(\.id), board: response.id))
            }
            strip.refresh(boards: true)
        }
    }

    func boardMenu(_ board: Board, at view: NSView, event: NSEvent) {
        let menu = NSMenu()
        menu.option("重命名…") { [self] in changeBoard(board) }
        let colors = menu.child("分类颜色")
        for (i, name) in ["橙色", "红色", "绿色", "蓝色", "紫色", "粉色", "青色"].enumerated() {
            let color = Art.pinColors[i]
            colors.option(name, checked: color == board.color) { [self] in
                perform { [self] in
                    try await history.call(Request(op: "setBoard", id: board.id, name: board.name, color: color))
                    strip.refresh(boards: true)
                }
            }
        }
        menu.option("删除分类…") { [self] in
            guard confirm("删除「\(board.name)」？", "分类中的内容将回到剪贴板历史。", "删除") else { return }
            perform { [self] in
                try await history.call(Request(op: "removeBoard", id: board.id))
                strip.refresh(reset: true, boards: true)
            }
        }
        popup(menu, at: view, event: event)
    }

    private func pinClips(_ clips: [Clip], to board: ClipID?) {
        perform { [self] in
            try await history.call(Request(op: "pin", ids: clips.map(\.id), board: board))
            strip.refresh()
        }
    }

    func delete(_ clips: [Clip]) {
        guard confirm("删除选中的 \(clips.count) 项？", "会同时移除 MyPaste 中的固定记录。原始文件不受影响。", "删除") else { return }
        perform { [self] in
            let removed = clips.map(\.id)
            let canUndo = try await history.call(Request(op: "delete", ids: removed)).allowed == true
            lastUndo = nil
            if canUndo {
                lastUndo = { [weak self] in
                    try await self?.history.call(Request(op: "restore"))
                    self?.strip.refresh()
                }
            }
            if stack.queue.rows.contains(where: { removed.contains($0.clip.id) }) || stack.queue.canUndo {
                stack.stop()
            }
            for id in removed { strip.thumbnails.remove(id) }
            strip.refresh()
        }
    }

    func rename(_ clip: Clip) {
        guard let name = prompt("重命名", value: clip.title, placeholder: clip.kind.name) else { return }
        perform { [self] in
            try await history.call(Request(op: "rename", id: clip.id, title: name))
            lastUndo = { [weak self] in
                try await self?.history.call(Request(op: "rename", id: clip.id, title: clip.title))
                self?.strip.refresh()
            }
            strip.refresh()
        }
    }
}

extension Controller {
    func undoLast() {
        guard let undo = lastUndo else {
            if stack.queue.canUndo { stack.restore() }
            return
        }
        lastUndo = nil
        perform { try await undo() }
    }
    func openClip(_ clip: Clip) {
        guard !demo, clip.kind == .link || clip.kind == .files else { return }
        perform { [self] in
            let parts = try await history.read([clip.id])
            guard strip.visible else { return }
            let url = clip.kind == .link ? Rich.link(parts) : Rich.files(parts).first
            guard let url else { throw Failure("无法打开该项目") }
            dismiss()
            if !NSWorkspace.shared.open(url) { throw Failure("无法打开，请检查原文件或链接") }
        }
    }
}

extension Controller {
    func manageIgnored(at view: NSView) {
        let menu = NSMenu()
        menu.autoenablesItems = false
        populateIgnored(menu)
        popup(menu, at: view)
    }
    private func populateIgnored(_ ignored: NSMenu) {
        ignored.option("密码与临时标记默认忽略", enabled: false) {}
        ignored.option("选择应用…", enabled: !demo) { [self] in
            withDialog {
                let picker = NSOpenPanel()
                picker.allowedContentTypes = [.applicationBundle]
                picker.directoryURL = URL(filePath: "/Applications")
                picker.allowsMultipleSelection = true
                if picker.runModal() == .OK {
                    for url in picker.urls {
                        guard let bundle = Bundle(url: url)?.bundleIdentifier, !settings.ignored.contains(bundle)
                        else { continue }
                        settings.ignored.append(bundle)
                    }
                    savePreferences()
                }
            }
        }
        for app in settings.ignored {
            ignored.option("恢复记录 \(app)") { [self] in
                settings.ignored.removeAll { $0 == app }
                savePreferences()
            }
        }
    }
}
