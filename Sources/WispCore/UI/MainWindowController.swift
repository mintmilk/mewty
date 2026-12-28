import AppKit
import Foundation

/// Minimal top drag strip active only when the left rail is collapsed so the user can
/// drag/zoom the window and hover near the traffic lights to reveal a Show Sidebar button.
@MainActor
private final class CollapsedTopDragStrip: NSView {
    var onShowLeftSidebar: (() -> Void)?

    private let showSidebarButton: OttyIconButton
    private var trackingArea: NSTrackingArea?

    override var mouseDownCanMoveWindow: Bool { true }

    init(theme: WispTheme) {
        self.showSidebarButton = OttyIconButton(
            symbolName: "sidebar.left",
            accessibilityDescription: "Show Sidebar",
            theme: theme
        )
        super.init(frame: .zero)
        setup()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    private func setup() {
        showSidebarButton.toolTip = "Show Sidebar (⌘\\)"
        showSidebarButton.alphaValue = 0
        showSidebarButton.onClick = { [weak self] in
            self?.onShowLeftSidebar?()
        }
        addSubview(showSidebarButton)

        NSLayoutConstraint.activate([
            showSidebarButton.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 78),
            showSidebarButton.centerYAnchor.constraint(equalTo: centerYAnchor, constant: 2),
        ])
    }

    func applyTheme(_ theme: WispTheme) {
        showSidebarButton.applyTheme(theme)
    }

    override func mouseDown(with event: NSEvent) {
        if event.clickCount == 2 {
            window?.zoom(nil)
        }
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let trackingArea { removeTrackingArea(trackingArea) }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        trackingArea = area
    }

    override func mouseEntered(with _: NSEvent) {
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = 0.14
            showSidebarButton.animator().alphaValue = 1.0
        }
    }

    override func mouseExited(with _: NSEvent) {
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = 0.14
            showSidebarButton.animator().alphaValue = 0.0
        }
    }
}

/// Click-through hover zone on the right edge & top-right corner of the terminal stage.
/// Mirrors Otty: invisible at rest, smoothly reveals a translucent `Toggle Details Panel`
/// button when the cursor hovers over the right side / top-right header, without ever
/// blocking terminal text selection or clicks outside the pill itself.
@MainActor
private final class RightSidebarHoverTriggerView: NSView {
    var onToggleDetailsPanel: (() -> Void)?

    private let toggleButton: OttyIconButton
    private let pillBacking = NSView()
    private var topRightTrackingArea: NSTrackingArea?
    private var rightEdgeTrackingArea: NSTrackingArea?
    private var hoverCount = 0

    init(theme: WispTheme) {
        self.toggleButton = OttyIconButton(
            symbolName: "sidebar.right",
            accessibilityDescription: "Toggle Details Panel",
            theme: theme,
            symbolPointSize: 12,
            pillSize: 26
        )
        super.init(frame: .zero)
        setup()
        applyTheme(theme)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    private func setup() {
        translatesAutoresizingMaskIntoConstraints = false

        pillBacking.wantsLayer = true
        pillBacking.layer?.cornerRadius = 6
        pillBacking.layer?.borderWidth = 1
        pillBacking.alphaValue = 0
        pillBacking.translatesAutoresizingMaskIntoConstraints = false
        addSubview(pillBacking)

        toggleButton.toolTip = "Show Details Panel (⌘⇧R)"
        toggleButton.onClick = { [weak self] in
            self?.onToggleDetailsPanel?()
        }
        pillBacking.addSubview(toggleButton)

        NSLayoutConstraint.activate([
            pillBacking.topAnchor.constraint(equalTo: topAnchor, constant: 7),
            pillBacking.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -8),
            pillBacking.widthAnchor.constraint(equalToConstant: 26),
            pillBacking.heightAnchor.constraint(equalToConstant: 26),

            toggleButton.centerXAnchor.constraint(equalTo: pillBacking.centerXAnchor),
            toggleButton.centerYAnchor.constraint(equalTo: pillBacking.centerYAnchor),
        ])
    }

    func applyTheme(_ theme: WispTheme) {
        pillBacking.layer?.backgroundColor = theme.panelSurface.withAlpha(0.88).cgColor
        pillBacking.layer?.borderColor = theme.panelBorder.cgColor
        toggleButton.applyTheme(theme)
    }

