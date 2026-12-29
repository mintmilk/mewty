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
    private struct ProcessTreeCacheKey: Equatable {
        let tabID: UUID
        let foregroundPID: pid_t?
        let trackedAgentPID: pid_t?
    }

    private static let processTreeRefreshThrottle: Duration = .seconds(1)
    private static let maxClipboardPreviewCharacters = 4096

    public let tabStore: TabStore
    public let themeManager: ThemeManager
    public let settings: MewtySettings
    private let notificationCenter: AgentNotificationCenter

    /// Invoked in `windowWillClose` so the application delegate can clear stale window references.
    public var onWindowDidClose: (() -> Void)?

    private let runtime: GhosttyRuntime
    private let rootView = NSView()
    public let railView: TabRailView
    private let leftDividerView = NSView()
    public let stageView: TerminalStageView
    private let rightDividerView = NSView()
    public let detailsPanelView: DetailsPanelView
    private var settingsWindowController: SettingsWindowController?
    private var quickSwitcherPanel: QuickSwitcherPanel?

    private nonisolated(unsafe) var localKeyMonitor: Any?
    private nonisolated(unsafe) var processTreeTask: Task<Void, Never>?
    private var processTreeGeneration: UInt64 = 0
    private var cachedProcessTree: [ProcessDescriptor] = []
    private var lastProcessTreeKey: ProcessTreeCacheKey?
    private var lastProcessTreeFetchAt: ContinuousClock.Instant?

    private var lastAppliedTheme: MewtyTheme
    private var lastAppliedSettings: MewtySettingsValues
    private var lastAppliedDisplayPreferences: ChromeDisplayPreferences
    private var detailsNeedsThemeSync = false
    private var isReloadingConfiguration = false

    private var railWidthConstraint: NSLayoutConstraint?
    private var leftDividerWidthConstraint: NSLayoutConstraint?
    private var rightDividerWidthConstraint: NSLayoutConstraint?
    private var detailsWidthConstraint: NSLayoutConstraint?
    private var isSidebarCollapsed = false
    private var isDetailsPanelVisible = false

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
        self.lastAppliedDisplayPreferences = initialDisplayPrefs

        self.railView = TabRailView(theme: initialTheme, displayPreferences: initialDisplayPrefs)
        self.stageView = TerminalStageView(theme: initialTheme, displayPreferences: initialDisplayPrefs)
        self.detailsPanelView = DetailsPanelView(
            theme: initialTheme,
            settings: settings,
            displayPreferences: initialDisplayPrefs
        )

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

        setupContentHierarchy(in: window)
        syncWindowChromeMetrics()
        bindStore()
        applyInitialPanelVisibility()
        applyTheme(initialTheme, syncGhostty: false, performLayout: true)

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
        processTreeTask?.cancel()
        if let monitor = localKeyMonitor {
            NSEvent.removeMonitor(monitor)
        }
        NotificationCenter.default.removeObserver(self)
    }

    public var quickSwitcher: QuickSwitcherPanel? {
        quickSwitcherPanel
    }

    public var isCommandPaletteVisibleForTesting: Bool {
        quickSwitcherPanel?.isVisible ?? false
    }

    /// Optional deterministic test hook replacing modal close-confirmation alerts without blocking.
    var closeConfirmationHandlerForTesting: ((_ title: String, _ message: String, _ confirmButtonTitle: String) -> Bool)?

    /// Optional deterministic test hook capturing clipboard writes without mutating the host pasteboard.
    var copyToPasteboardForTesting: ((String) -> Void)?

    /// Installs a lightweight window-scoped key monitor for Ghostty shortcuts that AppKit's
    /// NSMenu does not route reliably (`⌃⇥` next_tab, `⌃⇧⇥` previous_tab, and `⌘⇧P` toggle
    /// while the floating Command Palette itself is key).
    private func installWindowKeyboardMonitor() {
        localKeyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self else { return event }
            let mods = event.modifierFlags.intersection(.deviceIndependentFlagsMask)

            // `⌘⇧P` toggles Command Palette closed when the palette itself is focused
            // (matches physical `p` keyCode 35 as fallback for non-Latin keyboard layouts).
            if mods == [.command, .shift],
               (event.charactersIgnoringModifiers?.lowercased() == "p" || event.keyCode == 35),
               self.quickSwitcherPanel?.isVisible == true
            {
                self.quickSwitcherPanel?.dismiss(restoreParentFocus: true)
                return nil
            }

            // `⌃⇥` / `⌃⇧⇥` (Ghostty default next_tab / previous_tab) when this window is key.
            guard event.window === self.window, event.keyCode == KeyCode.tab else {
                return event
            }
            if mods == .control {
                self.window?.commitActiveTextEditor()
                self.tabStore.selectNextTab()
                return nil
            }
            if mods == [.control, .shift] {
                self.window?.commitActiveTextEditor()
                self.tabStore.selectPreviousTab()
                return nil
            }
            return event
        }
    }

    private func teardownWindowKeyboardMonitor() {
        if let monitor = localKeyMonitor {
            NSEvent.removeMonitor(monitor)
            localKeyMonitor = nil
        }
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
        guard !isReloadingConfiguration else { return }
        let nextTheme = themeManager.activeTheme
        guard notification.mewtyActiveThemeDidChange || nextTheme != lastAppliedTheme else {
            return
        }
        applyTheme(nextTheme, syncGhostty: true, performLayout: true)
    }

    @objc private func handleSettingsDidChange(_: Notification) {
        guard !isReloadingConfiguration else { return }
        let values = settings.values
        let previous = lastAppliedSettings
        guard values != previous else { return }
        lastAppliedSettings = values

        if values.matchesExcludingThemePreferences(previous) {
            return
        }

        runtime.applySettings(values)
        syncDockBadge()

        var needsLayout = false

        if !isSidebarCollapsed, values.sidebarWidth != previous.sidebarWidth {
            railWidthConstraint?.constant = CGFloat(values.sidebarWidth)
            needsLayout = true
        }
        if isDetailsPanelVisible, values.detailsPanelWidth != previous.detailsPanelWidth {
            detailsWidthConstraint?.constant = CGFloat(values.detailsPanelWidth)
            needsLayout = true
        }

        let nextDisplayPrefs = ChromeDisplayPreferences(from: values)
        let displayPrefsChanged = nextDisplayPrefs != lastAppliedDisplayPreferences
        lastAppliedDisplayPreferences = nextDisplayPrefs

        if displayPrefsChanged {
            railView.applyDisplayPreferences(nextDisplayPrefs)
            stageView.applyDisplayPreferences(nextDisplayPrefs)
            detailsPanelView.applyDisplayPreferences(nextDisplayPrefs)
            quickSwitcherPanel?.applyDisplayPreferences(nextDisplayPrefs)
        }

        if values.allowProgramsToSetTitle != previous.allowProgramsToSetTitle {
            renderState(scope: .tabMetadata)
        } else if isDetailsPanelVisible && displayPrefsChanged {
            refreshDetailsPanel(
                activeSnapshot: tabStore.activeSnapshot,
                forceProcessRefresh: false
            )
        }

        if needsLayout {
            window?.contentView?.layoutSubtreeIfNeeded()
            tabStore.activeTerminalSession?.terminalView.fitToSize()
        }
    }

    private func setupContentHierarchy(in window: NSWindow) {
        rootView.wantsLayer = true

        railView.translatesAutoresizingMaskIntoConstraints = false

        leftDividerView.wantsLayer = true
        leftDividerView.translatesAutoresizingMaskIntoConstraints = false

        stageView.translatesAutoresizingMaskIntoConstraints = false

        rightDividerView.wantsLayer = true
        rightDividerView.isHidden = true
        rightDividerView.translatesAutoresizingMaskIntoConstraints = false

        detailsPanelView.isHidden = true
        detailsPanelView.translatesAutoresizingMaskIntoConstraints = false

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
            detailsWidthConstraint?.constant = CGFloat(v.detailsPanelWidth)
        }
        detailsPanelView.setPanelVisible(isDetailsPanelVisible)
        stageView.setSidebarStates(leftCollapsed: isSidebarCollapsed, detailsVisible: isDetailsPanelVisible)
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

    // MARK: - Live Theme Application

    public func applyTheme(_ theme: MewtyTheme, syncGhostty: Bool = true) {
        applyTheme(theme, syncGhostty: syncGhostty, performLayout: true)
    }

    private func applyTheme(_ theme: MewtyTheme, syncGhostty: Bool, performLayout: Bool) {
        lastAppliedTheme = theme
        if syncGhostty {
            runtime.applyTheme(theme)
        }

        CATransaction.withoutActions {
            if let window {
                window.appearance = NSAppearance(named: theme.isDark ? .darkAqua : .aqua)
                window.isOpaque = true
                window.backgroundColor = theme.windowBackground.nsColor
            }
            rootView.layer?.backgroundColor = theme.windowBackground.cgColor
        }

        updateDividerVisibility(for: theme)

        railView.applyTheme(theme)
        stageView.applyTheme(theme)
        if isDetailsPanelVisible {
            detailsPanelView.applyTheme(theme)
            detailsNeedsThemeSync = false
        } else {
            detailsNeedsThemeSync = true
        }
        quickSwitcherPanel?.applyTheme(theme)

        if performLayout {
            window?.contentView?.layoutSubtreeIfNeeded()
            tabStore.activeTerminalSession?.terminalView.fitToSize()
        }
    }

    private func updateDividerVisibility(for theme: MewtyTheme) {
        CATransaction.withoutActions {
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

        guard let activeSnapshot else {
            cancelProcessTreeFetch()
            cachedProcessTree = []
            lastProcessTreeKey = nil
            detailsPanelView.update(snapshot: nil, processTree: [])
            return
        }

        guard detailsPanelView.selectedTab == .info else {
            cancelProcessTreeFetch()
            detailsPanelView.update(snapshot: activeSnapshot, processTree: [])
            return
        }

        if let terminalSession = tabStore.activeTerminalSession,
           terminalSession.id == activeSnapshot.id
        {
            let key = ProcessTreeCacheKey(
                tabID: activeSnapshot.id,
                foregroundPID: terminalSession.foregroundPID,
                trackedAgentPID: terminalSession.trackedAgentPID
            )
            if lastProcessTreeKey?.tabID != key.tabID {
                cachedProcessTree = []
            }

            detailsPanelView.update(snapshot: activeSnapshot, processTree: cachedProcessTree)

            let throttleExpired = lastProcessTreeFetchAt.map {
                $0.duration(to: ContinuousClock.now) >= Self.processTreeRefreshThrottle
            } ?? true
            if forceProcessRefresh || lastProcessTreeKey != key || throttleExpired {
                lastProcessTreeKey = key
                lastProcessTreeFetchAt = ContinuousClock.now
                scheduleAsyncProcessTreeFetch(for: key)
            }
        } else {
            cancelProcessTreeFetch()
            let processes = tabStore.activeSession?.currentProcessTree() ?? []
            cachedProcessTree = processes
            lastProcessTreeKey = nil
            detailsPanelView.update(snapshot: activeSnapshot, processTree: processes)
        }
    }

    private func scheduleAsyncProcessTreeFetch(for key: ProcessTreeCacheKey) {
        processTreeGeneration &+= 1
        let generation = processTreeGeneration
        processTreeTask?.cancel()

        processTreeTask = Task { @MainActor [weak self] in
            let processes = await Task.detached(priority: .utility) {
                ProcessInspector.collectProcessTree(
                    foregroundPID: key.foregroundPID,
                    trackedAgentPID: key.trackedAgentPID
                )
            }.value

            guard !Task.isCancelled,
                  let self,
                  self.processTreeGeneration == generation,
                  self.isDetailsPanelVisible,
                  self.detailsPanelView.selectedTab == .info,
                  self.tabStore.activeTabID == key.tabID
            else { return }

            self.cachedProcessTree = processes
            let latestSnapshot = self.tabStore.activeSnapshot
            self.detailsPanelView.update(snapshot: latestSnapshot, processTree: processes)
        }
    }

    private func cancelProcessTreeFetch() {
        processTreeGeneration &+= 1
        processTreeTask?.cancel()
        processTreeTask = nil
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

        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.window.appearance = NSAppearance(named: themeManager.activeTheme.isDark ? .darkAqua : .aqua)
        switch request.kind {
        case .paste:
            alert.messageText = "Allow Pasting Potentially Unsafe Text?"
            alert.informativeText = "The clipboard text for \"\(session.displayTitle)\" contains newlines or control sequences that may execute immediately."
            alert.addButton(withTitle: "Paste")
            alert.addButton(withTitle: "Cancel")
        case .osc52Read:
            alert.messageText = "Allow Terminal Program to Read Clipboard?"
            alert.informativeText = "A program in \"\(session.displayTitle)\" requested access to read your macOS clipboard."
            alert.addButton(withTitle: "Allow")
            alert.addButton(withTitle: "Deny")
        case .osc52Write:
            alert.messageText = "Allow Terminal Program to Write Clipboard?"
            alert.informativeText = "A program in \"\(session.displayTitle)\" requested permission to overwrite your macOS clipboard."
            alert.addButton(withTitle: "Allow")
            alert.addButton(withTitle: "Deny")
        }

        if !request.contents.isEmpty {
            alert.accessoryView = makeClipboardPreviewAccessoryView(contents: request.contents)
        }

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

    private func makeClipboardPreviewAccessoryView(contents: String) -> NSView {
        let previewText: String = contents.count > Self.maxClipboardPreviewCharacters
            ? String(contents.prefix(Self.maxClipboardPreviewCharacters))
                + "\n… (\(contents.count - Self.maxClipboardPreviewCharacters) more characters)"
            : contents

        let scrollView = NSScrollView(frame: NSRect(x: 0, y: 0, width: 360, height: 110))
        scrollView.hasVerticalScroller = true
        scrollView.hasHorizontalScroller = false
        scrollView.autohidesScrollers = true
        scrollView.borderType = .bezelBorder

        let textView = NSTextView(frame: NSRect(x: 0, y: 0, width: 344, height: 110))
        textView.isEditable = false
        textView.isSelectable = true
        textView.font = UITypography.monoRow
        textView.string = previewText
        textView.textContainerInset = NSSize(width: 4, height: 4)
        textView.isVerticallyResizable = true
        textView.isHorizontallyResizable = false
        textView.autoresizingMask = [.width]
        textView.textContainer?.widthTracksTextView = true

        scrollView.documentView = textView
        return scrollView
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
            displayPreferences: lastAppliedDisplayPreferences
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
            switch command {
            case .nextWaitingTab:
                selectNextWaitingTab(nil)
                stageView.focusActiveTerminal()
            case .toggleSubagentTree:
                toggleSubagentTree(nil)
                stageView.focusActiveTerminal()
            case .toggleSidebar:
                toggleSidebar(nil)
                stageView.focusActiveTerminal()
            case .toggleInbox:
                toggleInbox(nil)
                stageView.focusActiveTerminal()
            case .toggleDetailsPanel:
                toggleDetailsPanel(nil)
                stageView.focusActiveTerminal()
            case .clearScreen:
                clearScreen(nil)
                stageView.focusActiveTerminal()
            case .reloadConfig:
                reloadConfiguration(nil)
                stageView.focusActiveTerminal()
            case .openSettings:
                openSettings(section: nil)
            case .openThemes:
                openSettings(section: .appearance)
            case .increaseFontSize:
                increaseFontSize(nil)
                stageView.focusActiveTerminal()
            case .decreaseFontSize:
                decreaseFontSize(nil)
                stageView.focusActiveTerminal()
            case .resetFontSize:
                resetFontSize(nil)
                stageView.focusActiveTerminal()
            case .toggleFullScreen:
                toggleWindowFullScreen(nil)
                stageView.focusActiveTerminal()
            case .closeActiveTab:
                closeActiveTab(nil)
            }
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
        isReloadingConfiguration = true
        defer { isReloadingConfiguration = false }

        settings.reloadFromDisk()
        themeManager.reloadThemes()

        let values = settings.values
        let activeTheme = themeManager.activeTheme
        let nextDisplayPrefs = ChromeDisplayPreferences(from: values)
        lastAppliedSettings = values
        lastAppliedDisplayPreferences = nextDisplayPrefs

        _ = runtime.reloadUserConfiguration(settings: values, theme: activeTheme)
        tabStore.syncSleepPrevention()
        syncDockBadge()
        if !isSidebarCollapsed {
            railWidthConstraint?.constant = CGFloat(values.sidebarWidth)
        }
        if isDetailsPanelVisible {
            detailsWidthConstraint?.constant = CGFloat(values.detailsPanelWidth)
        }
        railView.applyDisplayPreferences(nextDisplayPrefs)
        stageView.applyDisplayPreferences(nextDisplayPrefs)
        detailsPanelView.applyDisplayPreferences(nextDisplayPrefs)
        quickSwitcherPanel?.applyDisplayPreferences(nextDisplayPrefs)
        applyTheme(activeTheme, syncGhostty: false, performLayout: true)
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
        guard let target = tabStore.sessions.first(where: { $0.id == targetID }) else { return }
        let v = settings.values
        if v.confirmBeforeClosingActiveTabs,
           tabStore.shouldConfirmClosing(session: target, ignoreIdleAgents: v.ignoreIdleAgentsOnClose)
        {
            let title = "Close Active Tab?"
            let message = Self.closeConfirmationMessage(for: [target]) { [tabStore] in
                tabStore.displayTitle(for: $0)
            }
            presentCloseConfirmation(
                title: title,
                message: message,
                confirmButtonTitle: "Close Tab"
            ) { [weak self] in
                guard let self, self.tabStore.sessions.contains(where: { $0.id == targetID }) else { return }
                self.tabStore.closeTab(id: targetID)
            }
            return
        }
        tabStore.closeTab(id: targetID)
    }

    public func requestCloseTabs(ids targetIDs: [UUID]) {
        let targetSet = Set(targetIDs)
        let targets = tabStore.sessions.filter { targetSet.contains($0.id) }
        guard !targets.isEmpty else { return }

        if targets.count == 1 {
            requestCloseTab(id: targets[0].id)
            return
        }

        let v = settings.values
        let blocking = v.confirmBeforeClosingActiveTabs
            ? targets.filter { tabStore.shouldConfirmClosing(session: $0, ignoreIdleAgents: v.ignoreIdleAgentsOnClose) }
            : []

        if !blocking.isEmpty {
            let message = Self.closeConfirmationMessage(for: blocking) { [tabStore] in
                tabStore.displayTitle(for: $0)
            }
            presentCloseConfirmation(
                title: "Close Active Tabs?",
                message: message,
                confirmButtonTitle: "Close \(targets.count) Tabs"
            ) { [weak self] in
                guard let self else { return }
                let liveTargets = self.tabStore.sessions.filter { targetSet.contains($0.id) }
                guard !liveTargets.isEmpty else { return }
                self.tabStore.closeTabs(ids: liveTargets.map(\.id))
            }
            return
        }

        tabStore.closeTabs(ids: targets.map(\.id))
    }

    private func presentCloseConfirmation(
        title: String,
        message: String,
        confirmButtonTitle: String,
        onConfirm: @escaping () -> Void
    ) {
        if let testHandler = closeConfirmationHandlerForTesting {
            if testHandler(title, message, confirmButtonTitle) {
                onConfirm()
            }
            return
        }

        guard window?.attachedSheet == nil else { return }

        let alert = makeCloseConfirmationAlert(
            title: title,
            message: message,
            confirmButtonTitle: confirmButtonTitle
        )
        let handleResponse: (NSApplication.ModalResponse) -> Void = { response in
            guard response == .alertFirstButtonReturn else { return }
            onConfirm()
        }

        if let window {
            alert.beginSheetModal(for: window, completionHandler: handleResponse)
        } else {
            handleResponse(alert.runModal())
        }
    }

    /// Copies the live working directory path of `tabID` to the macOS pasteboard.
    public func copyWorkingDirectory(forTabID tabID: UUID) {
        guard let path = tabStore.workingDirectoryForCopy(tabID: tabID) else { return }
        if let testCopy = copyToPasteboardForTesting {
            testCopy(path)
            return
        }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(path, forType: .string)
    }

    /// Prompts for confirmation before quitting the application (`⌘Q` / menu / Dock) whenever
    /// any open tab has a running or live coding agent session.
    public func confirmApplicationTermination() -> Bool {
        let v = settings.values
        guard v.confirmBeforeClosingActiveTabs else { return true }
        let blocking = tabStore.sessionsRequiringCloseConfirmation(ignoreIdleAgents: v.ignoreIdleAgentsOnClose)
        guard !blocking.isEmpty else { return true }

        let title = "Quit Mewty?"
        let message = Self.closeConfirmationMessage(for: blocking) { [tabStore] in
            tabStore.displayTitle(for: $0)
        }
        if let testHandler = closeConfirmationHandlerForTesting {
            return testHandler(title, message, "Quit Mewty")
        }

        window?.makeKeyAndOrderFront(nil)
        let alert = makeCloseConfirmationAlert(
            title: title,
            message: message,
            confirmButtonTitle: "Quit Mewty"
        )
        return alert.runModal() == .alertFirstButtonReturn
    }

    private func makeCloseConfirmationAlert(
        title: String,
        message: String,
        confirmButtonTitle: String
    ) -> NSAlert {
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = message
        alert.alertStyle = .warning
        alert.window.appearance = NSAppearance(named: themeManager.activeTheme.isDark ? .darkAqua : .aqua)
        let confirmButton = alert.addButton(withTitle: confirmButtonTitle)
        confirmButton.hasDestructiveAction = true
        let cancelButton = alert.addButton(withTitle: "Cancel")
        cancelButton.keyEquivalent = "\u{1b}"
        return alert
    }

    public static func closeConfirmationMessage(for sessions: [any TabSessionProviding]) -> String {
        closeConfirmationMessage(for: sessions, titleResolver: \.displayTitle)
    }

    public static func closeConfirmationMessage(
        for sessions: [any TabSessionProviding],
        titleResolver: (any TabSessionProviding) -> String
    ) -> String {
        guard let first = sessions.first else {
            return "One or more tabs still have an active coding agent."
        }
        if sessions.count == 1 {
            let reason: String
            if first.status == .running {
                reason = first.agentKind == .shell
                    ? "still has a running command"
                    : "still has a running \(first.agentKind.displayName) agent"
            } else if first.status == .waitingInput {
                reason = "is waiting for your input"
            } else if first.subagents.contains(where: \.isActive) {
                reason = "still has active subagents running"
            } else if first.agentKind != .shell {
                reason = "still has an open \(first.agentKind.displayName) agent session"
            } else {
                reason = "still has an active session"
            }
            return "\"\(titleResolver(first))\" \(reason)."
        }

        let listedNames = sessions.prefix(3).map(titleResolver).joined(separator: ", ")
        let overflow = sessions.count > 3 ? " and \(sessions.count - 3) more" : ""
        return "\(sessions.count) tabs still have active coding agents (\(listedNames)\(overflow))."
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
        railView.isHidden = isSidebarCollapsed
        railWidthConstraint?.constant = isSidebarCollapsed ? 0 : CGFloat(settings.values.sidebarWidth)
        stageView.setSidebarStates(leftCollapsed: isSidebarCollapsed, detailsVisible: isDetailsPanelVisible)
        updateDividerVisibility(for: themeManager.activeTheme)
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
            cancelProcessTreeFetch()
        } else if detailsNeedsThemeSync {
            detailsPanelView.applyTheme(themeManager.activeTheme)
            detailsNeedsThemeSync = false
        }

        detailsPanelView.setPanelVisible(visible)
        detailsWidthConstraint?.constant = visible ? CGFloat(settings.values.detailsPanelWidth) : 0
        stageView.setSidebarStates(leftCollapsed: isSidebarCollapsed, detailsVisible: visible)
        updateDividerVisibility(for: themeManager.activeTheme)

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
        let v = settings.values
        guard v.confirmBeforeClosingActiveTabs else {
            return true
        }
        let blocking = tabStore.sessionsRequiringCloseConfirmation(ignoreIdleAgents: v.ignoreIdleAgentsOnClose)
        guard !blocking.isEmpty else {
            return true
        }

        let title = "Close Active Terminal Window?"
        let message = Self.closeConfirmationMessage(for: blocking) { [tabStore] in
            tabStore.displayTitle(for: $0)
        }
        if let testHandler = closeConfirmationHandlerForTesting {
            return testHandler(title, message, "Close Window")
        }

        let alert = makeCloseConfirmationAlert(
            title: title,
            message: message,
            confirmButtonTitle: "Close Window"
        )
        return alert.runModal() == .alertFirstButtonReturn
    }

    public func windowWillClose(_: Notification) {
        NotificationCenter.default.removeObserver(self)
        window?.delegate = nil
        teardownWindowKeyboardMonitor()
        cancelProcessTreeFetch()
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
