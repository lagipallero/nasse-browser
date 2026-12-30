import AppKit
import SwiftUI

@main
struct NasseBrowserApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate

    init() {
        PrefKey.registerDefaults()
    }

    var body: some Scene {
        Window("nasse-browser", id: "browser") {
            BrowserView()
        }
        .defaultSize(width: 900, height: 580)
        .windowToolbarStyle(.unifiedCompact)   // compact toolbar → smaller window corner radius
        .commands { BrowserCommands() }

        Window("Transfers", id: "transfers") {
            TransfersView()
        }
        .defaultSize(width: 520, height: 380)
        .keyboardShortcut("l", modifiers: [.command, .option])

        Window("Deep Search", id: "search") {
            DeepSearchView()
        }
        .defaultSize(width: 760, height: 480)

        Window("Log", id: "log") {
            LogView()
        }
        .defaultSize(width: 820, height: 420)
        .keyboardShortcut("l", modifiers: [.command, .shift])

        Settings {
            PreferencesView()
        }
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationDidFinishLaunching(_ notification: Notification) {
        AppLog.shared.add(.info, .app, "nasse-browser started")
        OpenWith.cleanUpTempFolder()
        PreviewController.deleteTempFiles()      // left over if the app crashed
        AppModel.shared.startup()
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        if Updater.shared.isRelaunching { return .terminateNow }     // already asked
        // (Nothing is lost if a preview is still downloading.)
        let active = TransferManager.shared.transfers.filter { $0.isActive && !$0.isStream && !$0.isPreview }.count
        guard active > 0 else { return .terminateNow }
        let alert = NSAlert()
        alert.messageText = "\(active) transfer\(active == 1 ? " is" : "s are") still running."
        alert.informativeText = "Quitting stops \(active == 1 ? "it" : "them"). Partially transferred files may be left behind."
        alert.addButton(withTitle: "Quit Anyway")
        alert.addButton(withTitle: "Cancel")
        return alert.runModal() == .alertFirstButtonReturn ? .terminateNow : .terminateCancel
    }

    func applicationWillTerminate(_ notification: Notification) {
        VPNManager.shared.disconnectOnQuit()
        AppModel.shared.daemon.stop()
        PreviewController.deleteTempFiles()
    }
}
