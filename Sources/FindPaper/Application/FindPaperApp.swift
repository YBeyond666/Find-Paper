import AppKit
import SwiftUI

@MainActor
final class FindPaperAppDelegate: NSObject, NSApplicationDelegate {
    let model = Workspace(openInBackground: true)

    func applicationWillFinishLaunching(_ notification: Notification) {
        model.applyAppearance()
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        true
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        if model.requestTermination(reply: { sender.reply(toApplicationShouldTerminate: true) }) {
            return .terminateLater
        }
        return .terminateNow
    }
}

@main
struct PaperInboxApp: App {
    @NSApplicationDelegateAdaptor(FindPaperAppDelegate.self) private var lifecycle

    var body: some Scene {
        Window("Find Paper", id: "main") {
            MainView(model: lifecycle.model)
        }
            .defaultSize(width: 1160, height: 760)
            .windowResizability(.contentMinSize)
        Settings {
            FindPaperSettings(model: lifecycle.model)
        }
    }
}
