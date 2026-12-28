import AppKit
import OSLog
import MewtyCore

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private static let logger = Logger(subsystem: "dev.mewty.terminal", category: "AppDelegate")

    private var hookServer: HookSocketServer?
    private var activeSocketPath: String?
    private var mainWindowController: MainWindowController?

    func applicationDidFinishLaunching(_: Notification) {
        NSApp.setActivationPolicy(.regular)
        NSApp.mainMenu = MainMenu.make()

        // Populate local command & shell history index asynchronously on first launch
        // so grey inline ghost suggestions work immediately without manual setup.
        CompletionDatabase.shared.bootstrapIfNeeded()

        let server = HookSocketServer()
        do {
            try server.start()
            hookServer = server
            activeSocketPath = server.socketPath
            Self.logger.info("Hook socket listening at \(server.socketPath, privacy: .public)")
        } catch {
            Self.logger.error("Failed to start HookSocketServer: \(error.localizedDescription, privacy: .public)")
        }

        openPrimaryWindow()
        NSApp.activate(ignoringOtherApps: true)
    }

    private func openPrimaryWindow() {
        let tabStore = TabStore(socketPath: activeSocketPath)
        hookServer?.onEvent = { [weak tabStore] event in
            tabStore?.handleHookEvent(event)
        }

        let controller = MainWindowController(tabStore: tabStore)
        mainWindowController = controller
        AppMenuActions.shared.onOpenSettings = { [weak controller] section in
            controller?.openSettings(section: section)
        }
        controller.showWindow(nil)
    }

    func applicationShouldHandleReopen(_: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if !flag {
            openPrimaryWindow()
        }
        return true
    }

    func applicationShouldTerminateAfterLastWindowClosed(_: NSApplication) -> Bool {
        MewtySettings.shared.values.quitWhenLastWindowClosed
    }

    func applicationWillTerminate(_: Notification) {
        hookServer?.stop()
        hookServer = nil
        mainWindowController?.tabStore.terminateAll()
    }
}
