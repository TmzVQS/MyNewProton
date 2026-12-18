import SwiftUI

@main
struct MyNewProtonApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate
    @AppStorage("keepInMenuBar") private var keepInMenuBar = true

    var body: some Scene {
        Window("MyNewProton", id: "main") {
            RootView()
                .background(WindowOpener())
        }
        .defaultSize(width: 1080, height: 680)
        .commands {
            CommandGroup(after: .appInfo) {
                Button("Verrouiller") { AppLock.shared.lock() }
                    .keyboardShortcut("l", modifiers: [.command, .control])
            }
            CommandGroup(replacing: .newItem) {}
        }

        Settings {
            SettingsView()
        }

        MenuBarExtra(isInserted: $keepInMenuBar) {
            MenuBarView()
        } label: {
            MenuBarIcon()
        }
        .menuBarExtraStyle(.window)
    }
}

/// Lets non-SwiftUI code (menu bar, reopen) bring the main window back.
private struct WindowOpener: View {
    @Environment(\.openWindow) private var openWindow
    var body: some View {
        Color.clear.frame(width: 0, height: 0)
            .onReceive(NotificationCenter.default.publisher(for: .reopenMainWindow)) { _ in openWindow(id: "main") }
    }
}

private struct MenuBarIcon: View {
    @ObservedObject var transfers: TransferManager = AppModel.shared.transfers
    @ObservedObject var lock = AppLock.shared
    var body: some View {
        if lock.isLocked {
            Image(systemName: "lock.icloud")
        } else if transfers.activeCount > 0 {
            Image(systemName: transfers.paused ? "pause.circle" : "arrow.up.arrow.down.circle")
        } else {
            Image(systemName: "icloud")
        }
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationDidFinishLaunching(_ notification: Notification) {
        MainActor.assumeIsolated {
            AppLock.shared.install()
            AppModel.shared.launch()
        }
        NotificationCenter.default.addObserver(forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main) { _ in
            MainActor.assumeIsolated { AppModel.shared.pokeEvents() }
        }
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        !(UserDefaults.standard.object(forKey: "keepInMenuBar") as? Bool ?? true)
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if !flag { MainActor.assumeIsolated { openMainWindow() } }
        return true
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        let active = MainActor.assumeIsolated { AppModel.shared.transfers.activeCount }
        guard active > 0 else { return .terminateNow }
        let alert = NSAlert()
        alert.messageText = "Des transferts sont en cours"
        alert.informativeText = "Ils reprendront au prochain lancement. Quitter quand même ?"
        alert.addButton(withTitle: "Quitter")
        alert.addButton(withTitle: "Annuler")
        return alert.runModal() == .alertFirstButtonReturn ? .terminateNow : .terminateCancel
    }

    func applicationWillTerminate(_ notification: Notification) {
        FinderIntegration.shared.closeForQuit()
        Config.wipeScratch()
    }
}
