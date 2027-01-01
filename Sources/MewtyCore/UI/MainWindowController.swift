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
    /// Routes Settings requests (`⌘,`, Command Palette) to `AppDelegate`'s sole Settings window.
    public var onOpenSettings: ((SettingsSection?) -> Void)?

    private let runtime: GhosttyRuntime
    public let railView: TabRailView
    public let stageView: TerminalStageView
    public let detailsPanelView: DetailsPanelView
    private let columnsView: WindowColumnsView
    private var quickSwitcherPanel: QuickSwitcherPanel?

    private var keyMonitor: LocalKeyMonitor?
    private let processTree = ProcessTreeLoader()
    let closeConfirmation = CloseConfirmation()

    private var lastAppliedTheme: MewtyTheme
    private var lastAppliedAccessibility: AccessibilityDisplayOptions
    private var lastAppliedSettings: MewtySettingsValues

    private var isSidebarCollapsed: Bool
    private var isDetailsPanelVisible: Bool
    private var currentColumnsLayout: WindowColumnsLayout?
    /// The panel a command showed last. It stays, however narrow the window, until the width changes.
    private var openedPanel: (panel: WindowColumnsLayout.SidePanel, windowWidth: CGFloat)?
    private var suppressBecomeKeyMarkRead = false

    /// Current terminal-first column layout (exposed for layout & resize verification).
    public var resolvedColumnsLayout: WindowColumnsLayout {
        currentColumnsLayout ?? computeColumnsLayout()
    }

    /// User's manual sidebar preference (preserved untouched across automatic narrow-window collapses).
    public var prefersSidebarVisible: Bool { !isSidebarCollapsed }
    /// User's manual details panel preference (preserved untouched across automatic narrow-window collapses).
    public var prefersDetailsPanelVisible: Bool { isDetailsPanelVisible }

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
        self.lastAppliedTheme = initialTheme
        self.lastAppliedAccessibility = themeManager.accessibilityDisplayOptions
        self.lastAppliedSettings = initialSettings

        self.railView = TabRailView(theme: initialTheme, displayPreferences: ChromeDisplayPreferences(from: initialSettings))
        self.stageView = TerminalStageView(theme: initialTheme)
        self.detailsPanelView = DetailsPanelView(theme: initialTheme)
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
        for name in [NSApplication.didBecomeActiveNotification, NSApplication.didResignActiveNotification] {
            NotificationCenter.default.addObserver(
                self, selector: #selector(syncWindowAttention), name: name, object: nil
            )
        }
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
    func handleKeyDown(_ event: NSEvent) -> Bool {
        // Caps Lock counts as a modifier too, but does not make it another shortcut.
        let modifiers = event.modifierFlags.intersection([.command, .control, .option, .shift])

        // The key code finds the physical P on keyboard layouts without Latin letters.
        let palette = Shortcut.commandPalette.keys
        if modifiers == palette.modifiers,
           event.charactersIgnoringModifiers?.lowercased() == palette.key || event.keyCode == 35,
           let quickSwitcherPanel, quickSwitcherPanel.isVisible
        {
            quickSwitcherPanel.dismiss(restoreParentFocus: true)
            return true
        }

        guard event.window === window else { return false }
        if event.keyCode == KeyCode.escape { return railView.cancelDrag() }
        guard event.keyCode == KeyCode.tab else { return false }
        switch modifiers {
        case Shortcut.cycleTabsForward.keys.modifiers:
            window?.commitActiveTextEditor()
            selectNextTab(nil)
        case Shortcut.cycleTabsBackward.keys.modifiers:
            window?.commitActiveTextEditor()
            selectPreviousTab(nil)
        default:
            return false
        }
        return true
    }

    public var isTerminalWindowFocused: Bool {
        guard let window else { return false }
        return window.isKeyWindow && window.isVisible && !window.isMiniaturized
            && window.occlusionState.contains(.visible) && quickSwitcherPanel?.isVisible != true
    }

    public var viewedTabID: UUID? {
        NSApp?.isActive == true && isTerminalWindowFocused ? tabStore.activeTabID : nil
    }

    @objc private func syncWindowAttention() {
        if !suppressBecomeKeyMarkRead, let viewedTabID {
            tabStore.acknowledgeTabRead(tabID: viewedTabID)
        }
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

    @objc private func handleThemeDidChange(_: Notification) {
        let nextTheme = themeManager.activeTheme
        let nextAccessibility = themeManager.accessibilityDisplayOptions
        guard nextTheme != lastAppliedTheme || nextAccessibility != lastAppliedAccessibility else {
            return
        }
        applyTheme(nextTheme, syncGhostty: false)
    }

    @objc private func handleSettingsDidChange(_: Notification) {
        guard settings.values != lastAppliedSettings else { return }
        if settings.values.matchesExcludingThemePreferences(lastAppliedSettings) {
            lastAppliedSettings = settings.values
            return
        }
        applySettings()
    }

    /// Brings the window in line with the settings, apart from the theme and the terminals themselves.
    private func applySettings() {
        let values = settings.values
        let previous = lastAppliedSettings
        lastAppliedSettings = values

        syncDockBadge()
        railView.applyDisplayPreferences(ChromeDisplayPreferences(from: values))

        if values.allowProgramsToSetTitle != previous.allowProgramsToSetTitle {
            renderState(scope: .tabMetadata(tabID: nil))
        }
        if updatePanels() {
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
            self?.createAndRevealTab(profile: .shell(workingDirectory: directory))
        }
        detailsPanelView.onJumpToPrompt = { [weak self] tabID, promptID in
            self?.tabStore.jumpToPrompt(tabID: tabID, promptID: promptID)
        }
        detailsPanelView.onSelectSubagent = { [weak self] tabID, subagentID in
            self?.navigateToTarget(tabID: tabID, subagentID: subagentID, exitInboxIfFiltered: true, focusTerminal: true)
        }
        detailsPanelView.onSelectTabChanged = { [weak self] _ in
            guard let self, self.resolvedColumnsLayout.showsDetails else { return }
            self.refreshDetailsPanel(
                activeSnapshot: self.tabStore.activeSnapshot,
                forceProcessRefresh: true
            )
        }
        detailsPanelView.onTechnicalDetailsExpansionChanged = { [weak self] expanded in
            guard let self, self.resolvedColumnsLayout.showsDetails else { return }
            self.refreshDetailsPanel(
                activeSnapshot: self.tabStore.activeSnapshot,
                forceProcessRefresh: expanded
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
            navigateToTarget(tabID: id, subagentID: nil, exitInboxIfFiltered: false, focusTerminal: wasActive)
        case let .selectSubagent(tabID, subagentID):
            navigateToTarget(tabID: tabID, subagentID: subagentID, exitInboxIfFiltered: false, focusTerminal: true)
        case let .createTab(profile):
            createAndRevealTab(profile: profile)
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
        case let .moveTab(id, target):
            tabStore.moveTab(id: id, to: target)
        case let .moveGroup(id, index):
            tabStore.moveGroup(id: id, to: index)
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

    // MARK: - Side Panels (Terminal-First Layout)

    private var currentAvailableWidth: CGFloat {
        let boundsWidth = columnsView.bounds.width
        if boundsWidth > 0 { return boundsWidth }
        if let rectWidth = window?.contentLayoutRect.width, rectWidth > 0 { return rectWidth }
        return 1120
    }

    private func computeColumnsLayout() -> WindowColumnsLayout {
        let availableWidth = currentAvailableWidth
        let fontSize = tabStore.activeTerminalSession?.terminalView.fontSize.map { CGFloat($0) }
            ?? CGFloat(runtime.effectiveFontSize(for: settings.values).value)
        let minTerminalWidth = WindowColumnsLayout.minimumTerminalWidth(forFontPointSize: fontSize)
        return WindowColumnsLayout.resolve(
            availableWidth: availableWidth,
            wantSidebar: !isSidebarCollapsed,
            preferredSidebarWidth: CGFloat(settings.values.sidebarWidth),
            wantDetails: isDetailsPanelVisible,
            preferredDetailsWidth: CGFloat(settings.values.detailsPanelWidth),
            hasSidebarDivider: lastAppliedTheme.sidebarDividerColor != nil,
            hasDetailsDivider: lastAppliedTheme.detailsDividerColor != nil,
            minTerminalWidth: minTerminalWidth,
            keeping: openedPanel?.panel
        )
    }

    /// Shows or hides the side panels using terminal-first column allocation without mutating the
    /// user's manual `isSidebarCollapsed` or `isDetailsPanelVisible` preferences.
    @discardableResult
    private func updatePanels() -> Bool {
        if let openedPanel, openedPanel.windowWidth != currentAvailableWidth {
            self.openedPanel = nil
        }
        let layout = computeColumnsLayout()
        let wasDetailsVisible = currentColumnsLayout?.showsDetails ?? false
        let restoringSidebar = layout.showsSidebar && railView.isHidden
        currentColumnsLayout = layout

        railView.isHidden = !layout.showsSidebar
        detailsPanelView.setPanelVisible(layout.showsDetails)
        stageView.setSidebarStates(
            leftCollapsed: !layout.showsSidebar,
            detailsVisible: layout.showsDetails
        )
        let widthChanged = columnsView.show(
            sidebar: layout.sidebarWidth,
            details: layout.detailsWidth,
            theme: lastAppliedTheme,
            accessibility: lastAppliedAccessibility
        )

        if restoringSidebar {
            railView.update(snapshots: tabStore.snapshots)
            if let active = tabStore.activeTabID {
                railView.revealEntry(tabID: active, subagentID: tabStore.selectedSubagentID)
            }
        }
        if !layout.showsDetails {
            processTree.cancel()
        } else if !wasDetailsVisible {
            detailsPanelView.syncPendingUpdatesIfVisible()
            refreshDetailsPanel(
                activeSnapshot: tabStore.activeSnapshot,
                forceProcessRefresh: detailsPanelView.isTechnicalDetailsExpanded
            )
        }
        return widthChanged
    }

    public func sessionDidChangeFontSize(_ session: TerminalSession) {
        if session.isTabSelected, session.attachedSurface != nil, updatePanels() {
            layOutTerminal()
        }
    }

    private func layOutTerminal() {
        window?.contentView?.layoutSubtreeIfNeeded()
        tabStore.activeTerminalSession?.terminalView.fitToSize()
    }

    // MARK: - Live Theme Application

    public func applyTheme(_ theme: MewtyTheme, syncGhostty: Bool = true) {
        let accessibility = themeManager.accessibilityDisplayOptions
        lastAppliedTheme = theme
        lastAppliedAccessibility = accessibility
        if syncGhostty {
            runtime.applyTheme(theme)
        }

        let usesGlass = theme.usesFrostedGlass(accessibility: accessibility)
        CATransaction.withoutActions {
            if let window {
                window.appearance = theme.appearance
                window.isOpaque = !usesGlass
                window.backgroundColor = usesGlass ? .clear : theme.windowBackground.nsColor
            }
        }
        updatePanels()

        railView.applyTheme(theme, accessibility: accessibility)
        stageView.applyTheme(theme)
        detailsPanelView.applyTheme(theme, accessibility: accessibility)
        quickSwitcherPanel?.applyTheme(theme, accessibility: accessibility)

        layOutTerminal()
    }

    // MARK: - Scoped State Rendering & Async Process Tree Refresh

    private func renderState(scope: TabStoreChangeScope) {
        let affectsActiveTab = scope.affectedTabID == nil || scope.affectedTabID == tabStore.activeTabID
        let paletteVisible = quickSwitcherPanel?.isVisible == true

        let activeSnapshot: TabSnapshot?
        if let tabID = scope.affectedTabID, !paletteVisible {
            let changedSnapshot = tabStore.snapshot(forTabID: tabID)
            if !railView.isHidden {
                if let changedSnapshot, railView.updateTab(snapshot: changedSnapshot) {
                    // Single-tab fast path updated only the changed row.
                } else {
                    railView.update(snapshots: tabStore.snapshots)
                }
            }
            activeSnapshot = affectsActiveTab ? changedSnapshot : nil
        } else {
            let needsList = !railView.isHidden || paletteVisible
            let snapshots = needsList ? tabStore.snapshots : []
            if !railView.isHidden {
                railView.update(snapshots: snapshots)
            }
            if paletteVisible {
                quickSwitcherPanel?.refreshCatalog(
                    snapshots: snapshots,
                    defaultAgent: settings.values.resolvedDefaultAgent
                )
            }
            activeSnapshot = needsList ? snapshots.first(where: \.isActive) : (affectsActiveTab ? tabStore.activeSnapshot : nil)
        }

        if scope == .structural || scope == .activeSelection {
            stageView.sync(sessions: tabStore.terminalSessions, activeID: tabStore.activeTabID)
            if updatePanels() { layOutTerminal() }
        }

        if affectsActiveTab {
            stageView.updateHeader(snapshot: activeSnapshot)
            let targetWindowTitle = activeSnapshot?.displayTitle ?? "Mewty"
            if window?.title != targetWindowTitle {
                window?.title = targetWindowTitle
            }
        }

        if resolvedColumnsLayout.showsDetails && affectsActiveTab {
            refreshDetailsPanel(
                activeSnapshot: activeSnapshot,
                forceProcessRefresh: scope == .structural || scope == .activeSelection
            )
        }

        syncDockBadge()
    }

    private func syncDockBadge() {
        notificationCenter.syncDockBadge(
            attentionCount: tabStore.attentionCount(excludingActiveTab: viewedTabID != nil),
            enabled: settings.values.showDockBadge
        )
    }

    /// Shared locate-first navigation used by notifications, `⌘⇧U`, Command Palette, tab shortcuts,
    /// and rail interactions:
    /// 1. Expands any collapsed group & subagent tree and selects the target WITHOUT clearing read state yet.
    /// 2. If Inbox mode currently hides the target (and `exitInboxIfFiltered` is true), exits Inbox mode.
    /// 3. Scrolls the target tab or subagent row into the visible rail viewport FIRST.
    /// 4. Acknowledges read notifications afterward (clearing unread completions & unseen finished
    ///    failures while leaving still-waiting items in attention/Inbox).
    @discardableResult
    public func navigateToTarget(
        tabID: UUID,
        subagentID: String? = nil,
        exitInboxIfFiltered: Bool = true,
        focusTerminal: Bool = true
    ) -> Bool {
        guard tabStore.sessions.contains(where: { $0.id == tabID }) else { return false }

        let resolvedSubagentID = (subagentID?.isEmpty == false) ? subagentID : nil
        if let resolvedSubagentID {
            _ = tabStore.jumpToSubagent(
                tabID: tabID,
                subagentID: resolvedSubagentID,
                expandTreeIfNeeded: true,
                markRead: false
            )
        } else {
            tabStore.selectTab(id: tabID, markRead: false)
        }

        revealInRail(tabID: tabID, subagentID: resolvedSubagentID, exitInboxIfFiltered: exitInboxIfFiltered)

        tabStore.acknowledgeTabRead(tabID: tabID)
        syncDockBadge()
        if focusTerminal {
            stageView.focusActiveTerminal()
        }
        return true
    }

    private func revealInRail(tabID: UUID, subagentID: String? = nil, exitInboxIfFiltered: Bool = true) {
        guard !railView.isHidden else {
            if exitInboxIfFiltered, railView.isInboxMode, tabStore.activeSnapshot?.needsAttention != true {
                railView.setInboxMode(false)
            }
            return
        }
        if exitInboxIfFiltered,
           railView.isInboxMode,
           !railView.containsVisibleEntry(tabID: tabID, subagentID: subagentID)
        {
            railView.setInboxMode(false)
        }
        railView.revealEntry(tabID: tabID, subagentID: subagentID)
    }

    /// Creates a tab, exits Inbox filter if the new tab would be hidden, scrolls it into view, and focuses it.
    @discardableResult
    private func createAndRevealTab(profile: TabLaunchProfile) -> any TabSessionProviding {
        let created = tabStore.createTab(profile: profile)
        revealInRail(tabID: created.id)
        stageView.focusActiveTerminal()
        return created
    }

    /// Launches a batch of explicit profiles (e.g. external directory opens) and reveals the active tab.
    public func launchProfilesAndReveal(_ profiles: [TabLaunchProfile]) {
        guard !profiles.isEmpty else { return }
        tabStore.launchProfiles(profiles)
        if let activeID = tabStore.activeTabID {
            revealInRail(tabID: activeID)
        }
        stageView.focusActiveTerminal()
    }

    /// Surfaces the window and navigates directly to a tab (and optional subagent) from a
    /// clicked macOS notification banner, locating & expanding before acknowledging read state.
    public func navigateToNotificationTarget(tabID: UUID, subagentID: String? = nil) {
        suppressBecomeKeyMarkRead = true
        defer { suppressBecomeKeyMarkRead = false }
        if let window {
            if window.isMiniaturized {
                window.deminiaturize(nil)
            }
            if !window.isVisible {
                showWindow(nil)
            }
            window.makeKeyAndOrderFront(nil)
        }
        _ = navigateToTarget(
            tabID: tabID,
            subagentID: subagentID,
            exitInboxIfFiltered: true,
            focusTerminal: true
        )
        notificationCenter.clearNotifications(forTabID: tabID)
        syncDockBadge()
    }

    private func refreshDetailsPanel(activeSnapshot: TabSnapshot?, forceProcessRefresh: Bool) {
        guard resolvedColumnsLayout.showsDetails else { return }

        guard let activeSnapshot, detailsPanelView.selectedTab == .info else {
            processTree.cancel()
            detailsPanelView.update(snapshot: activeSnapshot, processTree: [])
            return
        }

        let processes: [ProcessDescriptor]
        if detailsPanelView.isTechnicalDetailsExpanded,
           let session = tabStore.activeTerminalSession,
           session.id == activeSnapshot.id
        {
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
            processes = []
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
        TerminalLinkOpener.open(url)
    }

    public func session(_: TerminalSession, didEmitNotification payload: AgentNotificationPayload) {
        notificationCenter.deliver(payload)
    }

    public func sessionDidClearMainNotification(_ session: TerminalSession) {
        notificationCenter.clearMainTabNotification(forTabID: session.id)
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
        onOpenSettings?(section)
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
            defaultAgent: settings.values.resolvedDefaultAgent,
            accessibility: themeManager.accessibilityDisplayOptions
        )
        syncDockBadge()
    }

    private func makeQuickSwitcherPanel() -> QuickSwitcherPanel {
        let palette = QuickSwitcherPanel(theme: themeManager.activeTheme)
        palette.onSelectAction = { [weak self] action in
            self?.executeQuickSwitcherAction(action)
        }
        palette.onDismiss = { [weak self] in
            self?.syncWindowAttention()
            self?.stageView.focusActiveTerminal()
        }
        return palette
    }

    public func executeQuickSwitcherAction(_ action: QuickSwitcherAction) {
        switch action {
        case let .selectTab(tabID):
            navigateToTarget(tabID: tabID, subagentID: nil, exitInboxIfFiltered: true, focusTerminal: true)

        case let .selectSubagent(tabID, subagentID):
            navigateToTarget(tabID: tabID, subagentID: subagentID, exitInboxIfFiltered: true, focusTerminal: true)

        case let .launchTab(profile):
            createAndRevealTab(profile: profile)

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
        _ = perform(command.selector, with: nil)
    }

    @objc public func openGeneralSettings(_: Any?) {
        openSettings(section: nil)
    }

    @objc public func openAppearanceSettings(_: Any?) {
        openSettings(section: .appearance)
    }

    @objc public func createGroupForActiveTab(_: Any?) {
        performOnActiveTab { .createGroup(tabID: $0) }
    }

    @objc public func removeActiveTabFromGroup(_: Any?) {
        performOnActiveTab { .removeTabFromGroup($0) }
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

    /// Ghostty-aligned `⌘⇧,` Reload Configuration (hot-reloads Ghostty config and Mewty settings in one pass).
    @objc public func reloadConfiguration(_: Any?) {
        settings.reloadFromDisk()
        runtime.reloadUserConfiguration(settings: settings.values, theme: themeManager.activeTheme)
        updatePanels()
        layOutTerminal()
        renderState(scope: .tabMetadata(tabID: nil))
    }

    @objc public func closeCurrentWindow(_: Any?) {
        window?.performClose(nil)
    }

    @objc public func toggleWindowFullScreen(_: Any?) {
        window?.toggleFullScreen(nil)
    }

    @objc public func newTab(_: Any?) {
        createAndRevealTab(profile: .shell())
    }

    @objc public func newDefaultAgentTab(_: Any?) {
        let agent = settings.values.resolvedDefaultAgent
        createAndRevealTab(profile: .agent(agent))
    }

    @objc public func newAgentTabFromMenuItem(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String,
              let kind = AgentKind(rawValue: raw),
              kind != .shell
        else { return }
        createAndRevealTab(profile: .agent(kind))
    }

    @objc public func closeActiveTab(_: Any?) {
        guard let active = tabStore.activeSession else { return }
        requestCloseTab(id: active.id)
    }

    public func requestCloseTab(id targetID: UUID) {
        guard settings.values.confirmBeforeClosingActiveTabs,
              let blocking = tabStore.sessions.first(where: { $0.id == targetID }),
              tabStore.shouldConfirmClosing(session: blocking, ignoreIdleAgents: settings.values.ignoreIdleAgentsOnClose)
        else {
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
    /// any open tab has an active command or agent session.
    public func confirmApplicationTermination() -> Bool {
        let blocking = sessionsToConfirmClosing
        guard !blocking.isEmpty else { return true }
        if closeConfirmation.answer == nil {
            window?.makeKeyAndOrderFront(nil)
        }
        return closeConfirmation.confirms(closing: .app, with: blocking, theme: themeManager.activeTheme)
    }

    @objc(selectNextSessionTab:) public func selectNextTab(_: Any?) {
        guard let targetID = tabStore.nextTabID() else { return }
        navigateToTarget(tabID: targetID, subagentID: nil, exitInboxIfFiltered: true, focusTerminal: false)
    }

    @objc(selectPreviousSessionTab:) public func selectPreviousTab(_: Any?) {
        guard let targetID = tabStore.previousTabID() else { return }
        navigateToTarget(tabID: targetID, subagentID: nil, exitInboxIfFiltered: true, focusTerminal: false)
    }

    @objc public func selectTabByMenuItem(_ sender: NSMenuItem) {
        selectTabShortcut(slot: sender.tag)
    }

    public func selectTabShortcut(slot: Int) {
        guard let targetID = tabStore.tabID(forShortcutSlot: slot) else { return }
        navigateToTarget(tabID: targetID, subagentID: nil, exitInboxIfFiltered: true, focusTerminal: false)
    }

    @objc public func selectNextWaitingTab(_: Any?) {
        guard let target = tabStore.nextAttentionTarget() else { return }
        navigateToTarget(
            tabID: target.tabID,
            subagentID: target.subagentID,
            exitInboxIfFiltered: true,
            focusTerminal: true
        )
    }

    @objc public func toggleInbox(_: Any?) {
        if resolvedColumnsLayout.showsSidebar {
            railView.toggleInboxMode()
        } else {
            railView.setInboxMode(true)
            toggleSidebar(nil)
        }
    }

    @objc public func toggleSubagentTree(_: Any?) {
        tabStore.toggleActiveSubagentTree()
    }

    // `NSWindow` has methods named `toggleSidebar:`, `selectNextTab:` and `selectPreviousTab:`, which the menu
    // would reach before this controller.
    @objc(toggleTabRail:) public func toggleSidebar(_: Any?) {
        isSidebarCollapsed = resolvedColumnsLayout.showsSidebar
        openedPanel = isSidebarCollapsed ? nil : (.sidebar, currentAvailableWidth)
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
        setDetailsPanelVisible(!resolvedColumnsLayout.showsDetails)
    }

    @objc public func showDetailsInfo(_: Any?) {
        detailsPanelView.selectTab(.info)
        if !resolvedColumnsLayout.showsDetails {
            setDetailsPanelVisible(true)
        }
    }

    @objc public func showDetailsPrompts(_: Any?) {
        detailsPanelView.selectTab(.prompts)
        if !resolvedColumnsLayout.showsDetails {
            setDetailsPanelVisible(true)
        }
    }

    private func setDetailsPanelVisible(_ visible: Bool) {
        isDetailsPanelVisible = visible
        openedPanel = visible ? (.details, currentAvailableWidth) : nil
        updatePanels()

        window?.contentView?.layoutSubtreeIfNeeded()
        if resolvedColumnsLayout.showsDetails {
            detailsPanelView.syncHoverStateFromCursor()
        }
        tabStore.activeTerminalSession?.terminalView.fitToSize()
    }

    // MARK: - NSWindowDelegate

    public func windowDidResize(_: Notification) {
        if updatePanels() {
            layOutTerminal()
        }
    }

    public func windowDidBecomeKey(_: Notification) {
        syncWindowChromeMetrics()
        stageView.setWindowOccluded(false)
        syncWindowAttention()
    }

    public func windowDidResignKey(_: Notification) {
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
        syncWindowAttention()
        if !isVisible {
            quickSwitcherPanel?.dismiss(restoreParentFocus: false)
        }
    }

    public func windowDidMiniaturize(_: Notification) {
        quickSwitcherPanel?.dismiss(restoreParentFocus: false)
        stageView.setWindowOccluded(true)
        syncDockBadge()
    }

    public func windowDidDeminiaturize(_: Notification) {
        stageView.setWindowOccluded(false)
        syncWindowAttention()
        if updatePanels() {
            layOutTerminal()
        }
        detailsPanelView.syncPendingUpdatesIfVisible()
        if resolvedColumnsLayout.showsDetails {
            refreshDetailsPanel(
                activeSnapshot: tabStore.activeSnapshot,
                forceProcessRefresh: detailsPanelView.isTechnicalDetailsExpanded
            )
        }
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
        quickSwitcherPanel?.dismiss(restoreParentFocus: false)
        quickSwitcherPanel = nil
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