    func resetHover() {
        hoverCount = 0
        pillBacking.alphaValue = 0
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        guard !isHidden, pillBacking.alphaValue > 0.05 else { return nil }
        let local = convert(point, from: superview)
        guard pillBacking.frame.contains(local) else { return nil }
        return super.hitTest(point)
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let topRightTrackingArea { removeTrackingArea(topRightTrackingArea) }
        if let rightEdgeTrackingArea { removeTrackingArea(rightEdgeTrackingArea) }

        let topRightRect = NSRect(
            x: max(0, bounds.width - 96),
            y: max(0, bounds.height - 42),
            width: min(96, bounds.width),
            height: min(42, bounds.height)
        )
        let topArea = NSTrackingArea(
            rect: topRightRect,
            options: [.mouseEnteredAndExited, .activeAlways],
            owner: self,
            userInfo: ["zone": "top"]
        )

        let edgeRect = NSRect(
            x: max(0, bounds.width - 18),
            y: 0,
            width: min(18, bounds.width),
            height: max(0, bounds.height - 42)
        )
        let edgeArea = NSTrackingArea(
            rect: edgeRect,
            options: [.mouseEnteredAndExited, .activeAlways],
            owner: self,
            userInfo: ["zone": "edge"]
        )

        addTrackingArea(topArea)
        addTrackingArea(edgeArea)
        topRightTrackingArea = topArea
        rightEdgeTrackingArea = edgeArea
    }

    override func mouseEntered(with _: NSEvent) {
        hoverCount += 1
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = 0.14
            pillBacking.animator().alphaValue = 1.0
        }
    }

    override func mouseExited(with _: NSEvent) {
        hoverCount = max(0, hoverCount - 1)
        guard hoverCount == 0 else { return }
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = 0.16
            pillBacking.animator().alphaValue = 0.0
        }
    }
}

/// Primary Otty-style borderless-titlebar AppKit window controller hosting:
/// - Left collapsible conversation rail (`TabRailView`, hover `+` / Inbox / Hide)
/// - Center pure-AppKit `TerminalStageView` (supporting flush, glass, and `Floating Card`)
/// - Right hover-toggleable `DetailsPanelView` (`Info` + `Prompts` quick-jump, `⌘⇧R`)
/// - Unified Otty-style `SettingsWindowController` (`⌘,`, including `Appearance → Themes`)
@MainActor
public final class MainWindowController: NSWindowController, NSWindowDelegate {
    public let tabStore: TabStore
    public let themeManager: ThemeManager
    public let settings: WispSettings

