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

        startHookServer()
        configureNotifications()

        openPrimaryWindow()
        NSApp.activate(ignoringOtherApps: true)
    }

    private func configureNotifications() {
        AgentNotificationCenter.shared.configure(
            activeTabIDProvider: { [weak self] in
                self?.mainWindowController?.tabStore.activeTabID
            },
            onSelectTarget: { [weak self] tabID, subagentID in
                guard let self else { return }
                let controller = self.ensurePrimaryWindowVisible()
                NSApp.activate(ignoringOtherApps: true)
                controller.navigateToNotificationTarget(tabID: tabID, subagentID: subagentID)
            }
        )
        let values = settings.values
        AgentNotificationCenter.shared.bootstrapIfNeeded(
            notificationsEnabled: values.notifyWhenWaitingInput || values.notifyWhenCompleted
        )
    }

    private func startHookServer() {
        let primary = HookSocketServer(socketPath: HookSocketServer.defaultSocketPath())
        do {
            try primary.start()
            hookServer = primary
            activeSocketPath = primary.socketPath
            Self.logger.info("Hook socket listening at \(primary.socketPath, privacy: .public)")
            return
        } catch HookSocketError.socketAlreadyInUse {
            Self.logger.notice("Primary hook socket already owned by another Mewty instance; binding per-process fallback socket")
        } catch {
            Self.logger.error("Failed to start HookSocketServer: \(error.localizedDescription, privacy: .public)")
            return
        }

        let fallback = HookSocketServer(socketPath: HookSocketServer.fallbackSocketPath())
        do {
            try fallback.start()
            hookServer = fallback
            activeSocketPath = fallback.socketPath
            Self.logger.info("Hook socket listening at fallback path \(fallback.socketPath, privacy: .public)")
        } catch {
            Self.logger.error("Failed to start fallback HookSocketServer: \(error.localizedDescription, privacy: .public)")
        }
    }

    @discardableResult
    private func openPrimaryWindow(initialProfiles: [TabLaunchProfile]? = nil) -> MainWindowController {
        if let previous = mainWindowController {
            previous.onWindowDidClose = nil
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
        if let initialProfiles, !initialProfiles.isEmpty {
            tabStore.launchProfiles(initialProfiles)
        }
        hookServer?.onEvent = { [weak tabStore] event in
            tabStore?.handleHookEvent(event)
        }

        let controller = MainWindowController(
            tabStore: tabStore,
            themeManager: themeManager,
            settings: settings
        )
        controller.onWindowDidClose = { [weak self, weak controller] in
            guard let self, let controller, self.mainWindowController === controller else { return }
            self.hookServer?.onEvent = nil
            self.mainWindowController = nil
        }
        mainWindowController = controller
        fallbackSettingsWindowController?.close()
        fallbackSettingsWindowController = nil
        controller.showWindow(nil)
        controller.window?.makeKeyAndOrderFront(nil)
        return controller
    }

    private func activePrimaryWindowController() -> (controller: MainWindowController, window: NSWindow)? {
        guard let controller = mainWindowController,
              let window = controller.window,
              window.isVisible || window.isMiniaturized
        else { return nil }
        return (controller, window)
    }

    private func ensurePrimaryWindowVisible() -> MainWindowController {
        if let controller = mainWindowController, let window = controller.window {
            if window.isMiniaturized {
                window.deminiaturize(nil)
            }
            if !window.isVisible {
                controller.showWindow(nil)
            }
            window.makeKeyAndOrderFront(nil)
            return controller
        }
        return openPrimaryWindow()
    }

    // MARK: - Responder Chain Actions & Closed-Window Fallbacks

    @objc func newWindow(_: Any?) {
        if let (controller, window) = activePrimaryWindowController() {
            if window.isMiniaturized {
                window.deminiaturize(nil)
            }
            window.makeKeyAndOrderFront(nil)
            controller.newTab(nil)
            return
        }
        _ = openPrimaryWindow()
    }

    @objc func newTab(_: Any?) {
        if let (controller, window) = activePrimaryWindowController() {
            if window.isMiniaturized {
                window.deminiaturize(nil)
            }
            window.makeKeyAndOrderFront(nil)
            controller.newTab(nil)
            return
        }
        _ = openPrimaryWindow()
    }

    @objc func newDefaultAgentTab(_: Any?) {
        let agent = settings.values.resolvedDefaultAgent
        if let (controller, window) = activePrimaryWindowController() {
            if window.isMiniaturized {
                window.deminiaturize(nil)
            }
            window.makeKeyAndOrderFront(nil)
            controller.newDefaultAgentTab(nil)
            return
        }
        _ = openPrimaryWindow(initialProfiles: [.agent(agent)])
    }

    @objc func reloadConfiguration(_: Any?) {
        if let (controller, _) = activePrimaryWindowController() {
            controller.reloadConfiguration(nil)
            return
        }
        settings.reloadFromDisk()
        themeManager.reloadThemes()
        _ = GhosttyRuntime.shared.reloadUserConfiguration()
        GhosttyRuntime.shared.applySettings(settings.values)
        GhosttyRuntime.shared.applyTheme(themeManager.activeTheme)
    }

    @objc func openGeneralSettings(_: Any?) {
        presentSettings(section: nil)
    }

    @objc func openAppearanceSettings(_: Any?) {
        presentSettings(section: .appearance)
    }

    private func presentSettings(section: SettingsSection?) {
        if let (controller, _) = activePrimaryWindowController() {
            controller.openSettings(section: section)
            return
        }
        if fallbackSettingsWindowController == nil {
            fallbackSettingsWindowController = SettingsWindowController(
                settings: settings,
                themeManager: themeManager,
                onLaunchRecipe: { [weak self] recipe in
                    guard let self else { return }
                    let profiles = recipe.tabs.map { $0.makeLaunchProfile() }
                    _ = self.openPrimaryWindow(initialProfiles: profiles)
                },
                onLaunchAgentPair: { [weak self] defaultAgent, cwd in
                    guard let self else { return }
                    let starter = MewtyRecipe.agentShellStarter(agent: defaultAgent, workingDirectory: cwd)
                    _ = self.openPrimaryWindow(initialProfiles: starter.tabs.map { $0.makeLaunchProfile() })
                },
                onReloadGhosttyConfig: { [weak self] in
                    self?.reloadConfiguration(nil)
                }
            )
        }
        fallbackSettingsWindowController?.present(section: section, relativeTo: nil)
    }

    // MARK: - NSApplicationDelegate

    func applicationShouldHandleReopen(_: NSApplication, hasVisibleWindows _: Bool) -> Bool {
        // Reopen or surface the primary terminal window even when Settings is still open
        // (`hasVisibleWindows == true` while `mainWindowController == nil`).
        _ = ensurePrimaryWindowVisible()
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
        AgentNotificationCenter.shared.clearDockBadge()
    }
}
