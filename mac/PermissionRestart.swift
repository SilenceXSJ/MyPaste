import AppKit

/// A user-initiated restart for a stale event-posting preflight. The app
/// disallows multiple instances, so Launch Services must wait for exit.
/// The waiting process does not create NSApplication or open the database.
enum PermissionRestart {
    private static let waitArgument = "--wait-for-permission-restart"
    static let resumeArgument = "--resume-paste-setup"

    @MainActor static func start() throws {
        guard let executable = Bundle.main.executableURL else { throw Failure("找不到 MyPaste") }
        let child = Process()
        child.executableURL = executable
        child.arguments = [waitArgument, String(getpid())]
        try child.run()
        NSApp.terminate(nil)
    }

    @MainActor static func handleIfNeeded() {
        let args = CommandLine.arguments
        guard args.count == 3, args[1] == waitArgument else { return }
        guard let parent = pid_t(args[2]), parent > 1,
            getppid() == parent || getppid() == 1,
            Bundle.main.bundleURL.pathExtension == "app"
        else { exit(2) }

        // The parent may already have exited before this executable loaded.
        let end = Date().addingTimeInterval(12)
        while getppid() == parent && Date() < end { Thread.sleep(forTimeInterval: 0.05) }
        guard getppid() != parent else { exit(3) }

        let config = NSWorkspace.OpenConfiguration()
        config.activates = false
        config.arguments = [resumeArgument]
        NSWorkspace.shared.openApplication(at: Bundle.main.bundleURL, configuration: config) { app, _ in
            exit(app == nil ? 1 : 0)
        }
        RunLoop.current.run(until: Date().addingTimeInterval(10))
        exit(4)
    }
}
