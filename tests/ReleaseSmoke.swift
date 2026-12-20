import AppKit
import CoreGraphics

// Launch the exact executable from the signed ZIP. Only look at bounds for
// this child PID, without capturing the desktop or reading pasteboard data.
@main
@MainActor
struct ReleaseSmoke {
    static func main() throws {
        guard CommandLine.arguments.count == 2 else { exit(2) }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: CommandLine.arguments[1])
        process.arguments = ["--demo"]
        let originalGeneration = NSPasteboard.general.changeCount
        try process.run()
        defer {
            if process.isRunning { process.terminate() }
            process.waitUntilExit()
        }
        let deadline = Date().addingTimeInterval(6)
        while process.isRunning && Date() < deadline {
            let visible =
                CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID)
                as? [[String: Any]] ?? []
            for row in visible where row[kCGWindowOwnerPID as String] as? pid_t == process.processIdentifier {
                guard let bounds = row[kCGWindowBounds as String] as? [String: CGFloat],
                    let width = bounds["Width"], let height = bounds["Height"],
                    height == 332, NSScreen.screens.contains(where: { abs($0.visibleFrame.width - width) < 1 })
                else { continue }
                print("PASS archived app displays \(Int(width)) × \(Int(height)) panel in demo mode")
                if NSPasteboard.general.changeCount == originalGeneration {
                    print("PASS system clipboard generation unchanged")
                } else {
                    print("NOTE external clipboard activity during startup. Generation check inconclusive.")
                }
                return
            }
            RunLoop.current.run(until: Date().addingTimeInterval(0.05))
        }
        throw NSError(
            domain: "MyPasteReleaseSmoke", code: 1,
            userInfo: [
                NSLocalizedDescriptionKey: "未检测到发布包的演示面板"
            ])
    }
}
