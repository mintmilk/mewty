import AppKit
import OSLog
import MewtyCore

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private static let logger = Logger(subsystem: "dev.mewty.terminal", category: "AppDelegate")

    private let settings: MewtySettings = .shared
    private let themeManager: ThemeManager = .shared

    private var menuDelegate: MainMenuDelegate?
    private lazy var aboutWindow = AboutWindow()
    private var mainWindowController: MainWindowController?
    private var fallbackSettingsWindowController: SettingsWindowController?

    func applicationDidFinishLaunching(_: Notification) {
        TerminalLaunchConfiguration.scrubInheritedForeignTerminalEnvironment()
        NSApp.setActivationPolicy(.regular)
        let builtMenu = MainMenu.make(settings: settings)
        menuDelegate = builtMenu.delegate
        NSApp.mainMenu = builtMenu.menu

        configureNotifications()

        // Launch Services may already have delivered the initial folder.
        ensurePrimaryWindowVisible()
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
        // Refresh authorization state silently on startup without interrupting first launch
        // with an immediate macOS permission modal; permission is requested on first real
        // agent notification or when explicitly enabled in Settings.
        Task { @MainActor in
            _ = await AgentNotificationCenter.shared.refreshAuthorizationState()
        }
    }

    @discardableResult
    private func ensurePrimaryWindowVisible(opening profiles: [TabLaunchProfile] = []) -> MainWindowController {
        if let controller = mainWindowController, let window = controller.window {
            controller.tabStore.launchProfiles(profiles)
            if window.isMiniaturized {
                window.deminiaturize(nil)
            }
            window.makeKeyAndOrderFront(nil)
            return controller
        }

        let tabStore = TabStore(
            settings: settings
        )
        tabStore.launchProfiles(profiles)

        let controller = MainWindowController(
            tabStore: tabStore,
            themeManager: themeManager,
            settings: settings
        )
        controller.onWindowDidClose = { [weak self, weak controller] in
            guard let self, let controller, self.mainWindowController === controller else { return }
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

    // MARK: - Responder Chain Actions & Closed-Window Fallbacks

    @objc func showAbout(_ sender: Any?) {
        aboutWindow.makeKeyAndOrderFront(sender)
    }

    @objc func showKeyboardShortcuts(_: Any?) {
        presentSettings(section: .advanced)
    }

    @objc func newWindow(_ sender: Any?) {
        newTab(sender)
    }

    @objc func newTab(_: Any?) {
        ensurePrimaryWindowVisible(opening: [.shell()])
    }

    @objc func newDefaultAgentTab(_: Any?) {
        ensurePrimaryWindowVisible(opening: [.agent(settings.values.resolvedDefaultAgent)])
    }

    @objc func newAgentTabFromMenuItem(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String,
              let agent = AgentKind(rawValue: raw),
              agent != .shell
        else { return }
        ensurePrimaryWindowVisible(opening: [.agent(agent)])
    }

    @objc func reloadConfiguration(_: Any?) {
        if let (controller, _) = activePrimaryWindowController() {
            controller.reloadConfiguration(nil)
            return
        }
        settings.reloadFromDisk()
        themeManager.reloadThemes()
        _ = GhosttyRuntime.shared.reloadUserConfiguration(
            settings: settings.values,
            theme: themeManager.activeTheme
        )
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
            let controller = SettingsWindowController(
                settings: settings,
                themeManager: themeManager,
                onLaunchRecipe: { [weak self] recipe in
                    guard let self else { return }
                    let profiles = recipe.tabs.map { $0.makeLaunchProfile() }
                    self.ensurePrimaryWindowVisible(opening: profiles)
                },
                onLaunchAgentPair: { [weak self] defaultAgent, cwd in
                    guard let self else { return }
                    let starter = MewtyRecipe.agentShellStarter(agent: defaultAgent, workingDirectory: cwd)
                    self.ensurePrimaryWindowVisible(opening: starter.tabs.map { $0.makeLaunchProfile() })
                },
                onReloadGhosttyConfig: { [weak self] in
                    self?.reloadConfiguration(nil)
                }
            )
            controller.onWindowDidClose = { [weak self, weak controller] in
                guard let self, self.fallbackSettingsWindowController === controller else { return }
                self.fallbackSettingsWindowController = nil
            }
            fallbackSettingsWindowController = controller
        }
        fallbackSettingsWindowController?.present(section: section, relativeTo: nil)
    }

    // MARK: - NSApplicationDelegate

    func application(_ application: NSApplication, open urls: [URL]) {
        let profiles = urls.compactMap { url -> TabLaunchProfile? in
            guard url.isFileURL, TerminalLaunchConfiguration.isUsableDirectory(url.path) else { return nil }
            return .shell(workingDirectory: url.path)
        }
        guard !profiles.isEmpty else { return }
        ensurePrimaryWindowVisible(opening: profiles)
        application.activate()
    }

    func applicationShouldHandleReopen(_: NSApplication, hasVisibleWindows _: Bool) -> Bool {
        ensurePrimaryWindowVisible()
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
        fallbackSettingsWindowController?.close()
        fallbackSettingsWindowController = nil
        mainWindowController?.tabStore.terminateAll()
        mainWindowController = nil
        AgentNotificationCenter.shared.clearDockBadge()
        GhosttyRuntime.cleanupManagedConfigsIfSoleInstance()
    }
}
