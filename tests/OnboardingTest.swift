import AppKit
import Carbon.HIToolbox

extension PanelTest {
    static func onboarding(_ c: Controller) async throws {
        let show = Onboarding.shouldShow
        try check(show(false, [], false) && !show(false, [], true), "show guide once for new and upgrading users")
        try check(show(false, ["--background"], false), "background launch keeps guide pending for interaction")
        try check(
            !show(true, [], false) && show(true, ["--onboarding"], false),
            "guide preview requires explicit demo option")
        try check(
            !show(false, ["--request-direct-paste"], false), "explicit request avoids overlapping first launch UI")
        let g = c.guide
        let suite = "MyPasteGuide-\(UUID().uuidString)"
        guard let defaults = UserDefaults(suiteName: suite) else { throw Failure("test defaults") }
        defer {
            defaults.removePersistentDomain(forName: suite)
            g.testDefaults = nil
        }
        let originalIcon = NSApp.applicationIconImage
        if let icon = NSImage(contentsOfFile: "dist/MyPaste.app/Contents/Resources/AppIcon.icns") {
            NSApp.applicationIconImage = icon
        }
        defer { NSApp.applicationIconImage = originalIcon }
        g.testDefaults = defaults
        let baseline = c.clipboard.board.changeCount
        let original = c.settings!
        func control<T: NSControl>(_ id: String, _ type: T.Type) throws -> T {
            guard let match = g.view.subviews.first(where: { $0.identifier?.rawValue == id }) as? T else {
                throw Failure("Missing \(id)")
            }
            return match
        }
        func press(_ id: String) throws { try control(id, NSButton.self).performClick(nil) }
        func record(_ key: Int, flags: NSEvent.ModifierFlags) throws {
            try press("hotkey")
            guard let win = g.view.window,
                let e = NSEvent.keyEvent(
                    with: .keyDown, location: .zero, modifierFlags: flags, timestamp: 0,
                    windowNumber: win.windowNumber, context: nil, characters: "", charactersIgnoringModifiers: "",
                    isARepeat: false, keyCode: UInt16(key))
            else { throw Failure("guide hotkey event") }
            win.sendEvent(e)
        }
        c.dismiss()
        c.pendingGuide = true
        c.present()
        try check(
            g.visible && g.page == .welcome && !c.strip.visible && !g.completed,
            "first interactive open shows guide without a strip")
        try renderView(g.view, name: "welcome")
        c.toggle()
        try check(
            g.visible && !c.strip.visible && c.outsideClickMonitor == nil,
            "shortcut during guide does not open another panel")
        try press("next")
        let login = try control("login", NSSwitch.self)
        try check(
            g.page == .setup && !login.isEnabled && c.settings.days == original.days,
            "setup honors saved settings and demo has no login side effect")
        try renderView(g.view, name: "quick-start")
        try record(kVK_ANSI_V, flags: [.command])
        try check(c.settings.key("open") == original.key("open"), "guide rejects reserved paste shortcut")
        try record(kVK_ANSI_U, flags: [.control, .option])
        try check(
            c.settings.key("open") == UInt32(kVK_ANSI_U) | Binding.control | Binding.option,
            "guide records a new shortcut")
        let days = try control("days", NSPopUpButton.self)
        days.selectItem(withTag: 0)
        _ = days.sendAction(days.action, to: days.target)
        try check(c.settings.days == 0, "guide changes retention via shared settings")
        try press("next")
        let enable = try control("next", NSButton.self)
        try check(
            g.page == .access && !g.allowed && !enable.isEnabled, "global access screen never prompts in demo")
        var requests = 0
        var restarts = 0
        g.testRestart = { restarts += 1 }
        defer { g.testRestart = nil }
        g.testRequest = { requests += 1 }
        defer { g.testRequest = nil }
        try press("back")
        try press("next")
        try check(requests == 0, "no global permission request on page navigation")
        try renderView(g.view, name: "access")
        g.view.appearance = NSAppearance(named: .aqua)
        try renderView(g.view, name: "access-light")
        g.view.appearance = nil
        try press("next")
        try check(requests == 1 && !g.allowed, "explicit enable triggers one global request and waits")
        try renderView(g.view, name: "access-pending")
        try press("next")
        try check(requests == 1 && restarts == 1, "restart rechecks permission without another consent request")
        g.settingsOpened(true)
        try check(!g.allowed && g.visible, "opening privacy settings is not authorization")
        try press("back")
        try check(g.page == .setup, "back navigation from permissions")
        try press("next")
        try press("manual")
        try check(
            !c.settings.direct && !g.visible && g.completed,
            "copy only completes onboarding and persists completion")
        c.present()
        try check(c.strip.visible && !g.visible, "subsequent open shows history")
        c.showGuide(accessOnly: true)
        try check(
            g.visible && g.page == .access && !c.strip.visible && !c.settings.direct,
            "settings shortcut shows permissions without enabling access")
        g.simulateAccess = true
        g.refreshAccess()
        try check(g.allowed && !c.settings.direct, "simulated global grant waits for confirmation in manual mode")
        try renderView(g.view, name: "access-ready")
        g.simulateAccess = false
        try press("next")
        try check(!g.allowed && g.visible && !c.settings.direct, "revocation before click cannot finish as allowed")
        g.simulateAccess = true
        g.refreshAccess()
        try press("next")
        try check(!g.visible && c.settings.direct, "finish turns on direct paste after simulated grant")
        defaults.removeObject(forKey: Onboarding.completionKey)
        c.settings.direct = false
        g.simulateAccess = false
        c.showGuide()
        try press("next")
        try press("next")
        try press("next")
        g.simulateAccess = true
        g.refreshAccess()
        try check(
            c.settings.direct && g.completed && !g.visible,
            "grant after explicit request auto-finishes and enables direct paste")
        try check(!g.resumeIfGranted(), "completed request cannot run on subsequent launch")
        c.settings.direct = false
        g.simulateAccess = false
        c.showGuide(accessOnly: true)
        try press("next")
        try press("manual")
        g.simulateAccess = true
        try check(
            !g.resumeIfGranted() && !c.settings.direct,
            "manual selection cancels pending activation even if macOS later grants")
        g.simulateAccess = false
        c.showGuide(accessOnly: true)
        try press("next")
        c.isSending = true
        try press("next")
        c.isSending = false
        try check(restarts == 1 && !c.settings.direct && g.visible, "busy session prevents restart")
        try press("next")
        try check(
            restarts == 2 && !g.resumeIfGranted() && !c.settings.direct,
            "restart denied by macOS leaves manual mode unchanged")
        try press("next")
        g.simulateAccess = true
        try check(
            g.resumeIfGranted() && c.settings.direct && !g.resumeIfGranted(),
            "fresh process check consumes explicit intent once and restores direct paste")
        g.view.window?.close()
        defaults.removeObject(forKey: Onboarding.completionKey)
        c.showGuide()
        try press("skip")
        try check(
            g.completed && !g.visible && c.settings.direct,
            "skip suppresses repeated onboarding without changing paste mode")
        try check(
            c.clipboard.board.changeCount == baseline, "onboarding never writes to clipboard or replays a paste")
        c.settings = original
        c.savePreferences()
    }
}
