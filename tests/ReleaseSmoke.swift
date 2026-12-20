import AppKit
import CoreGraphics

// Use Launch Services so a direct executable launch cannot hide a launch
// denial. Never reuse or quit a pre-existing instance. Only inspect bounds.
@main
@MainActor
struct ReleaseSmoke {
    struct FailureToQuit: Error {}
    static func main() async {
        do { try await run() } catch {
            print("FAIL Launch Services: \(error.localizedDescription)")
            exit(1)
        }
    }
    static func run() async throws {
        let guide = CommandLine.arguments.last == "--onboarding"
        guard CommandLine.arguments.count == (guide ? 3 : 2) else { exit(2) }
        let url = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true).standardizedFileURL
        guard Bundle(url: url)?.bundleIdentifier == "local.xsj.MyPaste" else { exit(2) }
        // LSMultipleInstancesProhibited may otherwise route the launch to
        // the installed copy even with createsNewApplicationInstance.
        guard
            NSRunningApplication.runningApplications(withBundleIdentifier: "local.xsj.MyPaste").allSatisfy({
                $0.isTerminated
            })
        else {
            print("FAIL 请先退出正在运行的 MyPaste，再验证 ZIP，以免激活已安装版本。")
            exit(1)
        }
        let existing = Set(NSWorkspace.shared.runningApplications.map(\.processIdentifier))
        let config = NSWorkspace.OpenConfiguration()
        config.arguments = guide ? ["--demo", "--onboarding"] : ["--demo"]
        config.createsNewApplicationInstance = true
        config.activates = false
        config.promptsUserIfNeeded = false
        let originalGeneration = NSPasteboard.general.changeCount
        let process = try await NSWorkspace.shared.openApplication(at: url, configuration: config)
        guard !existing.contains(process.processIdentifier),
            process.bundleURL?.resolvingSymlinksInPath().path == url.resolvingSymlinksInPath().path
        else {
            print("FAIL Launch Services returned an existing or different app")
            exit(1)
        }
        defer { if !process.isTerminated { process.terminate() } }
        let deadline = Date().addingTimeInterval(6)
        while !process.isTerminated && Date() < deadline {
            let visible =
                CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID)
                as? [[String: Any]] ?? []
            for row in visible where row[kCGWindowOwnerPID as String] as? pid_t == process.processIdentifier {
                guard let bounds = row[kCGWindowBounds as String] as? [String: CGFloat],
                    let width = bounds["Width"], let height = bounds["Height"],
                    guide
                        ? width == 600 && height == 510
                        : height == 332
                            && NSScreen.screens.contains(where: { abs($0.visibleFrame.width - width) < 1 })
                else { continue }
                print(
                    "PASS Launch Services opened the app with a \(Int(width)) × \(Int(height)) panel in demo mode")
                if NSPasteboard.general.changeCount == originalGeneration {
                    print("PASS system clipboard generation unchanged")
                } else {
                    print("NOTE external clipboard activity during startup. Generation check inconclusive.")
                }
                process.terminate()
                for _ in 0..<50 {
                    if process.isTerminated { return }
                    try await Task.sleep(for: .milliseconds(50))
                }
                throw FailureToQuit()
            }
            try await Task.sleep(for: .milliseconds(50))
        }
        throw NSError(
            domain: "MyPasteReleaseSmoke", code: 1,
            userInfo: [
                NSLocalizedDescriptionKey: "未检测到发布包的演示面板"
            ])
    }
}
