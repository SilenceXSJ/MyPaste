import AppKit
import Carbon.HIToolbox

enum Binding {
    static let command = UInt32(cmdKey), shift = UInt32(shiftKey), option = UInt32(optionKey),
        control = UInt32(controlKey)
    static let stack = UInt32(kVK_ANSI_C) | command | shift
    static let paste = UInt32(kVK_ANSI_V) | command
    static let all = paste | option | control
    static let defaults: [String: UInt32] = [
        "open": paste | shift, "stack": stack, "next": UInt32(kVK_RightArrow) | command,
        "previous": UInt32(kVK_LeftArrow) | command, "quick": command, "plain": shift,
    ]
    static let modifiers = [command, shift, control, option]
    static let names: [Int: String] = {
        var map = [
            kVK_LeftArrow: "←", kVK_RightArrow: "→", kVK_UpArrow: "↑", kVK_DownArrow: "↓", kVK_Space: "空格",
            kVK_Return: "↩", kVK_Tab: "⇥",
        ]
        let codes = [
            0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 11, 12, 13, 14, 15, 16, 17, 18, 19, 20, 21, 22, 23, 24, 25, 26, 27, 28,
            29, 30, 31, 32, 33, 34, 35, 37, 38, 39, 40, 41, 42, 43, 44, 45, 46, 47, 50,
        ]
        for (code, char) in zip(
            codes, "ASDFHGZXCVBQWERYT123465=97-80]OU[IPLJ'K;\\,/NM.\u{60}".replacingOccurrences(of: " ", with: ""))
        { map[code] = String(char) }
        for (i, c) in [122, 120, 99, 118, 96, 97, 98, 100, 101, 109, 103, 111].enumerated() { map[c] = "F\(i+1)" }
        return map
    }()
    static func symbols(_ raw: UInt32) -> String {
        var name = ""
        if raw & control != 0 { name += "⌃" }
        if raw & option != 0 { name += "⌥" }
        if raw & shift != 0 { name += "⇧" }
        if raw & command != 0 { name += "⌘" }
        return name
    }
    static func label(_ raw: UInt32) -> String {
        symbols(raw) + (names[Int(raw & 255)] ?? "键 \(raw & 255)")
    }
    @MainActor static func value(_ event: NSEvent) -> UInt32 {
        let m = event.modifierFlags
        var raw = UInt32(event.keyCode)
        if m.contains(.command) { raw |= command }
        if m.contains(.control) { raw |= control }
        if m.contains(.shift) { raw |= shift }
        if m.contains(.option) { raw |= option }
        return raw
    }
}
extension Settings {
    func key(_ id: String) -> UInt32 {
        keys[id] ?? Binding.defaults[id] ?? 0
    }
}
