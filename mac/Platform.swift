import AppKit
import ApplicationServices
import Carbon.HIToolbox
import OSLog

@MainActor
final class GlobalShortcut {
    static let pasteIndex = 1
    static let presets: [(name: String, flags: UInt32)] = [
        ("自动", 0), ("⇧⌘V", UInt32(shiftKey | cmdKey)),
        ("⌃⌥V", UInt32(controlKey | optionKey)), ("⌃⇧V", UInt32(controlKey | shiftKey)),
        ("⌃⇧⌘V", UInt32(controlKey | shiftKey | cmdKey)),
    ]
    static var pasteRunning: Bool {
        !NSRunningApplication.runningApplications(withBundleIdentifier: "com.wiheads.paste").isEmpty
    }

    private let signature: UInt32
    init(signature: UInt32 = 0x4D59_5054) { self.signature = signature }
    private(set) var binding: UInt32?
    var onOpen: (() -> Void)?
    private var key: EventHotKeyRef?
    private var handler: EventHandlerRef?
    private(set) var index = 0
    private(set) var waitingForPaste = false
    var name: String {
        if waitingForPaste { return "⇧⌘V（等待 Paste 退出）" }
        if index == -1, let binding { return Binding.label(binding) }
        return index > 0 ? Self.presets[index].name : "菜单栏图标"
    }

    func configure(preferred: Int, pasteIsRunning: Bool = GlobalShortcut.pasteRunning) -> Bool {
        // Keep the fixed shortcut selected while the original app owns it.
        // A workspace termination notification will request it again.
        if preferred == Self.pasteIndex && pasteIsRunning {
            stop()
            waitingForPaste = true
            return true
        }
        let automatic = pasteIsRunning ? [2, 3, 4] : [1, 2, 3, 4]
        for candidate in preferred == 0 ? automatic : [preferred] {
            guard (1..<Self.presets.count).contains(candidate) else { continue }
            if bind(UInt32(kVK_ANSI_V) | Self.presets[candidate].flags, index: candidate) { return true }
        }
        return false
    }

    func bind(_ value: UInt32, index candidate: Int = -1) -> Bool {
        if value == binding {
            index = candidate
            return true
        }
        let target = GetApplicationEventTarget()
        if handler == nil {
            var press = EventTypeSpec(
                eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
            let status = InstallEventHandler(
                target,
                { _, event, raw -> OSStatus in
                    guard let raw, let event else { return OSStatus(eventNotHandledErr) }
                    var eventID = EventHotKeyID()
                    guard
                        GetEventParameter(
                            event, EventParamName(kEventParamDirectObject),
                            EventParamType(typeEventHotKeyID), nil, MemoryLayout<EventHotKeyID>.size,
                            nil, &eventID) == noErr
                    else { return OSStatus(eventNotHandledErr) }
                    let signature = eventID.signature
                    let owner = Unmanaged<GlobalShortcut>.fromOpaque(raw).takeUnretainedValue()
                    return MainActor.assumeIsolated {
                        guard signature == owner.signature else { return OSStatus(eventNotHandledErr) }
                        owner.onOpen?()
                        return noErr
                    }
                }, 1, &press, Unmanaged.passUnretained(self).toOpaque(), &handler)
            guard status == noErr else { return false }
        }
        var fresh: EventHotKeyRef?
        let identity = EventHotKeyID(signature: signature, id: UInt32(max(0, candidate)))
        guard
            RegisterEventHotKey(value & 255, value & ~255, identity, target, UInt32(kEventHotKeyExclusive), &fresh)
                == noErr
        else { return false }
        if let key { UnregisterEventHotKey(key) }
        key = fresh
        binding = value
        waitingForPaste = false
        index = candidate
        return true
    }

    func stop() {
        if let key { UnregisterEventHotKey(key) }
        if let handler { RemoveEventHandler(handler) }
        key = nil
        handler = nil
        binding = nil
        index = 0
        waitingForPaste = false
    }
}

@MainActor
enum DirectPaste {
    private static let log = Logger(subsystem: "local.xsj.MyPaste", category: "DirectPaste")
    static func reportAccess() {
        // Only the permission outcome. No app identifiers or clipboard contents.
        let access = CGPreflightPostEventAccess() ? "allowed" : "not-granted"
        log.notice("Launch preflight for all apps: \(access, privacy: .public)")
    }
    static func front() -> NSRunningApplication? {
        guard let app = NSWorkspace.shared.frontmostApplication,
            app.processIdentifier > 0, app.processIdentifier != getpid()
        else { return nil }
        return app
    }

