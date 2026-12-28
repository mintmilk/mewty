import AppKit
import Foundation
import GhosttyTerminal
import QuartzCore

/// Primary borderless-titlebar AppKit window controller hosting:
/// - Native Apple `.unifiedCompact` traffic lights aligned across all three columns
/// - Left collapsible conversation rail (`TabRailView`, hover `+` / Inbox / Hide)
/// - Center pure-AppKit `TerminalStageView` with integrated `StageHeaderView` (active tab/agent
///   title + sidebar toggle buttons) and flush/glass/`Floating Card` viewport support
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
    private nonisolated(unsafe) var processTreeTask: Task<Void, Never>?
    private var processTreeGeneration: UInt64 = 0
    private var cachedProcessTree: [ProcessDescriptor] = []
    private var lastProcessTreeKey: ProcessTreeCacheKey?
    private var lastProcessTreeFetchAt: ContinuousClock.Instant?

    private var lastAppliedSettings: MewtySettingsValues
    private var lastAppliedDisplayPreferences: ChromeDisplayPreferences
    private var detailsNeedsThemeSync = false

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
        let initialSettings = settings.values
        let initialDisplayPrefs = ChromeDisplayPreferences(from: initialSettings)
        self.lastAppliedSettings = initialSettings
        self.lastAppliedDisplayPreferences = initialDisplayPrefs

        self.railView = TabRailView(theme: initialTheme, displayPreferences: initialDisplayPrefs)
        self.stageView = TerminalStageView(theme: initialTheme, displayPreferences: initialDisplayPrefs)
        self.detailsPanelView = DetailsPanelView(theme: initialTheme, settings: settings)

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
        tabStore.createTab(profile: .shell())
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

    /// Exposes the floating Command Palette instance (if initialized) for tests.
    public var quickSwitcher: QuickSwitcherPanel? {
        quickSwitcherPanel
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
                self.quickSwitcherPanel?.dismiss(restoreParentFocus: true)
                return nil
            }

            // `⌃⇥` / `⌃⇧⇥` (Ghostty default next_tab / previous_tab) when this window is key.
            guard event.window === self.window, event.keyCode == KeyCode.tab else {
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

    private func teardownWindowKeyboardMonitor() {
        if let monitor = localKeyMonitor {
            NSEvent.removeMonitor(monitor)
            localKeyMonitor = nil
        }
    }

    @objc private func handleApplicationDidResignActive(_: Notification) {
        quickSwitcherPanel?.dismiss(restoreParentFocus: false)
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
        applyTheme(themeManager.activeTheme, syncGhostty: true, performLayout: true)
    }

    @objc private func handleSettingsDidChange(_: Notification) {
        let values = settings.values
        let previous = lastAppliedSettings
        guard values != previous else { return }
        lastAppliedSettings = values

        runtime.applySettings(values)
        tabStore.syncSleepPrevention()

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
        let opacityChanged = nextDisplayPrefs.backgroundOpacityPercent
            != lastAppliedDisplayPreferences.backgroundOpacityPercent
        let displayPrefsChanged = nextDisplayPrefs != lastAppliedDisplayPreferences
        lastAppliedDisplayPreferences = nextDisplayPrefs

        if opacityChanged {
            // Opacity override may change window translucency mode and stage backing fills.
            applyTheme(themeManager.activeTheme, syncGhostty: false, performLayout: false)
            needsLayout = true
        }
        if displayPrefsChanged {
            railView.applyDisplayPreferences(nextDisplayPrefs)
            stageView.applyDisplayPreferences(nextDisplayPrefs)
        }

        if values.allowProgramsToSetTitle != previous.allowProgramsToSetTitle {
            renderState(scope: .tabMetadata)
        } else if isDetailsPanelVisible,
                  (values.externalEditor != previous.externalEditor
                   || values.clickFileBehavior != previous.clickFileBehavior)
        {
            refreshDetailsPanel(
                activeSnapshot: tabStore.snapshots.first(where: \.isActive),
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
            detailsWidthConstraint?.constant = CGFloat(v.detailsPanelWidth)
        }
        detailsPanelView.setPanelVisible(isDetailsPanelVisible)
        stageView.setSidebarStates(leftCollapsed: isSidebarCollapsed, detailsVisible: isDetailsPanelVisible)
    }

    private func bindStore() {
        railView.onSelectTab = { [weak self] id in
            self?.tabStore.selectTab(id: id)
        }
        railView.onSelectSubagent = { [weak self] tabID, subagentID in
            self?.tabStore.jumpToSubagent(tabID: tabID, subagentID: subagentID)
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
                activeSnapshot: self.tabStore.snapshots.first(where: \.isActive),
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

    // MARK: - Live Theme Application

    public func applyTheme(_ theme: MewtyTheme, syncGhostty: Bool = true) {
        applyTheme(theme, syncGhostty: syncGhostty, performLayout: true)
    }

    private func applyTheme(_ theme: MewtyTheme, syncGhostty: Bool, performLayout: Bool) {
        if syncGhostty {
            runtime.applyTheme(theme)
        }

        let opacityPercent = lastAppliedDisplayPreferences.backgroundOpacityPercent
        let isCustomOpacity = opacityPercent < MewtySettingsValues.opacityRange.upperBound
        let needsTranslucency = theme.usesAnyTranslucency || isCustomOpacity

        CATransaction.withoutActions {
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
            } else if isCustomOpacity {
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
        }

        updateDividerVisibility(for: theme)

        railView.applyTheme(theme, opacityPercent: opacityPercent)
        stageView.applyTheme(theme, opacityPercent: opacityPercent)
        if isDetailsPanelVisible {
            detailsPanelView.applyTheme(theme, opacityPercent: opacityPercent)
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

        // Only synchronize mounted terminal views on structural or active-tab changes;
        // metadata & subagent ticks never touch stage layout or steal text-field focus.
        if scope == .structural || scope == .activeSelection {
            stageView.sync(sessions: tabStore.terminalSessions, activeID: tabStore.activeTabID)
        }

        if let activeTitle = activeSnapshot?.displayTitle, window?.title != activeTitle {
            window?.title = activeTitle
        }

        if isDetailsPanelVisible {
            refreshDetailsPanel(
                activeSnapshot: activeSnapshot,
                forceProcessRefresh: scope == .structural || scope == .activeSelection
            )
        }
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

            // Deliver snapshot immediately with cached processes so UI stays responsive.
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
                Self.collectProcessTree(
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
            let latestSnapshot = self.tabStore.snapshots.first(where: \.isActive)
            self.detailsPanelView.update(snapshot: latestSnapshot, processTree: processes)
        }
    }

    private func cancelProcessTreeFetch() {
        processTreeGeneration &+= 1
        processTreeTask?.cancel()
        processTreeTask = nil
    }

    private nonisolated static func collectProcessTree(
        foregroundPID: pid_t?,
        trackedAgentPID: pid_t?
    ) -> [ProcessDescriptor] {
        guard let fg = foregroundPID ?? trackedAgentPID else { return [] }

        var result: [ProcessDescriptor] = []
        var visited = Set<pid_t>()

        func appendIfPresent(_ pid: pid_t) {
            guard pid > 1, visited.insert(pid).inserted else { return }
            if let desc = ProcessInspector.inspect(pid: pid) {
                result.append(desc)
            }
        }

        if let tracked = trackedAgentPID {
            appendIfPresent(tracked)
            for child in ProcessInspector.childPIDs(of: tracked).prefix(8) {
                appendIfPresent(child)
            }
        }
        appendIfPresent(fg)
        for child in ProcessInspector.childPIDs(of: fg).prefix(8) {
            appendIfPresent(child)
        }
        return result
    }

    // MARK: - TerminalSessionPresenter

    public func session(
        _ session: TerminalSession,
        requestClipboardConfirmation request: TerminalClipboardConfirmationRequest
    ) {
        guard let window else {
            request.respond(allow: false)
            return
        }

        let alert = NSAlert()
        alert.alertStyle = .warning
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

    public func sessionRequestsUserAttention(_: TerminalSession, beep: Bool) {
        if beep {
            NSSound.beep()
        }
        NSApp?.requestUserAttention(.informationalRequest)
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
            settingsWindowController = SettingsWindowController(
                settings: settings,
                themeManager: themeManager,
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
                    let starter = MewtyRecipe(
                        name: "Agent + Shell",
                        tabs: [
                            RecipeTabItem(workingDirectory: cwd, agentKind: defaultAgent),
                            RecipeTabItem(workingDirectory: cwd, agentKind: .shell),
                        ]
                    )
                    self?.tabStore.launchRecipe(starter)
                },
                onReloadGhosttyConfig: { [weak self] in
                    _ = self?.runtime.reloadUserConfiguration()
                },
                onRequestSettingsSync: { [weak self] in
                    self?.tabStore.syncSleepPrevention()
                }
            )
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
        let palette = quickSwitcherPanel ?? makeQuickSwitcherPanel()
        quickSwitcherPanel = palette
        if !palette.isVisible {
            tabStore.activeTerminalSession?.clearAutocompleteUI()
        }
        palette.toggle(
            in: window,
            snapshots: tabStore.snapshots,
            activeTheme: themeManager.activeTheme,
            defaultAgent: settings.values.resolvedDefaultAgent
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

        case let .selectSubagent(tabID, subagentID):
            if let session = tabStore.sessions.first(where: { $0.id == tabID }),
               !session.isSubagentTreeExpanded
            {
                tabStore.toggleSubagentTree(for: tabID)
            }
            _ = tabStore.jumpToSubagent(tabID: tabID, subagentID: subagentID)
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

        let values = settings.values
        let nextDisplayPrefs = ChromeDisplayPreferences(from: values)
        lastAppliedSettings = values
        lastAppliedDisplayPreferences = nextDisplayPrefs

        runtime.applySettings(values)
        railView.applyDisplayPreferences(nextDisplayPrefs)
        stageView.applyDisplayPreferences(nextDisplayPrefs)
        applyTheme(themeManager.activeTheme, syncGhostty: true, performLayout: true)
        renderState(scope: .tabMetadata)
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
            let alert = makeCloseConfirmationAlert(
                title: "Close Active Tab?",
                message: Self.closeConfirmationMessage(for: [target]),
                confirmButtonTitle: "Close Tab"
            )

            let handleResponse: (NSApplication.ModalResponse) -> Void = { [weak self] response in
                guard let self, response == .alertFirstButtonReturn else { return }
                guard self.tabStore.sessions.contains(where: { $0.id == targetID }) else { return }
                if self.tabStore.sessions.count == 1 {
                    self.bypassNextWindowCloseConfirmation = true
                }
                self.tabStore.closeTab(id: targetID)
            }

            if let window {
                alert.beginSheetModal(for: window, completionHandler: handleResponse)
            } else {
                handleResponse(alert.runModal())
            }
            return
        }
        tabStore.closeTab(id: targetID)
    }

    /// Prompts for confirmation before quitting the application (`⌘Q` / menu / Dock) whenever
    /// any open tab has a running or live coding agent session.
    public func confirmApplicationTermination() -> Bool {
        let v = settings.values
        guard v.confirmBeforeClosingActiveTabs else { return true }
        let blocking = tabStore.sessionsRequiringCloseConfirmation(ignoreIdleAgents: v.ignoreIdleAgentsOnClose)
        guard !blocking.isEmpty else { return true }

        window?.makeKeyAndOrderFront(nil)
        let alert = makeCloseConfirmationAlert(
            title: "Quit Mewty?",
            message: Self.closeConfirmationMessage(for: blocking),
            confirmButtonTitle: "Quit Mewty"
        )
        let confirmed = alert.runModal() == .alertFirstButtonReturn
        if confirmed {
            bypassNextWindowCloseConfirmation = true
        }
        return confirmed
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
        let confirmButton = alert.addButton(withTitle: confirmButtonTitle)
        confirmButton.hasDestructiveAction = true
        let cancelButton = alert.addButton(withTitle: "Cancel")
        cancelButton.keyEquivalent = "\u{1b}"
        return alert
    }

    public static func closeConfirmationMessage(for sessions: [any TabSessionProviding]) -> String {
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
            return "\"\(first.displayTitle)\" \(reason)."
        }

        let listedNames = sessions.prefix(3).map(\.displayTitle).joined(separator: ", ")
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
        if !visible {
            cancelProcessTreeFetch()
        } else if detailsNeedsThemeSync {
            detailsPanelView.applyTheme(
                themeManager.activeTheme,
                opacityPercent: lastAppliedDisplayPreferences.backgroundOpacityPercent
            )
            detailsNeedsThemeSync = false
        }

        detailsPanelView.setPanelVisible(visible)
        detailsWidthConstraint?.constant = visible ? CGFloat(settings.values.detailsPanelWidth) : 0
        stageView.setSidebarStates(leftCollapsed: isSidebarCollapsed, detailsVisible: visible)
        updateDividerVisibility(for: themeManager.activeTheme)

        if visible {
            refreshDetailsPanel(
                activeSnapshot: tabStore.snapshots.first(where: \.isActive),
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
    }

    public func windowDidChangeOcclusionState(_: Notification) {
        guard let window else { return }
        let isVisible = window.occlusionState.contains(.visible) && !window.isMiniaturized
        stageView.setWindowOccluded(!isVisible)
        if !isVisible {
            quickSwitcherPanel?.dismiss(restoreParentFocus: false)
            tabStore.activeTerminalSession?.clearAutocompleteUI()
        }
    }

    public func windowDidMiniaturize(_: Notification) {
        quickSwitcherPanel?.dismiss(restoreParentFocus: false)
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
        guard v.confirmBeforeClosingActiveTabs else {
            return true
        }
        let blocking = tabStore.sessionsRequiringCloseConfirmation(ignoreIdleAgents: v.ignoreIdleAgentsOnClose)
        guard !blocking.isEmpty else {
            return true
        }

        let alert = makeCloseConfirmationAlert(
            title: "Close Active Terminal Window?",
            message: Self.closeConfirmationMessage(for: blocking),
            confirmButtonTitle: "Close Window"
        )
        return alert.runModal() == .alertFirstButtonReturn
    }

    public func windowWillClose(_: Notification) {
        teardownWindowKeyboardMonitor()
        cancelProcessTreeFetch()
        quickSwitcherPanel?.dismiss(restoreParentFocus: false)
        quickSwitcherPanel = nil
        settingsWindowController?.close()
        settingsWindowController = nil
        tabStore.onScopedChange = nil
        tabStore.onChange = nil
        tabStore.onLastTabClosed = nil
        tabStore.sessionPresenter = nil
        tabStore.terminateAll()
    }
}
