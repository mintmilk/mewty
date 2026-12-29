import AppKit
import Foundation
import GhosttyTerminal
import QuartzCore

/// Primary borderless-titlebar AppKit window controller hosting:
/// - Native Apple `.unifiedCompact` traffic lights aligned across all three columns
/// - Left collapsible conversation rail (`TabRailView`, hover `+` / Inbox / Hide)
/// - Center pure-AppKit `TerminalStageView` with flush solid Ghostty rendering
/// - Right hover-toggleable `DetailsPanelView` (`Info` + `Prompts` quick-jump, `⌘⇧R`)
/// - Unified `SettingsWindowController` (`⌘,`, including `Appearance → Themes`)
/// - `TerminalSessionPresenter` non-blocking sheets, external URL opening, and user attention alerts
@MainActor
public final class MainWindowController: NSWindowController, NSWindowDelegate, TerminalSessionPresenter {
    public let tabStore: TabStore
    public let themeManager: ThemeManager
    public let settings: MewtySettings
    private let notificationCenter: AgentNotificationCenter

    /// Invoked in `windowWillClose` so the application delegate can clear stale window references.
    public var onWindowDidClose: (() -> Void)?

    private let runtime: GhosttyRuntime
    public let railView: TabRailView
    public let stageView: TerminalStageView
    public let detailsPanelView: DetailsPanelView
    private let columnsView: WindowColumnsView
    private var settingsWindowController: SettingsWindowController?
    private var quickSwitcherPanel: QuickSwitcherPanel?

    private var keyMonitor: LocalKeyMonitor?
    private let processTree = ProcessTreeLoader()
    let closeConfirmation = CloseConfirmation()

    private var lastAppliedTheme: MewtyTheme
    private var lastAppliedSettings: MewtySettingsValues
    private var detailsNeedsThemeSync = false

    private var isSidebarCollapsed: Bool
    private var isDetailsPanelVisible: Bool

    public init(
        tabStore: TabStore = TabStore(),
        runtime: GhosttyRuntime = .shared,
        themeManager: ThemeManager = .shared,
        settings: MewtySettings = .shared,
        notificationCenter: AgentNotificationCenter = .shared
    ) {
        self.tabStore = tabStore
        self.runtime = runtime
        self.themeManager = themeManager
        self.settings = settings
        self.notificationCenter = notificationCenter

        let initialTheme = themeManager.activeTheme
        let initialSettings = settings.values
        let initialDisplayPrefs = ChromeDisplayPreferences(from: initialSettings)
        self.lastAppliedTheme = initialTheme
        self.lastAppliedSettings = initialSettings

        self.railView = TabRailView(theme: initialTheme, displayPreferences: initialDisplayPrefs)
        self.stageView = TerminalStageView(theme: initialTheme, displayPreferences: initialDisplayPrefs)
        self.detailsPanelView = DetailsPanelView(
            theme: initialTheme,
            settings: settings,
            displayPreferences: initialDisplayPrefs
        )
        self.columnsView = WindowColumnsView(sidebar: railView, stage: stageView, details: detailsPanelView)
        self.isSidebarCollapsed = !initialSettings.showSidebarOnLaunch
        self.isDetailsPanelVisible = initialSettings.showDetailsPanelOnLaunch

        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 1120, height: 720),
            styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        window.title = "Mewty"
        WindowChromeMetrics.applyAppleCompactTitlebar(to: window, toolbarIdentifier: "MewtyMainToolbar")
        window.isMovableByWindowBackground = false
        window.contentMinSize = NSSize(width: 560, height: 360)
        window.tabbingMode = .disallowed

        super.init(window: window)
        window.delegate = self
        tabStore.sessionPresenter = self

