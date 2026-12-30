import AppKit
import MewtyCore

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private let settings: MewtySettings = .shared
    private let themeManager: ThemeManager = .shared

    private var menuDelegate: MainMenuDelegate?
    private lazy var aboutWindow = AboutWindow()
    private var mainWindowController: MainWindowController?
    /// Sole owner of Mewty's single Settings window (`⌘,`).
    private var settingsWindowController: SettingsWindowController?

    func applicationDidFinishLaunching(_: Notification) {
        TerminalLaunchConfiguration.scrubInheritedForeignTerminalEnvironment()
        NSApp.setActivationPolicy(.regular)
        let builtMenu = MainMenu.make(settings: settings)
        menuDelegate = builtMenu.delegate
        NSApp.mainMenu = builtMenu.menu

        configureNotifications()
        configureSettingsErrorReporting()

        // Launch Services may already have delivered the initial folder.
        ensurePrimaryWindowVisible()
        NSApp.activate(ignoringOtherApps: true)

        if let startupError = settings.lastLoadError {
            presentSettingsFileError(startupError)
        }
    }

    private func configureSettingsErrorReporting() {
        settings.onFileError = { [weak self] error in
            self?.presentSettingsFileError(error)
        }
    }

    private func presentSettingsFileError(_ error: SettingsFileError) {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.window.appearance = themeManager.activeTheme.appearance
        alert.messageText = error.alertTitle
        alert.informativeText = error.alertMessage
        alert.addButton(withTitle: "OK")

        if let window = [NSApp.keyWindow, settingsWindowController?.window, activePrimaryWindowController()?.window]
            .compactMap({ $0 })
            .first(where: { $0.isVisible && !$0.isMiniaturized && $0.attachedSheet == nil })
        {
            alert.beginSheetModal(for: window, completionHandler: nil)
        } else {
            alert.runModal()
        }
    }

    private func configureNotifications() {
        AgentNotificationCenter.shared.configure(
            activeTabIDProvider: { [weak self] in
                self?.mainWindowController?.tabStore.activeTabID
            },
            onSelectTarget: { [weak self] tabID, subagentID in
                guard let self else { return }
                // Brings its own window forward, without marking the tab read that happens to be selected.
                let controller = self.mainWindowController ?? self.ensurePrimaryWindowVisible()
                NSApp.activate(ignoringOtherApps: true)
                controller.navigateToNotificationTarget(tabID: tabID, subagentID: subagentID)
            }
        )
        Task { @MainActor in
            _ = await AgentNotificationCenter.shared.refreshAuthorizationState()
        }
    }

    @discardableResult
    private func ensurePrimaryWindowVisible(opening profiles: [TabLaunchProfile] = []) -> MainWindowController {
        if let controller = mainWindowController, let window = controller.window {
            controller.launchProfilesAndReveal(profiles)
            if window.isMiniaturized {
                window.deminiaturize(nil)
            }
            window.makeKeyAndOrderFront(nil)
            return controller
        }

        let tabStore = TabStore(settings: settings)
        tabStore.launchProfiles(profiles)

        let controller = MainWindowController(
            tabStore: tabStore,
            themeManager: themeManager,
            settings: settings
        )
        controller.onOpenSettings = { [weak self] section in
            self?.presentSettings(section: section)
        }
        controller.onWindowDidClose = { [weak self, weak controller] in
            guard let self, let controller, self.mainWindowController === controller else { return }
            self.mainWindowController = nil
        }
        mainWindowController = controller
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

    // MARK: - Responder Chain Actions & Single Settings Entry Point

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
        guard let controller = mainWindowController else {
            ensurePrimaryWindowVisible(opening: [.shell()])
            return
        }
        ensurePrimaryWindowVisible()
        controller.newTab(nil)
    }

    @objc func newDefaultAgentTab(_: Any?) {
        guard let controller = mainWindowController else {
            ensurePrimaryWindowVisible(opening: [.agent(settings.values.resolvedDefaultAgent)])
            return
        }
        ensurePrimaryWindowVisible()
        controller.newDefaultAgentTab(nil)
    }

    @objc func newAgentTabFromMenuItem(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String,
              let agent = AgentKind(rawValue: raw),
              agent != .shell
        else { return }
        guard let controller = mainWindowController else {
            ensurePrimaryWindowVisible(opening: [.agent(agent)])
            return
        }
        ensurePrimaryWindowVisible()
        controller.newAgentTabFromMenuItem(sender)
    }

    @objc func reloadConfiguration(_: Any?) {
        if let (controller, _) = activePrimaryWindowController() {
            controller.reloadConfiguration(nil)
            return
        }
        settings.reloadFromDisk()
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
        if settingsWindowController == nil {
            let controller = SettingsWindowController(
                settings: settings,
                themeManager: themeManager,
                onReloadGhosttyConfig: { [weak self] in
                    self?.reloadConfiguration(nil)
                }
            )
            controller.onWindowDidClose = { [weak self, weak controller] in
                guard let self, self.settingsWindowController === controller else { return }
                self.settingsWindowController = nil
            }
            settingsWindowController = controller
        }
        let parentWindow = activePrimaryWindowController()?.window
        settingsWindowController?.present(section: section, relativeTo: parentWindow)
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
        settingsWindowController?.close()
        settingsWindowController = nil
        mainWindowController?.tabStore.terminateAll()
        mainWindowController = nil
        AgentNotificationCenter.shared.clearDockBadge()
        GhosttyRuntime.cleanupManagedConfigsIfSoleInstance()
    }
}