    private let runtime: GhosttyRuntime
    private let rootView = NSView()
    private let windowBackdropView = NSVisualEffectView()
    private let railView: TabRailView
    private let leftDividerView = NSView()
    private let stageView = TerminalStageView()
    private let rightDividerView = NSView()
    private let detailsPanelView: DetailsPanelView
    private let collapsedDragStrip: CollapsedTopDragStrip
    private let rightHoverTrigger: RightSidebarHoverTriggerView
    private var settingsWindowController: SettingsWindowController?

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
        settings: WispSettings = .shared
    ) {
        self.tabStore = tabStore
        self.runtime = runtime
        self.themeManager = themeManager
        self.settings = settings

        let initialTheme = themeManager.activeTheme
        self.railView = TabRailView(theme: initialTheme)
        self.detailsPanelView = DetailsPanelView(theme: initialTheme)
        self.collapsedDragStrip = CollapsedTopDragStrip(theme: initialTheme)
        self.rightHoverTrigger = RightSidebarHoverTriggerView(theme: initialTheme)

        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 1120, height: 720),
            styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        window.title = "Wisp"
        window.titleVisibility = .hidden
        window.titlebarAppearsTransparent = true
        window.toolbar = nil
        window.isMovableByWindowBackground = false
        window.contentMinSize = NSSize(width: 560, height: 360)
        window.tabbingMode = .disallowed

        super.init(window: window)
        window.delegate = self

        setupContentHierarchy(in: window)
        bindStore()
        applyInitialPanelVisibility()
        applyTheme(initialTheme, syncGhostty: false)

        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleThemeDidChange(_:)),
            name: .wispThemeDidChange,
            object: themeManager
        )
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleSettingsDidChange(_:)),
            name: .wispSettingsDidChange,
            object: settings
        )

        window.center()
        tabStore.createTab(profile: .shell())
    }

    @available(*, unavailable)
    public required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    deinit {
        NotificationCenter.default.removeObserver(self)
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

        collapsedDragStrip.translatesAutoresizingMaskIntoConstraints = false
        collapsedDragStrip.isHidden = true

        rootView.addSubview(windowBackdropView)
        rootView.addSubview(railView)
        rootView.addSubview(leftDividerView)
        rootView.addSubview(stageView)
        rootView.addSubview(rightDividerView)
        rootView.addSubview(detailsPanelView)
        rootView.addSubview(collapsedDragStrip)
        rootView.addSubview(rightHoverTrigger)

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

            collapsedDragStrip.topAnchor.constraint(equalTo: rootView.topAnchor),
            collapsedDragStrip.leadingAnchor.constraint(equalTo: rootView.leadingAnchor),
            collapsedDragStrip.trailingAnchor.constraint(equalTo: stageView.trailingAnchor),
            collapsedDragStrip.heightAnchor.constraint(equalToConstant: 32),

            rightHoverTrigger.topAnchor.constraint(equalTo: stageView.topAnchor),
            rightHoverTrigger.trailingAnchor.constraint(equalTo: stageView.trailingAnchor),
            rightHoverTrigger.bottomAnchor.constraint(equalTo: stageView.bottomAnchor),
            rightHoverTrigger.widthAnchor.constraint(equalToConstant: 96),
        ])

        window.contentView = rootView
    }

    private func applyInitialPanelVisibility() {
        let v = settings.values
        if !v.showSidebarOnLaunch {
            isSidebarCollapsed = true
            railView.isHidden = true
            railWidthConstraint?.constant = 0
            collapsedDragStrip.isHidden = false
            stageView.setTopInset(30)
        }
        if v.showDetailsPanelOnLaunch {
            isDetailsPanelVisible = true
            detailsPanelView.isHidden = false
            detailsWidthConstraint?.constant = CGFloat(v.detailsPanelWidth)
            rightHoverTrigger.isHidden = true
        }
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

        collapsedDragStrip.onShowLeftSidebar = { [weak self] in
            self?.toggleSidebar(nil)
        }

        rightHoverTrigger.onToggleDetailsPanel = { [weak self] in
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

    public func applyTheme(_ theme: WispTheme, syncGhostty: Bool = true) {
        if syncGhostty {
            runtime.applyTheme(theme)
        }

        let needsTranslucency = theme.usesAnyTranslucency || settings.values.backgroundOpacityPercent < 100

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
        } else {
            windowBackdropView.isHidden = true
            rootView.layer?.backgroundColor = needsTranslucency
                ? NSColor.clear.cgColor
                : theme.windowBackground.cgColor
        }

        updateDividerVisibility(for: theme)

        railView.applyTheme(theme)
        stageView.applyTheme(theme)
        detailsPanelView.applyTheme(theme)
        collapsedDragStrip.applyTheme(theme)
        rightHoverTrigger.applyTheme(theme)

        window?.contentView?.layoutSubtreeIfNeeded()
        tabStore.activeTerminalSession?.terminalView.fitToSize()
    }

    private func updateDividerVisibility(for theme: WispTheme) {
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
        railView.update(snapshots: snapshots)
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

    @objc public func newTab(_: Any?) {
        tabStore.createTab(profile: .shell())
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
        tabStore.closeActiveTab()
    }

    @objc public func selectNextTab(_: Any?) {
        tabStore.selectNextTab()
    }

    @objc public func selectPreviousTab(_: Any?) {
        tabStore.selectPreviousTab()
    }

    @objc public func selectTabByMenuItem(_ sender: NSMenuItem) {
        tabStore.selectTab(atOneBasedIndex: sender.tag)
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

    @objc public func toggleSidebar(_: Any?) {
        isSidebarCollapsed.toggle()
        railView.isHidden = isSidebarCollapsed
        railWidthConstraint?.constant = isSidebarCollapsed ? 0 : CGFloat(settings.values.sidebarWidth)
        collapsedDragStrip.isHidden = !isSidebarCollapsed
        updateDividerVisibility(for: themeManager.activeTheme)
        stageView.setTopInset(isSidebarCollapsed ? 30 : 0)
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
        rightHoverTrigger.isHidden = visible
        updateDividerVisibility(for: themeManager.activeTheme)
        if !visible {
            rightHoverTrigger.resetHover()
        } else {
            refreshDetailsPanel()
        }
        window?.contentView?.layoutSubtreeIfNeeded()
        if visible {
            detailsPanelView.syncHoverStateFromCursor()
        }
        tabStore.activeTerminalSession?.terminalView.fitToSize()
    }

    // MARK: - NSWindowDelegate

    public func windowShouldClose(_: NSWindow) -> Bool {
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
        settingsWindowController?.close()
        tabStore.terminateAll()
    }
}
