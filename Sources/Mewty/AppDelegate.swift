import AppKit
import OSLog
import MewtyCore

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private static let logger = Logger(subsystem: "dev.mewty.terminal", category: "AppDelegate")

    private let settings: MewtySettings = .shared
    private let themeManager: ThemeManager = .shared

    private var menuDelegate: TabsMenuDelegate?
    private var hookServer: HookSocketServer?
    private var activeSocketPath: String?
    private var mainWindowController: MainWindowController?
    private var fallbackSettingsWindowController: SettingsWindowController?

    func applicationDidFinishLaunching(_: Notification) {
        NSApp.setActivationPolicy(.regular)
        let builtMenu = MainMenu.make(settings: settings)
        menuDelegate = builtMenu.delegate
        NSApp.mainMenu = builtMenu.menu

        // Populate local command & shell history index asynchronously on first launch
        // so grey inline ghost suggestions work immediately without manual setup.
        CompletionDatabase.shared.bootstrapIfNeeded(
            skipSecrets: settings.values.skipSecretsEnabled,
            includeHistory: settings.values.onDeviceLearningEnabled
        )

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
        if let previous = mainWindowController {
            hookServer?.onEvent = nil
            previous.tabStore.terminateAll()
            if previous.window?.isVisible == true {
                previous.close()
            }
            mainWindowController = nil
        }

        let tabStore = TabStore(
            settings: settings,
            themeManager: themeManager,
            socketPath: activeSocketPath
        )
        hookServer?.onEvent = { [weak tabStore] event in
            tabStore?.handleHookEvent(event)
        }

        let controller = MainWindowController(
            tabStore: tabStore,
            themeManager: themeManager,
            settings: settings
        )
        mainWindowController = controller
        fallbackSettingsWindowController?.close()
        fallbackSettingsWindowController = nil
        controller.showWindow(nil)
    }

    // MARK: - Responder Chain Fallbacks (Active When All Windows Are Closed)

    @objc func openGeneralSettings(_: Any?) {
        presentSettings(section: nil)
    }

    @objc func openAppearanceSettings(_: Any?) {
        presentSettings(section: .appearance)
    }

    private func presentSettings(section: SettingsSection?) {
        if let controller = mainWindowController, controller.window?.isVisible == true {
            controller.openSettings(section: section)
            return
        }
        if fallbackSettingsWindowController == nil {
            fallbackSettingsWindowController = SettingsWindowController(
                tabStore: nil,
                themeManager: themeManager,
                settings: settings
            )
        }
        fallbackSettingsWindowController?.present(section: section, relativeTo: nil)
    }

    // MARK: - NSApplicationDelegate

    func applicationShouldHandleReopen(_: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if !flag {
            openPrimaryWindow()
        }
        return true
    }

    func applicationShouldTerminate(_: NSApplication) -> NSApplication.TerminateReply {
        guard let controller = mainWindowController else {
            return .terminateNow
        }
        return controller.confirmApplicationTermination() ? .terminateNow : .terminateCancel
    }

    func applicationShouldTerminateAfterLastWindowClosed(_: NSApplication) -> Bool {
        settings.values.quitWhenLastWindowClosed
    }

    func applicationWillTerminate(_: Notification) {
        hookServer?.onEvent = nil
        hookServer?.stop()
        hookServer = nil
        fallbackSettingsWindowController?.close()
        fallbackSettingsWindowController = nil
        mainWindowController?.tabStore.terminateAll()
        mainWindowController = nil
    }
}
