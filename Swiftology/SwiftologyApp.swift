import AppKit
import SwiftUI

@main struct SwiftologyApp: App {
    @NSApplicationDelegateAdaptor private var delegate: AppDelegate
    @State private var model = SwiftologyApp.launchModel()

    private static func launchModel() -> AppModel {
        // As a unit test host, never read the real session or jobs.
        if ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil {
            return AppModel(supportDir: FileManager.default.temporaryDirectory.appending(path: "relais-test-host"), session: nil)
        }
        #if DEBUG
        if Demo.isOn { return Demo.model() }
        #endif
        return AppModel(session: Keychain.load())
    }

    var body: some Scene {
        MenuBarExtra {
            MenuView().environment(model)
        } label: {
            MenuBarIcon(model: model)
        }
        .menuBarExtraStyle(.window)

        Window("Connexion au NAS", id: "login") { LoginView().environment(model) }
            .windowResizability(.contentSize).defaultLaunchBehavior(.suppressed)
        Window("Nouvelle sauvegarde", id: "setup") { JobSetupView().environment(model) }
            .windowResizability(.contentSize).defaultLaunchBehavior(.suppressed)
        Window("Confirmer", id: "confirm") { ConfirmationView().environment(model) }
            .windowResizability(.contentSize).defaultLaunchBehavior(.suppressed)
        Window("Problèmes", id: "issues") { IssuesView().environment(model) }
            .defaultLaunchBehavior(.suppressed)
        Window("Journal", id: "journal") { JournalView().environment(model) }
            .defaultLaunchBehavior(.suppressed)
        Window("Sauvegardes", id: "backups") { BackupsView().environment(model) }
            .defaultSize(width: 1100, height: 820).defaultLaunchBehavior(.suppressed)
        Window("Restaurer des fichiers", id: "restore") { RestoreView().environment(model) }
            .defaultSize(width: 1280, height: 760).defaultLaunchBehavior(.suppressed)
        Settings { SettingsView().environment(model) }
    }
}

/// swiftology://restore?job=<id>&path=<rel>, and file URLs from the Services menu (`showVersions`, declared in
/// SwiftologyInfo.plist: Finder right-click › Services / Quick Actions). application(_:open:) rather than onOpenURL:
/// onOpenURL needs a scene on screen to deliver to, and this menu bar app usually has none. URLs that arrive before
/// the menu bar icon (always on screen) installs `handler` wait in `pending`.
final class AppDelegate: NSObject, NSApplicationDelegate {
    static var handler: ((URL) -> Void)? {
        didSet {
            if let handler { pending.forEach(handler) }
            pending = []
        }
    }
    private static var pending: [URL] = []

    func application(_ application: NSApplication, open urls: [URL]) {
        if let handler = Self.handler { urls.forEach(handler) } else { Self.pending += urls }
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.servicesProvider = self
    }

    /// Voir les versions dans Swiftology: the first selected file or folder opens in the restore window.
    @objc func showVersions(_ pboard: NSPasteboard, userData: String?, error: AutoreleasingUnsafeMutablePointer<NSString?>) {
        let urls = pboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL] ?? []
        application(NSApp, open: Array(urls.prefix(1)))
    }
}
