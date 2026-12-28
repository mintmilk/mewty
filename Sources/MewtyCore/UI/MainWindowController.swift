import AppKit
import Foundation

/// Primary Otty-style borderless-titlebar AppKit window controller hosting:
/// - Native Apple `.unifiedCompact` traffic lights aligned across all three columns
/// - Left collapsible conversation rail (`TabRailView`, hover `+` / Inbox / Hide)
/// - Center pure-AppKit `TerminalStageView` with integrated `StageHeaderView` (active tab/agent
///   title + sidebar toggle buttons) and flush/glass/`Floating Card` viewport support
/// - Right hover-toggleable `DetailsPanelView` (`Info` + `Prompts` quick-jump, `⌘⇧R`)
/// - Unified Otty-style `SettingsWindowController` (`⌘,`, including `Appearance → Themes`)
@MainActor
public final class MainWindowController: NSWindowController, NSWindowDelegate {
    public let tabStore: TabStore
    public let themeManager: ThemeManager
    public let settings: MewtySettings

    private let runtime: GhosttyRuntime
    private let rootView = NSView()
    private let windowBackdropView = NSVisualEffectView()
    public let railView: TabRailView
    private let leftDividerView = NSView()
    public let stageView: TerminalStageView
    private let rightDividerView = NSView()
    public let detailsPanelView: DetailsPanelView
    private var settingsWindowController: SettingsWindowController?
    private var quickSwitcherPanel: QuickSwitcherPanel?
    private nonisolated(unsafe) var localKeyMonitor: Any?

    private var railWidthConstraint: NSLayoutConstraint?
    private var leftDividerWidthConstraint: NSLayoutConstraint?
    private var rightDividerWidthConstraint: NSLayoutConstraint?
    private var detailsWidthConstraint: NSLayoutConstraint?
    private var isSidebarCollapsed = false
    private var isDetailsPanelVisible = false
    private var bypassNextWindowCloseConfirmation = false

    public init(
        tabStore: TabStore = TabStore(),
        runtime: GhosttyRuntime = .shared,
        themeManager: ThemeManager = .shared,
        settings: MewtySettings = .shared
    ) {
        self.tabStore = tabStore
        self.runtime = runtime
        self.themeManager = themeManager
        self.settings = settings

        let initialTheme = themeManager.activeTheme
        self.railView = TabRailView(theme: initialTheme)
        self.stageView = TerminalStageView(theme: initialTheme)
        self.detailsPanelView = DetailsPanelView(theme: initialTheme)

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

        setupContentHierarchy(in: window)
        syncWindowChromeMetrics()
        bindStore()
        applyInitialPanelVisibility()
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
        installWindowKeyboardMonitor()

        window.center()
        tabStore.createTab(profile: .shell())
    }

    @available(*, unavailable)
    public required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    deinit {
        if let monitor = localKeyMonitor {
            NSEvent.removeMonitor(monitor)
        }
        NotificationCenter.default.removeObserver(self)
    }

    /// Exposes the Command Palette visibility for tests.
    public var isCommandPaletteVisibleForTesting: Bool {
        quickSwitcherPanel?.isVisible ?? false
    }