    // macOS 27.3 can authorize individual destinations. The constant exists
    // on this machine, but isn't declared in Xcode's bundled 27.0 SDK.
    static var targetKey: String? { option("kAXTrustedCheckOptionTargetBundleIdentifier") }

    private static func option(_ symbol: String) -> String? {
        guard let address = dlsym(UnsafeMutableRawPointer(bitPattern: -2), symbol)
        else { return nil }
        return address.assumingMemoryBound(to: Unmanaged<CFString>.self).pointee.takeUnretainedValue() as String
    }

    static func authorized(_ bundle: String) -> Bool {
        guard !bundle.isEmpty else { return false }
        if CGPreflightPostEventAccess() { return true }
        guard let key = targetKey else { return false }
        // Respect existing limited grants at delivery time. Never ask for
        // individual apps or count a limited grant as global access.
        let opts: [String: Any] = [key: bundle]
        return AXIsProcessTrustedWithOptions(opts as CFDictionary)
    }

    enum Delivery: Equatable {
        case requested, manual, needsAccess, noTarget, lostFocus, changed, unavailable
    }
    static func check(_ expected: pid_t, frontPID: pid_t?, copied: Int, current: Int, allowed: Bool) -> Delivery {
        guard copied == current else { return .changed }
        guard expected == frontPID, expected > 0, expected != getpid() else { return .lostFocus }
        return allowed ? .requested : .needsAccess
    }

    // Only called on an explicit paste action. Do not replay after a prompt,
    // a new copy, or a change of foreground application.
    static func send(to target: NSRunningApplication?, generation: Int, board: NSPasteboard) async -> Delivery {
        guard let target, let bundle = target.bundleIdentifier, !target.isTerminated else { return .noTarget }
        // If a menu or panel made MyPaste active, yield back to the original
        // app. Never activate it over another app the user switched to.
        if NSWorkspace.shared.frontmostApplication?.processIdentifier == getpid(),
            NSApp.keyWindow?.isVisible != true, board.changeCount == generation
        {
            NSApp.yieldActivation(to: target)
            target.activate(options: [])
        }
        let pid = target.processIdentifier
        return await deliver(
            pid: pid, generation: generation, board: board,
            frontPID: { front()?.processIdentifier },
            active: { target.isActive && !target.isTerminated },
            allowed: { authorized(bundle) })
    }

    // Wait briefly for the nonactivating panel to release the key window.
    // A different foreground process or clipboard generation cancels delivery.
    static func deliver(
        pid: pid_t, generation: Int, board: NSPasteboard, frontPID: () -> pid_t?,
        active: () -> Bool, allowed: () -> Bool
    ) async -> Delivery {
        guard pid > 0, pid != getpid() else { return .noTarget }
        for attempt in 0..<14 {
            do { try await Task.sleep(for: .milliseconds(attempt == 0 ? 45 : 20)) } catch { return .lostFocus }
            guard board.changeCount == generation else { return .changed }
            guard let front = frontPID() else { continue }
            guard front == pid else { return .lostFocus }
            guard active(), NSApp.keyWindow?.isVisible != true else { continue }
            // Permission can change between opening the strip and clicking.
            let canPost = allowed()
            let result = check(
                pid, frontPID: frontPID(), copied: generation,
                current: board.changeCount, allowed: canPost)
            guard result == .requested else { return result }
            guard !Task.isCancelled, active(), NSApp.keyWindow?.isVisible != true else { return .lostFocus }
            return postPaste(to: pid) ? .requested : .unavailable
        }
        return .lostFocus
    }

    static func postPaste(to pid: pid_t, key: Int = kVK_ANSI_V) -> Bool {
        guard pid > 0, pid != getpid(),
            let source = CGEventSource(stateID: .privateState),
            let down = CGEvent(keyboardEventSource: source, virtualKey: CGKeyCode(key), keyDown: true),
            let up = CGEvent(keyboardEventSource: source, virtualKey: CGKeyCode(key), keyDown: false)
        else { return false }
        down.flags = .maskCommand
        up.flags = .maskCommand
        down.postToPid(pid)
        up.postToPid(pid)
        return true
    }

    @discardableResult
    static func openPrivacy() -> Bool {
        if let target = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility")
        {
            return NSWorkspace.shared.open(target)
        }
        return false
    }
}

/// Requests only event-posting permission for the installed application.
/// macOS can return false without raising a consent sheet. In that case,
/// navigate to the system pane. Never infer consent from opening the pane.
@MainActor
final class PasteAuthorization {
    private static let log = Logger(subsystem: "local.xsj.MyPaste", category: "DirectPaste")
    private var task: Task<Void, Never>?
    var onReady: (() -> Void)?
    var onSettings: (() -> Void)?

