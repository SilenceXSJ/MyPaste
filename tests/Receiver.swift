import AppKit
import Carbon.HIToolbox

// A separate, windowless test process. Only its own incoming AppKit events
// are observed. Paste reads an isolated NSPasteboard, never the general one.
@main
@MainActor
final class Receiver: NSObject, NSApplicationDelegate {
    let board: NSPasteboard
    let view = NSTextView(frame: .init(x: 0, y: 0, width: 640, height: 480))
    var localMonitor: Any?
    var count = 0
    var gotDown = false

    static func main() {
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        let test = Receiver()
        app.delegate = test
        withExtendedLifetime(test) { app.run() }
    }

    override init() {
        guard
            CommandLine.arguments.count == 2
                || (CommandLine.arguments.count == 3 && ["--click", "--stack"].contains(CommandLine.arguments[2]))
        else { exit(2) }
        board = NSPasteboard(name: .init(CommandLine.arguments[1]))
        super.init()
        guard board.name != NSPasteboard.general.name else { exit(3) }
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        view.isRichText = true
        view.importsGraphics = true
        localMonitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .keyUp]) { [weak self] event in
            guard let self, event.keyCode == kVK_ANSI_V, event.modifierFlags.contains(.command) else {
                return event
            }
            if event.type == .keyDown {
                gotDown = true
                view.string = ""
                guard view.readSelection(from: board) else { exit(4) }
            } else if gotDown {
                gotDown = false
                count += 1
                if CommandLine.arguments.last == "--stack" {
                    let expected = ["甲", "乙", "乙", "丙\n丁"]
                    guard count <= expected.count, view.string == expected[count - 1] else { exit(8) }
                    print("stack-\(count)")
                    fflush(nil)
                    if count == expected.count { exit(0) }
                } else if count == 1 {
                    guard view.string == "MyPaste 接收测试" else { exit(5) }
                    print("text-ok")
                    fflush(nil)
                } else {
                    guard let storage = view.textStorage, storage.length > 0,
                        let attachment = storage.attribute(.attachment, at: 0, effectiveRange: nil)
                            as? NSTextAttachment,
                        let image = attachment.fileWrapper?.regularFileContents.flatMap(NSImage.init(data:))
                            ?? attachment.image,
                        image.representations.first?.pixelsWide
                            == (CommandLine.arguments.last == "--click" ? 960 : 256)
                    else { exit(6) }
                    print("image-ok")
                    fflush(nil)
                    exit(0)
                }
            }
            return nil
        }
        print("ready")
        fflush(nil)
        DispatchQueue.main.asyncAfter(deadline: .now() + 5) { exit(7) }
    }
}