    /// Installs a lightweight window-scoped key monitor for Ghostty shortcuts that AppKit's
    /// NSMenu does not route reliably (`⌃⇥` next_tab, `⌃⇧⇥` previous_tab, and `⌘⇧P` toggle
    /// while the floating Command Palette itself is key).
    private func installWindowKeyboardMonitor() {
        localKeyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self else { return event }
            let mods = event.modifierFlags.intersection(.deviceIndependentFlagsMask)

            // `⌘⇧P` toggles Command Palette closed when the palette itself is focused.
            if mods == [.command, .shift],
               event.charactersIgnoringModifiers?.lowercased() == "p",
               self.quickSwitcherPanel?.isVisible == true
            {
                self.quickSwitcherPanel?.dismiss()
                return nil
            }

            // `⌃⇥` / `⌃⇧⇥` (Ghostty default next_tab / previous_tab) when this window is key.
            guard event.window === self.window, event.keyCode == 48 else {
                return event
            }
            if mods == .control {
                self.tabStore.selectNextTab()
                return nil
            }
            if mods == [.control, .shift] {
                self.tabStore.selectPreviousTab()
                return nil
            }
            return event
        }
    }

    @objc private func handleApplicationDidResignActive(_: Notification) {
        quickSwitcherPanel?.dismiss()
        tabStore.activeTerminalSession?.clearAutocompleteUI()
    }

    /// Reads exact live traffic-light geometry from the OS titlebar and applies it identically
    /// to the left rail, center stage header, and right details panel (0.0pt vertical offset).
    public func syncWindowChromeMetrics() {
        guard let window else { return }
        let layout = WindowChromeMetrics.measure(in: window)
        railView.applyChromeLayout(layout)
        stageView.applyChromeLayout(layout)
        detailsPanelView.applyChromeLayout(layout)
    }

    @objc private func handleThemeDidChange(_: Notification) {
        applyTheme(themeManager.activeTheme, syncGhostty: true)
    }

    @objc private func handleSettingsDidChange(_: Notification) {
        let values = settings.values
        runtime.applySettings(values)
        tabStore.syncSleepPrevention()

        if !isSidebarCollapsed {
            railWidthConstraint?.constant = CGFloat(values.sidebarWidth)
        }
        if isDetailsPanelVisible {
            detailsWidthConstraint?.constant = CGFloat(values.detailsPanelWidth)
        }

        // Opacity override may change window translucency mode.
        applyTheme(themeManager.activeTheme, syncGhostty: false)
        renderState()
    }

    private func setupContentHierarchy(in window: NSWindow) {
        rootView.wantsLayer = true

        windowBackdropView.blendingMode = .behindWindow
        windowBackdropView.state = .followsWindowActiveState
        windowBackdropView.isHidden = true
        windowBackdropView.translatesAutoresizingMaskIntoConstraints = false

        railView.translatesAutoresizingMaskIntoConstraints = false

        leftDividerView.wantsLayer = true
        leftDividerView.translatesAutoresizingMaskIntoConstraints = false

        stageView.translatesAutoresizingMaskIntoConstraints = false

        rightDividerView.wantsLayer = true
        rightDividerView.isHidden = true
        rightDividerView.translatesAutoresizingMaskIntoConstraints = false

        detailsPanelView.isHidden = true
        detailsPanelView.translatesAutoresizingMaskIntoConstraints = false

        rootView.addSubview(windowBackdropView)
        rootView.addSubview(railView)
        rootView.addSubview(leftDividerView)
        rootView.addSubview(stageView)
        rootView.addSubview(rightDividerView)
        rootView.addSubview(detailsPanelView)

        let railWidth = railView.widthAnchor.constraint(equalToConstant: CGFloat(settings.values.sidebarWidth))
        let leftDivWidth = leftDividerView.widthAnchor.constraint(equalToConstant: 1)
        let rightDivWidth = rightDividerView.widthAnchor.constraint(equalToConstant: 0)
        let detailsWidth = detailsPanelView.widthAnchor.constraint(equalToConstant: 0)

        railWidthConstraint = railWidth
        leftDividerWidthConstraint = leftDivWidth
        rightDividerWidthConstraint = rightDivWidth
        detailsWidthConstraint = detailsWidth

        NSLayoutConstraint.activate([
            windowBackdropView.topAnchor.constraint(equalTo: rootView.topAnchor),
            windowBackdropView.leadingAnchor.constraint(equalTo: rootView.leadingAnchor),
            windowBackdropView.trailingAnchor.constraint(equalTo: rootView.trailingAnchor),
            windowBackdropView.bottomAnchor.constraint(equalTo: rootView.bottomAnchor),

            railView.topAnchor.constraint(equalTo: rootView.topAnchor),
            railView.leadingAnchor.constraint(equalTo: rootView.leadingAnchor),
            railView.bottomAnchor.constraint(equalTo: rootView.bottomAnchor),
            railWidth,

            leftDividerView.topAnchor.constraint(equalTo: rootView.topAnchor),
            leftDividerView.leadingAnchor.constraint(equalTo: railView.trailingAnchor),
            leftDividerView.bottomAnchor.constraint(equalTo: rootView.bottomAnchor),
            leftDivWidth,

            stageView.topAnchor.constraint(equalTo: rootView.topAnchor),
            stageView.leadingAnchor.constraint(equalTo: leftDividerView.trailingAnchor),
            stageView.trailingAnchor.constraint(equalTo: rightDividerView.leadingAnchor),
            stageView.bottomAnchor.constraint(equalTo: rootView.bottomAnchor),

            rightDividerView.topAnchor.constraint(equalTo: rootView.topAnchor),
            rightDividerView.trailingAnchor.constraint(equalTo: detailsPanelView.leadingAnchor),
            rightDividerView.bottomAnchor.constraint(equalTo: rootView.bottomAnchor),
            rightDivWidth,

            detailsPanelView.topAnchor.constraint(equalTo: rootView.topAnchor),
            detailsPanelView.trailingAnchor.constraint(equalTo: rootView.trailingAnchor),
            detailsPanelView.bottomAnchor.constraint(equalTo: rootView.bottomAnchor),
            detailsWidth,
        ])

        window.contentView = rootView
    }

    private func applyInitialPanelVisibility() {
        let v = settings.values
        if !v.showSidebarOnLaunch {
            isSidebarCollapsed = true
            railView.isHidden = true
            railWidthConstraint?.constant = 0
        }
        if v.showDetailsPanelOnLaunch {
            isDetailsPanelVisible = true
            detailsPanelView.isHidden = false
            detailsWidthConstraint?.constant = CGFloat(v.detailsPanelWidth)
        }
        stageView.setSidebarStates(leftCollapsed: isSidebarCollapsed, detailsVisible: isDetailsPanelVisible)
    }

    private func bindStore() {
        railView.onSelectTab = { [weak self] id in
            self?.tabStore.selectTab(id: id)
        }
        railView.onCreateTab = { [weak self] profile in
            self?.tabStore.createTab(profile: profile)
        }
        railView.onHideSidebar = { [weak self] in
            self?.toggleSidebar(nil)
        }
        railView.onToggleSubagentTree = { [weak self] id in
            self?.tabStore.toggleSubagentTree(for: id)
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
        detailsPanelView.onNewTabInDirectory = { [weak self] directory in
            self?.tabStore.createTab(profile: .shell(workingDirectory: directory))
        }
        detailsPanelView.onJumpToPrompt = { [weak self] tabID, promptID in
            self?.tabStore.jumpToPrompt(tabID: tabID, promptID: promptID)
        }
        detailsPanelView.onSelectTabChanged = { [weak self] _ in
            self?.refreshDetailsPanel()
        }
        detailsPanelView.onOpenThemePicker = { [weak self] in
            self?.openSettings(section: .appearance)
        }

        tabStore.onChange = { [weak self] in
            self?.renderState()
        }

        tabStore.onLastTabClosed = { [weak self] in
            self?.window?.close()
        }
    }

    // MARK: - Live Otty Theme Application

    public func applyTheme(_ theme: MewtyTheme, syncGhostty: Bool = true) {
        if syncGhostty {
            runtime.applyTheme(theme)
        }

        let opacityPercent = settings.values.backgroundOpacityPercent
        let needsTranslucency = theme.usesAnyTranslucency || opacityPercent < 100

        if let window {
            window.appearance = NSAppearance(named: theme.isDark ? .darkAqua : .aqua)
            if needsTranslucency {
                window.isOpaque = false
                window.backgroundColor = .clear
            } else {
                window.isOpaque = true
                window.backgroundColor = theme.windowBackground.nsColor
            }
        }

        if let winMaterial = theme.windowMaterial.windowVisualEffectMaterial {
            windowBackdropView.material = winMaterial
            windowBackdropView.isHidden = false
            rootView.layer?.backgroundColor = NSColor.clear.cgColor
        } else if opacityPercent < 100 {
            // Enable genuine macOS behind-window frosted glass when Background Opacity < 100%
            // on opaque themes so Ghostty's translucent Metal surface blends cleanly.
            windowBackdropView.material = .underWindowBackground
            windowBackdropView.isHidden = false
            rootView.layer?.backgroundColor = NSColor.clear.cgColor
        } else {
            windowBackdropView.isHidden = true
            rootView.layer?.backgroundColor = needsTranslucency
                ? NSColor.clear.cgColor
                : theme.windowBackground.cgColor
        }

        updateDividerVisibility(for: theme)

        railView.applyTheme(theme, opacityPercent: opacityPercent)
        stageView.applyTheme(theme, opacityPercent: opacityPercent)
        detailsPanelView.applyTheme(theme, opacityPercent: opacityPercent)
        quickSwitcherPanel?.applyTheme(theme)

        window?.contentView?.layoutSubtreeIfNeeded()
        tabStore.activeTerminalSession?.terminalView.fitToSize()
    }

    private func updateDividerVisibility(for theme: MewtyTheme) {
        let showLeftDivider = !isSidebarCollapsed && theme.sidebarDividerColor != nil
        leftDividerView.isHidden = !showLeftDivider
        leftDividerWidthConstraint?.constant = showLeftDivider ? 1 : 0
        if let color = theme.sidebarDividerColor {
            leftDividerView.layer?.backgroundColor = color.cgColor
        }

        let showRightDivider = isDetailsPanelVisible && theme.detailsDividerColor != nil
        rightDividerView.isHidden = !showRightDivider
        rightDividerWidthConstraint?.constant = showRightDivider ? 1 : 0
        if let color = theme.detailsDividerColor {
            rightDividerView.layer?.backgroundColor = color.cgColor
        }
    }

    private func renderState() {
        let snapshots = tabStore.snapshots
        let activeSnapshot = snapshots.first(where: \.isActive)
        railView.update(snapshots: snapshots)
        stageView.updateHeader(snapshot: activeSnapshot)
        stageView.sync(sessions: tabStore.terminalSessions, activeID: tabStore.activeTabID)

        if let active = tabStore.activeSession {
            window?.title = active.displayTitle
        }

        if isDetailsPanelVisible {
            refreshDetailsPanel()
        }
    }

    private func refreshDetailsPanel() {
        let activeSnapshot = tabStore.snapshots.first(where: \.isActive)
        let processes: [ProcessDescriptor] = (detailsPanelView.selectedTab == .info)
            ? (tabStore.activeSession?.currentProcessTree() ?? [])
            : []
        detailsPanelView.update(snapshot: activeSnapshot, processes: processes)
    }

    // MARK: - Window Actions (Menu & Keyboard Targets)

    public func openSettings(section: SettingsSection? = nil) {
        if settingsWindowController == nil {
            settingsWindowController = SettingsWindowController(
                tabStore: tabStore,
                themeManager: themeManager,
                settings: settings
            )
        }
        settingsWindowController?.present(section: section, relativeTo: window)
    }

    @objc public func showSettings(_: Any?) {
        openSettings(section: nil)
    }

    @objc public func showAppearanceSettings(_: Any?) {
        openSettings(section: .appearance)
    }

    /// Toggles the Ghostty-aligned Command Palette & Quick Switcher (`⌘⇧P`).
    @objc public func toggleCommandPalette(_: Any?) {
        guard let window else { return }
        if let existing = quickSwitcherPanel, existing.isVisible {
            existing.dismiss()
            return
        }
        let palette = quickSwitcherPanel ?? makeQuickSwitcherPanel()
        quickSwitcherPanel = palette
        tabStore.activeTerminalSession?.clearAutocompleteUI()
        palette.present(
            snapshots: tabStore.snapshots,
            defaultAgent: settings.values.resolvedDefaultAgent,
            theme: themeManager.activeTheme,
            in: window
        )
    }

    private func makeQuickSwitcherPanel() -> QuickSwitcherPanel {
        let palette = QuickSwitcherPanel(theme: themeManager.activeTheme)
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

        case let .selectSubagent(tabID, _):
            if let session = tabStore.sessions.first(where: { $0.id == tabID }),
               !session.isSubagentTreeExpanded
            {
                tabStore.toggleSubagentTree(for: tabID)
            }
            tabStore.selectTab(id: tabID)
            stageView.focusActiveTerminal()

        case let .launchTab(profile):
            tabStore.createTab(profile: profile)
            stageView.focusActiveTerminal()

        case let .runCommand(command):
            switch command {
            case .nextWaitingTab:
                selectNextWaitingTab(nil)
            case .toggleSubagentTree:
                toggleSubagentTree(nil)
            case .toggleSidebar:
                toggleSidebar(nil)
            case .toggleInbox:
                toggleInbox(nil)
            case .toggleDetailsPanel:
                toggleDetailsPanel(nil)
            case .clearScreen:
                clearScreen(nil)
            case .reloadConfig:
                reloadConfiguration(nil)
            case .openSettings:
                openSettings(section: nil)
            case .openThemes:
                openSettings(section: .appearance)
            case .increaseFontSize:
                increaseFontSize(nil)
            case .decreaseFontSize:
                decreaseFontSize(nil)
            case .resetFontSize:
                resetFontSize(nil)
            case .toggleFullScreen:
                toggleWindowFullScreen(nil)
            case .closeActiveTab:
                closeActiveTab(nil)
            }
        }
    }

    /// Ghostty-aligned `⌘K` Clear Screen action (when invoked via menu or Command Palette).
    @objc public func clearScreen(_: Any?) {
        _ = tabStore.activeTerminalSession?.terminalView.performBindingAction("clear_screen")
    }

    /// Ghostty-aligned `⌘+` font zoom action.
    @objc public func increaseFontSize(_: Any?) {
        _ = tabStore.activeTerminalSession?.terminalView.performBindingAction("increase_font_size:1")
    }

    /// Ghostty-aligned `⌘-` font zoom action.
    @objc public func decreaseFontSize(_: Any?) {
        _ = tabStore.activeTerminalSession?.terminalView.performBindingAction("decrease_font_size:1")
    }

    /// Ghostty-aligned `⌘0` reset font size action.
    @objc public func resetFontSize(_: Any?) {
        _ = tabStore.activeTerminalSession?.terminalView.performBindingAction("reset_font_size")
    }

    /// Ghostty-aligned `⌘⇧,` Reload Configuration (hot-reloads Ghostty config, Mewty settings & themes).
    @objc public func reloadConfiguration(_: Any?) {
        settings.reloadFromDisk()
        themeManager.reloadThemes()
        _ = runtime.reloadUserConfiguration()
        runtime.applySettings(settings.values)
        applyTheme(themeManager.activeTheme, syncGhostty: true)
        renderState()
    }

    /// Ghostty-aligned `⌘⇧W` Close Window.
    @objc public func closeCurrentWindow(_: Any?) {
        window?.performClose(nil)
    }

    /// Ghostty-aligned `⌘⌃F` Toggle Full Screen.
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

    @objc public func newClaudeTab(_: Any?) {
        tabStore.createTab(profile: .agent(.claude))
    }

    @objc public func newCodexTab(_: Any?) {
        tabStore.createTab(profile: .agent(.codex))
    }

    @objc public func newPiTab(_: Any?) {
        tabStore.createTab(profile: .agent(.pi))
    }

    @objc public func newAgyTab(_: Any?) {
        tabStore.createTab(profile: .agent(.agy))
    }

    @objc public func closeActiveTab(_: Any?) {
        guard let active = tabStore.activeSession else { return }
        let v = settings.values
        if v.confirmBeforeClosingActiveTabs,
           tabStore.shouldConfirmClosing(session: active, ignoreIdleAgents: v.ignoreIdleAgentsOnClose)
        {
            let alert = NSAlert()
            alert.messageText = "Close Active Tab?"
            alert.informativeText = "\"\(active.displayTitle)\" still has a running command or coding agent."
            alert.alertStyle = .warning
            alert.addButton(withTitle: "Close Tab")
            alert.addButton(withTitle: "Cancel")
            guard alert.runModal() == .alertFirstButtonReturn else { return }

            if tabStore.sessions.count == 1 {
                bypassNextWindowCloseConfirmation = true
            }
        }
        tabStore.closeActiveTab()
    }

    @objc public func selectNextTab(_: Any?) {
        tabStore.selectNextTab()
    }

    @objc public func selectPreviousTab(_: Any?) {
        tabStore.selectPreviousTab()
    }

    @objc public func selectTabByMenuItem(_ sender: NSMenuItem) {
        tabStore.selectTabShortcut(slot: sender.tag)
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
        railView.isHidden = isSidebarCollapsed
        railWidthConstraint?.constant = isSidebarCollapsed ? 0 : CGFloat(settings.values.sidebarWidth)
        stageView.setSidebarStates(leftCollapsed: isSidebarCollapsed, detailsVisible: isDetailsPanelVisible)
        updateDividerVisibility(for: themeManager.activeTheme)
        window?.contentView?.layoutSubtreeIfNeeded()
        tabStore.activeTerminalSession?.terminalView.fitToSize()
    }

    @objc public func toggleDetailsPanel(_: Any?) {
        setDetailsPanelVisible(!isDetailsPanelVisible)
    }

    @objc public func showDetailsInfo(_: Any?) {
        detailsPanelView.selectTab(.info)
        setDetailsPanelVisible(true)
    }

    @objc public func showDetailsPrompts(_: Any?) {
        detailsPanelView.selectTab(.prompts)
        setDetailsPanelVisible(true)
    }

    private func setDetailsPanelVisible(_ visible: Bool) {
        isDetailsPanelVisible = visible
        detailsPanelView.isHidden = !visible
        detailsWidthConstraint?.constant = visible ? CGFloat(settings.values.detailsPanelWidth) : 0
        stageView.setSidebarStates(leftCollapsed: isSidebarCollapsed, detailsVisible: visible)
        updateDividerVisibility(for: themeManager.activeTheme)
        if visible {
            refreshDetailsPanel()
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
    }

    public func windowDidChangeOcclusionState(_: Notification) {
        guard let window else { return }
        let isVisible = window.occlusionState.contains(.visible) && !window.isMiniaturized
        stageView.setWindowOccluded(!isVisible)
        if !isVisible {
            quickSwitcherPanel?.dismiss()
            tabStore.activeTerminalSession?.clearAutocompleteUI()
        }
    }

    public func windowDidMiniaturize(_: Notification) {
        quickSwitcherPanel?.dismiss()
        tabStore.activeTerminalSession?.clearAutocompleteUI()
        stageView.setWindowOccluded(true)
    }

    public func windowDidDeminiaturize(_: Notification) {
        stageView.setWindowOccluded(false)
    }

    public func windowShouldClose(_: NSWindow) -> Bool {
        if bypassNextWindowCloseConfirmation {
            bypassNextWindowCloseConfirmation = false
            return true
        }
        let v = settings.values
        guard v.confirmBeforeClosingActiveTabs,
              tabStore.hasActiveRunningSessions(ignoreIdleAgents: v.ignoreIdleAgentsOnClose)
        else {
            return true
        }

        let alert = NSAlert()
        alert.messageText = "Close Active Terminal Window?"
        alert.informativeText = "One or more tabs still have a running command or coding agent."
        alert.alertStyle = .warning
        alert.addButton(withTitle: "Close Window")
        alert.addButton(withTitle: "Cancel")
        return alert.runModal() == .alertFirstButtonReturn
    }

    public func windowWillClose(_: Notification) {
        if let monitor = localKeyMonitor {
            NSEvent.removeMonitor(monitor)
            localKeyMonitor = nil
        }
        quickSwitcherPanel?.dismiss()
        quickSwitcherPanel = nil
        settingsWindowController?.close()
        settingsWindowController = nil
        tabStore.onChange = nil
        tabStore.onLastTabClosed = nil
        tabStore.terminateAll()
    }
}