        window.contentView = columnsView
        syncWindowChromeMetrics()
        bindStore()
        updatePanels()
        applyTheme(initialTheme, syncGhostty: false)

        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleThemeDidChange(_:)),
            name: .mewtyThemeDidChange,
            object: themeManager
        )
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleSettingsDidChange(_:)),
            name: .mewtySettingsDidChange,
            object: settings
        )
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleApplicationDidResignActive(_:)),
            name: NSApplication.didResignActiveNotification,
            object: nil
        )
        keyMonitor = LocalKeyMonitor { [weak self] in
            self?.handleKeyDown($0) ?? false
        }

        window.center()
        if tabStore.sessions.isEmpty {
            tabStore.createTab(profile: .shell())
        } else {
            renderState(scope: .structural)
        }
    }

    @available(*, unavailable)
    public required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    deinit {
        NotificationCenter.default.removeObserver(self)
    }

    public var quickSwitcher: QuickSwitcherPanel? {
        quickSwitcherPanel
    }

    var copyToPasteboard: (String) -> Void = {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString($0, forType: .string)
    }

    /// Handles `⌃⇥` and `⌃⇧⇥`, and `⌘⇧P` while the command palette itself has the keyboard.
    private func handleKeyDown(_ event: NSEvent) -> Bool {
        let modifiers = event.modifierFlags.intersection(.deviceIndependentFlagsMask)

        // The key code finds the physical P on keyboard layouts without Latin letters.
        let palette = Shortcut.commandPalette.keys
        if modifiers == palette.modifiers,
           event.charactersIgnoringModifiers?.lowercased() == palette.key || event.keyCode == 35,
           let quickSwitcherPanel, quickSwitcherPanel.isVisible
        {
            quickSwitcherPanel.dismiss(restoreParentFocus: true)
            return true
        }

        guard event.window === window, event.keyCode == KeyCode.tab else { return false }
        switch modifiers {
        case Shortcut.cycleTabsForward.keys.modifiers:
            window?.commitActiveTextEditor()
            tabStore.selectNextTab()
        case Shortcut.cycleTabsBackward.keys.modifiers:
            window?.commitActiveTextEditor()
            tabStore.selectPreviousTab()
        default:
            return false
        }
        return true
    }

    @objc private func handleApplicationDidResignActive(_: Notification) {
        syncDockBadge()
    }

    /// Reads exact live traffic-light geometry from the OS titlebar and applies it identically
    /// to the left rail, center stage header, and right details panel.
    public func syncWindowChromeMetrics() {
        guard let window else { return }
        let layout = WindowChromeMetrics.measure(in: window)
        railView.applyChromeLayout(layout)
        stageView.applyChromeLayout(layout)
        detailsPanelView.applyChromeLayout(layout)
    }

    @objc private func handleThemeDidChange(_ notification: Notification) {
        let nextTheme = themeManager.activeTheme
        guard notification.mewtyActiveThemeDidChange || nextTheme != lastAppliedTheme else {
            return
        }
        applyTheme(nextTheme, syncGhostty: true)
    }

    @objc private func handleSettingsDidChange(_: Notification) {
        guard settings.values != lastAppliedSettings else { return }
        if settings.values.matchesExcludingThemePreferences(lastAppliedSettings) {
            lastAppliedSettings = settings.values
            return
        }
        runtime.applySettings(settings.values)
        applySettings()
    }

    /// Brings the window in line with the settings, apart from the theme and the terminals themselves.
    private func applySettings() {
        let values = settings.values
        let previous = lastAppliedSettings
        lastAppliedSettings = values

        syncDockBadge()
        let displayPreferences = ChromeDisplayPreferences(from: values)
        railView.applyDisplayPreferences(displayPreferences)
        stageView.applyDisplayPreferences(displayPreferences)
        detailsPanelView.applyDisplayPreferences(displayPreferences)
        quickSwitcherPanel?.applyDisplayPreferences(displayPreferences)

        if values.allowProgramsToSetTitle != previous.allowProgramsToSetTitle {
            renderState(scope: .tabMetadata)
        } else if displayPreferences != ChromeDisplayPreferences(from: previous) {
            refreshDetailsPanel(activeSnapshot: tabStore.activeSnapshot, forceProcessRefresh: false)
        }
        if updateColumns() {
            layOutTerminal()
        }
    }

    private func bindStore() {
        railView.onAction = { [weak self] action in
            self?.handleRailAction(action)
        }

        stageView.shouldPreserveExternalFocus = { [weak self] in
            self?.detailsPanelView.isFilterFieldFocused ?? false
        }
        stageView.headerView.onShowLeftSidebar = { [weak self] in
            self?.toggleSidebar(nil)
        }
        stageView.headerView.onToggleDetailsPanel = { [weak self] in
            self?.toggleDetailsPanel(nil)
        }

        detailsPanelView.onHidePanel = { [weak self] in
            self?.toggleDetailsPanel(nil)
        }
        detailsPanelView.onRequestFocusTerminal = { [weak self] in
            self?.stageView.focusActiveTerminal()
        }
        detailsPanelView.onNewTabInDirectory = { [weak self] directory in
            self?.tabStore.createTab(profile: .shell(workingDirectory: directory))
        }
        detailsPanelView.onJumpToPrompt = { [weak self] tabID, promptID in
            self?.tabStore.jumpToPrompt(tabID: tabID, promptID: promptID)
        }
        detailsPanelView.onSelectSubagent = { [weak self] tabID, subagentID in
            self?.tabStore.jumpToSubagent(tabID: tabID, subagentID: subagentID)
        }
        detailsPanelView.onSelectTabChanged = { [weak self] _ in
            guard let self, self.isDetailsPanelVisible else { return }
            self.refreshDetailsPanel(
                activeSnapshot: self.tabStore.activeSnapshot,
                forceProcessRefresh: true
            )
        }

        processTree.onLoad = { [weak self] processes in
            guard let self else { return }
            self.detailsPanelView.update(snapshot: self.tabStore.activeSnapshot, processTree: processes)
        }

        tabStore.onScopedChange = { [weak self] scope in
            self?.renderState(scope: scope)
        }

        tabStore.onLastTabClosed = { [weak self] in
            self?.window?.close()
        }
    }

    private func handleRailAction(_ action: TabRailAction) {
        switch action {
        case let .selectTab(id):
            let wasActive = (tabStore.activeTabID == id)
            tabStore.selectTab(id: id)
            if wasActive {
                stageView.focusActiveTerminal()
            }
        case let .selectSubagent(tabID, subagentID):
            _ = tabStore.jumpToSubagent(tabID: tabID, subagentID: subagentID)
        case let .createTab(profile):
            tabStore.createTab(profile: profile)
        case let .closeTab(id):
            requestCloseTab(id: id)
        case let .toggleSubagentTree(id):
            tabStore.toggleSubagentTree(for: id)
        case let .renameTab(id, title):
            tabStore.renameTab(id: id, title: title)
        case let .copyWorkingDirectory(id):
            copyWorkingDirectory(forTabID: id)
        case let .createGroup(tabID):
            tabStore.createGroup(forTabID: tabID)
        case let .moveTabToGroup(tabID, groupID):
            tabStore.moveTabToGroup(tabID: tabID, groupID: groupID)
        case let .removeTabFromGroup(id):
            tabStore.removeTabFromGroup(tabID: id)
        case let .toggleGroupCollapsed(id):
            tabStore.toggleGroupCollapsed(id: id)
        case let .renameGroup(id, name):
            tabStore.renameGroup(id: id, name: name)
        case let .setGroupColor(id, color):
            tabStore.setGroupColor(id: id, color: color)
        case let .ungroup(id):
            tabStore.ungroup(id: id)
        case .hideSidebar:
            toggleSidebar(nil)
        case .finishInlineRename:
            stageView.focusActiveTerminal()
        }
    }

    // MARK: - Side Panels

    /// Shows or hides the side panels as `isSidebarCollapsed` and `isDetailsPanelVisible` say.
    private func updatePanels() {
        railView.isHidden = isSidebarCollapsed
        detailsPanelView.setPanelVisible(isDetailsPanelVisible)
        stageView.setSidebarStates(leftCollapsed: isSidebarCollapsed, detailsVisible: isDetailsPanelVisible)
        updateColumns()
    }

    /// Returns whether a panel became wider or narrower.
    @discardableResult
    private func updateColumns() -> Bool {
        columnsView.show(
            sidebar: isSidebarCollapsed ? nil : CGFloat(settings.values.sidebarWidth),
            details: isDetailsPanelVisible ? CGFloat(settings.values.detailsPanelWidth) : nil,
            theme: lastAppliedTheme
        )
    }

    private func layOutTerminal() {
        window?.contentView?.layoutSubtreeIfNeeded()
        tabStore.activeTerminalSession?.terminalView.fitToSize()
    }

    // MARK: - Live Theme Application

    public func applyTheme(_ theme: MewtyTheme, syncGhostty: Bool = true) {
        lastAppliedTheme = theme
        if syncGhostty {
            runtime.applyTheme(theme)
        }

        CATransaction.withoutActions {
            if let window {
                window.appearance = theme.appearance
                window.isOpaque = true
                window.backgroundColor = theme.windowBackground.nsColor
            }
        }
        updateColumns()

        railView.applyTheme(theme)
        stageView.applyTheme(theme)
        if isDetailsPanelVisible {
            detailsPanelView.applyTheme(theme)
            detailsNeedsThemeSync = false
        } else {
            detailsNeedsThemeSync = true
        }
        quickSwitcherPanel?.applyTheme(theme)

        layOutTerminal()
    }

    // MARK: - Scoped State Rendering & Async Process Tree Refresh

    private func renderState(scope: TabStoreChangeScope) {
        let snapshots = tabStore.snapshots
        let activeSnapshot = snapshots.first(where: \.isActive)

        railView.update(snapshots: snapshots)
        stageView.updateHeader(snapshot: activeSnapshot)

        if scope == .structural || scope == .activeSelection {
            stageView.sync(sessions: tabStore.terminalSessions, activeID: tabStore.activeTabID)
        }

        let targetWindowTitle = activeSnapshot?.displayTitle ?? "Mewty"
        if window?.title != targetWindowTitle {
            window?.title = targetWindowTitle
        }

        if let quickSwitcherPanel, quickSwitcherPanel.isVisible {
            quickSwitcherPanel.refreshCatalog(
                snapshots: snapshots,
                defaultAgent: settings.values.resolvedDefaultAgent
            )
        }

        if isDetailsPanelVisible {
            refreshDetailsPanel(
                activeSnapshot: activeSnapshot,
                forceProcessRefresh: scope == .structural || scope == .activeSelection
            )
        }

        syncDockBadge()
    }

    private func syncDockBadge() {
        let appIsActive = NSApp?.isActive ?? false
        notificationCenter.syncDockBadge(
            attentionCount: tabStore.attentionCount(excludingActiveTab: appIsActive),
            enabled: settings.values.showDockBadge
        )
    }

    /// Surfaces the window and navigates directly to a tab (and optional subagent) from a
    /// clicked macOS notification banner, expanding collapsed subagent trees automatically.
    public func navigateToNotificationTarget(tabID: UUID, subagentID: String? = nil) {
        if let window {
            if window.isMiniaturized {
                window.deminiaturize(nil)
            }
            if !window.isVisible {
                showWindow(nil)
            }
            window.makeKeyAndOrderFront(nil)
        }
        if let subagentID, !subagentID.isEmpty {
            _ = tabStore.jumpToSubagent(tabID: tabID, subagentID: subagentID, expandTreeIfNeeded: true)
        } else {
            tabStore.selectTab(id: tabID)
        }
        notificationCenter.clearNotifications(forTabID: tabID)
        syncDockBadge()
        stageView.focusActiveTerminal()
    }

    private func refreshDetailsPanel(activeSnapshot: TabSnapshot?, forceProcessRefresh: Bool) {
        guard isDetailsPanelVisible else { return }

        guard let activeSnapshot, detailsPanelView.selectedTab == .info else {
            processTree.cancel()
            detailsPanelView.update(snapshot: activeSnapshot, processTree: [])
            return
        }

        let processes: [ProcessDescriptor]
        if let session = tabStore.activeTerminalSession, session.id == activeSnapshot.id {
            processes = processTree.processes(
                of: .init(
                    tabID: session.id,
                    foregroundPID: session.foregroundPID,
                    trackedAgentPID: session.trackedAgentPID
                ),
                reload: forceProcessRefresh
            )
        } else {
            processTree.cancel()
            processes = tabStore.activeSession?.currentProcessTree() ?? []
        }
        detailsPanelView.update(snapshot: activeSnapshot, processTree: processes)
    }

    // MARK: - TerminalSessionPresenter

    public func session(
        _ session: TerminalSession,
        requestClipboardConfirmation request: TerminalClipboardConfirmationRequest
    ) {
        guard let window, window.attachedSheet == nil else {
            request.respond(allow: false)
            return
        }

        let alert = ClipboardConfirmation.makeAlert(
            for: request,
            sessionTitle: session.displayTitle,
            theme: themeManager.activeTheme
        )
        alert.beginSheetModal(for: window) { response in
            request.respond(allow: response == .alertFirstButtonReturn)
        }
    }

    public func session(_: TerminalSession, openExternalURL url: URL) {
        NSWorkspace.shared.open(url)
    }

    public func session(_: TerminalSession, didEmitNotification payload: AgentNotificationPayload) {
        notificationCenter.deliver(payload)
    }

    public func sessionDidClearNotifications(_ session: TerminalSession) {
        notificationCenter.clearNotifications(forTabID: session.id)
    }

    public func session(_ session: TerminalSession, didClearSubagentNotification subagentID: String) {
        notificationCenter.clearNotification(forTabID: session.id, subagentID: subagentID)
    }

    public func sessionDidTerminate(_ session: TerminalSession) {
        notificationCenter.tabDidClose(tabID: session.id)
    }

    // MARK: - Window Actions (Menu & Keyboard Targets)

    public func openSettings(section: SettingsSection? = nil) {
        if settingsWindowController == nil {
            let controller = SettingsWindowController(
                settings: settings,
                themeManager: themeManager,
                notificationCenter: notificationCenter,
                currentTabSnapshotsProvider: { [weak self] in
                    self?.tabStore.snapshots ?? []
                },
                activeWorkingDirectoryProvider: { [weak self] in
                    self?.tabStore.activeSession?.resolvedWorkingDirectory
                        ?? FileManager.default.homeDirectoryForCurrentUser.path
                },
                activeProjectNameProvider: { [weak self] in
                    self?.tabStore.activeSession?.projectName
                },
                onLaunchRecipe: { [weak self] recipe in
                    self?.tabStore.launchRecipe(recipe)
                },
                onLaunchAgentPair: { [weak self] defaultAgent, cwd in
                    self?.tabStore.launchRecipe(MewtyRecipe.agentShellStarter(agent: defaultAgent, workingDirectory: cwd))
                },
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
        settingsWindowController?.present(section: section, relativeTo: window)
    }

    @objc public func openGeneralSettings(_: Any?) {
        openSettings(section: nil)
    }

    @objc public func openAppearanceSettings(_: Any?) {
        openSettings(section: .appearance)
    }

    /// Toggles the Ghostty-aligned Command Palette & Quick Switcher (`⌘⇧P`).
    @objc public func toggleCommandPalette(_: Any?) {
        guard let window else { return }
        window.commitActiveTextEditor()
        let palette = quickSwitcherPanel ?? makeQuickSwitcherPanel()
        quickSwitcherPanel = palette
        palette.toggle(
            in: window,
            snapshots: tabStore.snapshots,
            activeTheme: themeManager.activeTheme,
            defaultAgent: settings.values.resolvedDefaultAgent
        )
    }

    private func makeQuickSwitcherPanel() -> QuickSwitcherPanel {
        let palette = QuickSwitcherPanel(
            theme: themeManager.activeTheme,
            displayPreferences: ChromeDisplayPreferences(from: lastAppliedSettings)
        )
        palette.onSelectAction = { [weak self] action in
            self?.executeQuickSwitcherAction(action)
        }
        palette.onDismiss = { [weak self] in
            self?.stageView.focusActiveTerminal()
        }
        return palette
    }

    public func executeQuickSwitcherAction(_ action: QuickSwitcherAction) {
        switch action {
        case let .selectTab(tabID):
            tabStore.selectTab(id: tabID)
            stageView.focusActiveTerminal()

        case let .selectSubagent(tabID, subagentID):
            _ = tabStore.jumpToSubagent(tabID: tabID, subagentID: subagentID, expandTreeIfNeeded: true)
            stageView.focusActiveTerminal()

        case let .launchTab(profile):
            tabStore.createTab(profile: profile)
            stageView.focusActiveTerminal()

        case let .runCommand(command):
            perform(command)
            if !command.opensSettings, command != .closeActiveTab {
                stageView.focusActiveTerminal()
            }

        case let .moveActiveTabToGroup(groupID):
            performOnActiveTab { .moveTabToGroup(tabID: $0, groupID: groupID) }
            stageView.focusActiveTerminal()
        }
    }

    private func perform(_ command: PaletteCommand) {
        switch command {
        case .nextWaitingTab: selectNextWaitingTab(nil)
        case .toggleSubagentTree: toggleSubagentTree(nil)
        case .toggleSidebar: toggleSidebar(nil)
        case .toggleInbox: toggleInbox(nil)
        case .toggleDetailsPanel: toggleDetailsPanel(nil)
        case .clearScreen: clearScreen(nil)
        case .reloadConfig: reloadConfiguration(nil)
        case .openSettings: openSettings(section: nil)
        case .openThemes: openSettings(section: .appearance)
        case .increaseFontSize: increaseFontSize(nil)
        case .decreaseFontSize: decreaseFontSize(nil)
        case .resetFontSize: resetFontSize(nil)
        case .toggleFullScreen: toggleWindowFullScreen(nil)
        case .newGroup: performOnActiveTab { .createGroup(tabID: $0) }
        case .removeFromGroup: performOnActiveTab { .removeTabFromGroup($0) }
        case .closeActiveTab: closeActiveTab(nil)
        }
    }

    private func performOnActiveTab(_ action: (UUID) -> TabRailAction) {
        if let tabID = tabStore.activeTabID {
            handleRailAction(action(tabID))
        }
    }

    /// Fills the menu bar's list of groups for the active tab.
    public func updateGroupMenu(_ menu: NSMenu) {
        guard let tabID = tabStore.activeTabID else { return menu.removeAllItems() }
        TabGroupMenu.fill(
            menu,
            tabID: tabID,
            groups: tabStore.groups,
            currentGroupID: tabStore.group(forTabID: tabID)?.id,
            theme: themeManager.activeTheme
        ) { [weak self] in
            self?.handleRailAction($0)
        }
    }

    @objc public func clearScreen(_: Any?) {
        _ = tabStore.activeTerminalSession?.terminalView.performBindingAction("clear_screen")
    }

    @objc public func increaseFontSize(_: Any?) {
        _ = tabStore.activeTerminalSession?.terminalView.performBindingAction("increase_font_size:1")
    }

    @objc public func decreaseFontSize(_: Any?) {
        _ = tabStore.activeTerminalSession?.terminalView.performBindingAction("decrease_font_size:1")
    }

    @objc public func resetFontSize(_: Any?) {
        _ = tabStore.activeTerminalSession?.terminalView.performBindingAction("reset_font_size")
    }

    /// Ghostty-aligned `⌘⇧,` Reload Configuration (hot-reloads Ghostty config, Mewty settings & themes in one pass).
    @objc public func reloadConfiguration(_: Any?) {
        settings.reloadFromDisk()
        themeManager.reloadThemes()
        runtime.reloadUserConfiguration(settings: settings.values, theme: themeManager.activeTheme)
        layOutTerminal()
        renderState(scope: .tabMetadata)
    }

    @objc public func closeCurrentWindow(_: Any?) {
        window?.performClose(nil)
    }

    @objc public func toggleWindowFullScreen(_: Any?) {
        window?.toggleFullScreen(nil)
    }

    @objc public func newTab(_: Any?) {
        tabStore.createTab(profile: .shell())
    }

    @objc public func newDefaultAgentTab(_: Any?) {
        let agent = settings.values.resolvedDefaultAgent
        tabStore.createTab(profile: .agent(agent))
    }

    @objc public func newAgentTabFromMenuItem(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String,
              let kind = AgentKind(rawValue: raw),
              kind != .shell
        else { return }
        tabStore.createTab(profile: .agent(kind))
    }

    @objc public func closeActiveTab(_: Any?) {
        guard let active = tabStore.activeSession else { return }
        requestCloseTab(id: active.id)
    }

    public func requestCloseTab(id targetID: UUID) {
        guard let blocking = sessionsToConfirmClosing.first(where: { $0.id == targetID }) else {
            tabStore.closeTab(id: targetID)
            return
        }
        closeConfirmation.ask(
            toClose: .tab,
            with: [blocking],
            in: window,
            theme: themeManager.activeTheme
        ) { [weak self] in
            self?.tabStore.closeTab(id: targetID)
        }
    }

    /// The tabs that may only be closed once the user has agreed.
    private var sessionsToConfirmClosing: [any TabSessionProviding] {
        guard settings.values.confirmBeforeClosingActiveTabs else { return [] }
        return tabStore.sessionsRequiringCloseConfirmation(ignoreIdleAgents: settings.values.ignoreIdleAgentsOnClose)
    }

    /// Copies the live working directory path of `tabID` to the macOS pasteboard.
    public func copyWorkingDirectory(forTabID tabID: UUID) {
        guard let path = tabStore.workingDirectoryForCopy(tabID: tabID) else { return }
        copyToPasteboard(path)
    }

    /// Prompts for confirmation before quitting the application (`⌘Q` / menu / Dock) whenever
    /// any open tab has a running or live coding agent session.
    public func confirmApplicationTermination() -> Bool {
        let blocking = sessionsToConfirmClosing
        guard !blocking.isEmpty else { return true }
        if closeConfirmation.answer == nil {
            window?.makeKeyAndOrderFront(nil)
        }
        return closeConfirmation.confirms(closing: .app, with: blocking, theme: themeManager.activeTheme)
    }

    @objc public func selectNextTab(_: Any?) {
        tabStore.selectNextTab()
    }

    @objc public func selectPreviousTab(_: Any?) {
        tabStore.selectPreviousTab()
    }

    @objc public func selectTabByMenuItem(_ sender: NSMenuItem) {
        selectTabShortcut(slot: sender.tag)
    }

    public func selectTabShortcut(slot: Int) {
        tabStore.selectTabShortcut(slot: slot)
    }

    @objc public func selectNextWaitingTab(_: Any?) {
        tabStore.selectNextWaitingTab()
    }

    @objc public func toggleInbox(_: Any?) {
        if isSidebarCollapsed {
            toggleSidebar(nil)
        }
        railView.toggleInboxMode()
    }

    @objc public func toggleSubagentTree(_: Any?) {
        tabStore.toggleActiveSubagentTree()
    }

    @objc public func toggleSidebar(_: Any?) {
        isSidebarCollapsed.toggle()
        if isSidebarCollapsed {
            window?.commitActiveTextEditor()
        }
        updatePanels()
        window?.contentView?.layoutSubtreeIfNeeded()
        if !isSidebarCollapsed {
            railView.syncHoverStateFromCursor()
        }
        tabStore.activeTerminalSession?.terminalView.fitToSize()
        if isSidebarCollapsed {
            stageView.focusActiveTerminal()
        }
    }

    @objc public func toggleDetailsPanel(_: Any?) {
        setDetailsPanelVisible(!isDetailsPanelVisible)
    }

    @objc public func showDetailsInfo(_: Any?) {
        detailsPanelView.selectTab(.info)
        if !isDetailsPanelVisible {
            setDetailsPanelVisible(true)
        }
    }

    @objc public func showDetailsPrompts(_: Any?) {
        detailsPanelView.selectTab(.prompts)
        if !isDetailsPanelVisible {
            setDetailsPanelVisible(true)
        }
    }

    private func setDetailsPanelVisible(_ visible: Bool) {
        isDetailsPanelVisible = visible
        if !visible {
            processTree.cancel()
        } else if detailsNeedsThemeSync {
            detailsPanelView.applyTheme(themeManager.activeTheme)
            detailsNeedsThemeSync = false
        }

        updatePanels()

        if visible {
            refreshDetailsPanel(
                activeSnapshot: tabStore.activeSnapshot,
                forceProcessRefresh: true
            )
        }

        window?.contentView?.layoutSubtreeIfNeeded()
        if visible {
            detailsPanelView.syncHoverStateFromCursor()
        }
        tabStore.activeTerminalSession?.terminalView.fitToSize()
    }

    // MARK: - NSWindowDelegate

    public func windowDidBecomeKey(_: Notification) {
        syncWindowChromeMetrics()
        stageView.setWindowOccluded(false)
        tabStore.activeSession?.markNotificationsRead()
        syncDockBadge()
    }

    public func windowDidEnterFullScreen(_: Notification) {
        syncWindowChromeMetrics()
    }

    public func windowDidExitFullScreen(_: Notification) {
        syncWindowChromeMetrics()
    }

    public func windowDidChangeOcclusionState(_: Notification) {
        guard let window else { return }
        let isVisible = window.occlusionState.contains(.visible) && !window.isMiniaturized
        stageView.setWindowOccluded(!isVisible)
        if !isVisible {
            quickSwitcherPanel?.dismiss(restoreParentFocus: false)
        }
    }

    public func windowDidMiniaturize(_: Notification) {
        quickSwitcherPanel?.dismiss(restoreParentFocus: false)
        stageView.setWindowOccluded(true)
    }

    public func windowDidDeminiaturize(_: Notification) {
        stageView.setWindowOccluded(false)
    }

    public func windowShouldClose(_: NSWindow) -> Bool {
        let blocking = sessionsToConfirmClosing
        return blocking.isEmpty
            || closeConfirmation.confirms(closing: .window, with: blocking, theme: themeManager.activeTheme)
    }

    public func windowWillClose(_: Notification) {
        NotificationCenter.default.removeObserver(self)
        window?.delegate = nil
        keyMonitor = nil
        processTree.cancel()
        detailsPanelView.cancelPendingWork()
        quickSwitcherPanel?.dismiss(restoreParentFocus: false)
        quickSwitcherPanel = nil
        settingsWindowController?.close()
        settingsWindowController = nil
        tabStore.onScopedChange = nil
        tabStore.onLastTabClosed = nil
        // Terminate tabs BEFORE detaching `sessionPresenter` so delivered macOS notification
        // banners for closed tabs are cleared cleanly instead of orphaned.
        tabStore.terminateAll()
        tabStore.sessionPresenter = nil
        stageView.sync(sessions: [], activeID: nil)
        notificationCenter.clearDockBadge()
        let closeHandler = onWindowDidClose
        onWindowDidClose = nil
        closeHandler?()
    }
}