    // No system UI at login or on a normal launch. Only an explicit request.
    static func shouldAskAtLaunch(demo: Bool, direct: Bool, installed: Bool, explicit: Bool) -> Bool {
        !demo && direct && installed && explicit
    }

    func startIfNeeded(demo: Bool, direct: Bool) {
        if Self.shouldAskAtLaunch(
            demo: demo, direct: direct,
            installed: Bundle.main.bundleURL.standardizedFileURL.path == "/Applications/MyPaste.app",
            explicit: CommandLine.arguments.contains("--request-direct-paste"))
        {
            request()
        }
    }

    func cancel() {
        task?.cancel()
        task = nil
    }

    // Every entry point asks macOS for the same, non-targeted permission.
    // Never infer global access from a particular destination or an open pane.
    func request() {
        cancel()
        task = Task { [weak self] in
            guard let self, !Task.isCancelled else { return }
            if !CGPreflightPostEventAccess() {
                let began = ContinuousClock.now
                _ = CGRequestPostEventAccess()
                guard !Task.isCancelled else { return }
                if !CGPreflightPostEventAccess() && began.duration(to: .now) < .seconds(1) {
                    try? await Task.sleep(for: .seconds(1))
                    if !Task.isCancelled && !CGPreflightPostEventAccess() { onSettings?() }
                }
            }
            for _ in 0..<120 {
                guard !Task.isCancelled else { return }
                if CGPreflightPostEventAccess() {
                    onReady?()
                    return
                }
                try? await Task.sleep(for: .seconds(1))
            }
        }
    }

}

@MainActor
final class Toast {
    private let panel: NSPanel
    private let label = NSTextField(labelWithString: "")
    private let settings = NSButton(title: "去授权…", target: nil, action: nil)
    private var dismissal: Task<Void, Never>?
    var onRequestAccess: (() -> Void)?
    #if PANEL_TEST
        var showingAccessHint: Bool { panel.isVisible && !settings.isHidden }
    #endif

    init() {
        panel = NSPanel(
            contentRect: NSRect(x: 0, y: 0, width: 280, height: 43),
            styleMask: [.nonactivatingPanel, .borderless], backing: .buffered, defer: false)
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.ignoresMouseEvents = true
        panel.hidesOnDeactivate = false
        panel.level = .statusBar
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient]
        let bg = NSVisualEffectView()
        bg.wantsLayer = true
        bg.material = .hudWindow
        bg.state = .active
        bg.blendingMode = .behindWindow
        bg.layer?.cornerRadius = 16
        bg.layer?.masksToBounds = true
        panel.contentView = bg
        label.font = .systemFont(ofSize: 13, weight: .medium)
        label.alignment = .center
        label.lineBreakMode = .byTruncatingTail
        bg.addSubview(label)
        settings.isHidden = true
        settings.bezelStyle = .rounded
        settings.target = self
        settings.action = #selector(openSettings)
        bg.addSubview(settings)
    }

    @objc private func openSettings() {
        dismiss()
        onRequestAccess?()
    }

    func dismiss() {
        dismissal?.cancel()
        panel.orderOut(nil)
    }

    func show(_ text: String, above: CGFloat = 0, needsAccess: Bool = false) {
        guard let screen = NSScreen.underPointer else { return }
        dismissal?.cancel()
        panel.ignoresMouseEvents = !needsAccess
        settings.title = "启用…"
        settings.isHidden = !needsAccess
        label.stringValue = text
        let frame = screen.visibleFrame
        let extra: CGFloat = needsAccess ? 88 : 0
        let width = min(frame.width - 32, max(156, label.intrinsicContentSize.width + 42 + extra))
        panel.setFrame(
            NSRect(x: frame.midX - width / 2, y: frame.minY + 34 + above, width: width, height: 42), display: true)
        label.frame = NSRect(x: 12, y: 11, width: width - 24 - extra, height: 20)
        settings.frame = NSRect(x: width - 100, y: 5, width: 92, height: 31)
        panel.orderFrontRegardless()
        dismissal = Task { [weak self] in
            try? await Task.sleep(for: .seconds(needsAccess ? 10 : 2.3))
            if !Task.isCancelled { self?.panel.orderOut(nil) }
        }
    }
}

extension NSScreen {
    @MainActor static var underPointer: NSScreen? {
        screens.first { $0.frame.contains(NSEvent.mouseLocation) } ?? main
    }
}
