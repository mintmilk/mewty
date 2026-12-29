import AppKit
import Foundation
import QuartzCore

/// Native AppKit Settings window (`⌘,`):
/// - Translucent frosted `.sidebar` vibrancy with full-pill live search & 6 lean sections.
/// - Calm neutral graphite/porcelain elevation hierarchy (`SurfacePalette`).
/// - Zero-rebuild in-place theme switching and in-place search highlighting.
/// - Releases window view hierarchy cleanly on close via `onWindowDidClose`.
@MainActor
public final class SettingsWindowController: NSWindowController, NSWindowDelegate {
    private static let lastSectionDefaultsKey = "dev.mewty.settings.lastSection"

    let themeManager: ThemeManager
    let settings: MewtySettings
    let recipeStore: RecipeStore
    let notificationCenter: AgentNotificationCenter
    let actionCoordinator: SettingsActionCoordinator
    let formBuilder: SettingsFormBuilder
    private let userDefaults: UserDefaults

    let currentTabSnapshotsProvider: () -> [TabSnapshot]
    let activeWorkingDirectoryProvider: () -> String
    let activeProjectNameProvider: () -> String?
    let onLaunchRecipe: ((MewtyRecipe) -> Void)?
    let onLaunchAgentPair: ((AgentKind, String) -> Void)?
    let onReloadGhosttyConfig: (() -> Void)?
    public var onWindowDidClose: (() -> Void)?

    public private(set) var selectedSection: SettingsSection
    public private(set) var themeSwatchGrid: ThemeSwatchGridView?

    var palette: SurfacePalette
    var activeSearchQuery: String = ""

    private let rootView = NSView()
    private let sidebarBackdrop = NSVisualEffectView()
    private let sidebarContainer = NSView()
    private let sidebarSearchField = CapsuleSearchField(
        placeholder: "Search",
        height: 30,
        font: UITypography.searchInput,
        shape: .pill
    )
    private let sidebarStack = NSStackView()
    private let sidebarEmptyLabel = NSTextField(labelWithString: "No matching settings")
    private var sidebarItems: [SettingsSection: SettingsSidebarItemView] = [:]

    private let verticalDivider = NSView()
    private let detailContainer = NSView()
    private let topDragBar = WindowDragHeaderView()
    private let topBarTitle = NSTextField(labelWithString: "Settings")
    private let topFadeOverlay = SettingsTopFadeOverlayView()
    private var topDragBarHeightConstraint: NSLayoutConstraint?
    private var topTitleStackCenterYConstraint: NSLayoutConstraint?

    private let detailScrollView = NSScrollView()
    private let detailDocument = FlippedView()
    let detailStack = NSStackView()

    weak var typographyPreviewView: TypographyPreviewView?
    weak var customStartDirectoryRow: SettingsRowContainerView?
    var agentsSectionBinder: AgentsSectionBinder?
    var expandedAgentIntegrations: Set<AgentKind>?

    private var needsRefreshOnPresent = false
    private var needsThemeSyncOnPresent = false
    private var hasBeenPresented = false
    private var isObservingNotifications = false
    private var internalSettingsMutationDepth = 0
    private var isRebuildingSection = false
    private var lastObservedSettings: MewtySettingsValues
    var notificationAuthRefreshTask: Task<Void, Never>?

    public init(
        settings: MewtySettings = .shared,
        themeManager: ThemeManager = .shared,
        recipeStore: RecipeStore = .shared,
        notificationCenter: AgentNotificationCenter = .shared,
        userDefaults: UserDefaults = .standard,
        currentTabSnapshotsProvider: @escaping () -> [TabSnapshot] = { [] },
        activeWorkingDirectoryProvider: @escaping () -> String = {
            FileManager.default.homeDirectoryForCurrentUser.path
        },
        activeProjectNameProvider: @escaping () -> String? = { nil },
        onLaunchRecipe: ((MewtyRecipe) -> Void)? = nil,
        onLaunchAgentPair: ((AgentKind, String) -> Void)? = nil,
        onReloadGhosttyConfig: (() -> Void)? = nil
    ) {
        self.settings = settings
        self.themeManager = themeManager
        self.recipeStore = recipeStore
        self.notificationCenter = notificationCenter
        self.userDefaults = userDefaults
        self.currentTabSnapshotsProvider = currentTabSnapshotsProvider
        self.activeWorkingDirectoryProvider = activeWorkingDirectoryProvider
        self.activeProjectNameProvider = activeProjectNameProvider
        self.onLaunchRecipe = onLaunchRecipe
        self.onLaunchAgentPair = onLaunchAgentPair
        self.onReloadGhosttyConfig = onReloadGhosttyConfig

        let initialPalette = SurfacePalette(theme: themeManager.activeTheme)
        self.palette = initialPalette
        self.lastObservedSettings = settings.values
        self.formBuilder = SettingsFormBuilder(palette: initialPalette)
        self.actionCoordinator = SettingsActionCoordinator(
            settings: settings,
            themeManager: themeManager,
            recipeStore: recipeStore
        )

        if let savedRaw = userDefaults.string(forKey: Self.lastSectionDefaultsKey),
           let savedSection = SettingsSection.fromStoredRawValue(savedRaw)
        {
            self.selectedSection = savedSection
        } else {
            self.selectedSection = .general
        }

        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 920, height: 660),
            styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        window.title = "Settings"
        WindowChromeMetrics.applyAppleCompactTitlebar(to: window, toolbarIdentifier: "MewtySettingsToolbar")
        window.minSize = NSSize(width: 740, height: 520)
        window.isReleasedWhenClosed = false
        window.tabbingMode = .disallowed

        super.init(window: window)
        window.delegate = self
        setupHierarchy(in: window)

        let chromeLayout = WindowChromeMetrics.measure(in: window)
        topDragBarHeightConstraint?.constant = chromeLayout.headerHeight
        topTitleStackCenterYConstraint?.constant = chromeLayout.trafficLightCenterY

        selectSection(selectedSection, persist: false)
        applyTheme(themeManager.activeTheme)
        installObservers()
    }

    /// Convenience initializer wiring `TabStore` directly for existing call sites and tests.
    public convenience init(
        tabStore: TabStore?,
        themeManager: ThemeManager = .shared,
        settings: MewtySettings = .shared,
        recipeStore: RecipeStore = .shared,
        userDefaults: UserDefaults = .standard
    ) {
        self.init(
            settings: settings,
            themeManager: themeManager,
            recipeStore: recipeStore,
            userDefaults: userDefaults,
            currentTabSnapshotsProvider: { [weak tabStore] in
                tabStore?.snapshots ?? []
            },
            activeWorkingDirectoryProvider: { [weak tabStore] in
                tabStore?.activeSession?.resolvedWorkingDirectory
                    ?? FileManager.default.homeDirectoryForCurrentUser.path
            },
            activeProjectNameProvider: { [weak tabStore] in
                tabStore?.activeSession?.projectName
            },
            onLaunchRecipe: { [weak tabStore] recipe in
                tabStore?.launchRecipe(recipe)
            },
            onLaunchAgentPair: { [weak tabStore] defaultAgent, cwd in
                tabStore?.launchRecipe(MewtyRecipe.agentShellStarter(agent: defaultAgent, workingDirectory: cwd))
            },
            onReloadGhosttyConfig: nil
        )
    }

    @available(*, unavailable)
    public required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    deinit {
        notificationAuthRefreshTask?.cancel()
        NotificationCenter.default.removeObserver(self)
    }

    // MARK: - Presentation & Navigation

    public func present(section: SettingsSection? = nil, relativeTo parentWindow: NSWindow? = nil) {
        // Re-arm observers & delegate cleanly if a closed controller instance is re-presented.
        if window?.delegate == nil {
            window?.delegate = self
        }
        if !isObservingNotifications {
            installObservers()
        }

        let wasHidden = (window?.isVisible != true)
        let shouldForceRebuildOnReopen = hasBeenPresented && wasHidden
        var didRebuildAgents = false
        if let section {
            let willRebuild = (selectedSection != section)
                || detailStack.arrangedSubviews.isEmpty
                || shouldForceRebuildOnReopen
                || needsRefreshOnPresent
            selectSection(section, persist: true, forceRebuild: shouldForceRebuildOnReopen || needsRefreshOnPresent)
            didRebuildAgents = willRebuild && section == .agents
            needsRefreshOnPresent = false
        } else if needsRefreshOnPresent {
            rebuildCurrentSectionPreservingScroll()
            didRebuildAgents = (selectedSection == .agents)
            needsRefreshOnPresent = false
        } else if shouldForceRebuildOnReopen, selectedSection == .agents {
            agentsSectionBinder?.refreshInPlaceAsync(
                settings: settings.values,
                notificationAuthState: notificationCenter.authorizationState
            )
        }
        if selectedSection == .agents, !didRebuildAgents {
            refreshNotificationAuthorizationAsync()
        }

        hasBeenPresented = true

        let currentTheme = themeManager.activeTheme
        if needsThemeSyncOnPresent || palette != SurfacePalette(theme: currentTheme) {
            applyTheme(currentTheme)
        }
        needsThemeSyncOnPresent = false

        if let window {
            if !window.isVisible {
                if let parentWindow, parentWindow.isVisible, !parentWindow.isMiniaturized {
                    let parentFrame = parentWindow.frame
                    window.setFrameOrigin(NSPoint(
                        x: parentFrame.midX - window.frame.width / 2,
                        y: parentFrame.midY - window.frame.height / 2
                    ))
                } else {
                    window.center()
                }
            }
            window.makeKeyAndOrderFront(nil)
        }
    }

    public func selectSection(_ section: SettingsSection) {
        selectSection(section, persist: true, forceRebuild: false)
    }

    private func selectSection(_ section: SettingsSection, persist: Bool, forceRebuild: Bool = true) {
        let isSameSection = (selectedSection == section && !detailStack.arrangedSubviews.isEmpty)
        window?.commitActiveTextEditor()

        selectedSection = section
        if persist {
            userDefaults.set(section.rawValue, forKey: Self.lastSectionDefaultsKey)
        }
        for (sec, item) in sidebarItems {
            item.isSelected = (sec == section)
        }
        guard !isSameSection || forceRebuild else { return }

        rebuildCurrentSection()
        detailScrollView.contentView.scroll(to: .zero)
        detailScrollView.reflectScrolledClipView(detailScrollView.contentView)
    }

    // MARK: - NSWindowDelegate & Menu Actions

    @objc public func closeActiveTab(_ sender: Any?) {
        window?.performClose(sender)
    }

    @objc public func closeCurrentWindow(_ sender: Any?) {
        window?.performClose(sender)
    }

    public func windowWillClose(_: Notification) {
        window?.commitActiveTextEditor()
        notificationAuthRefreshTask?.cancel()
        notificationAuthRefreshTask = nil
        agentsSectionBinder?.cancelPendingInspection()
        NotificationCenter.default.removeObserver(self)
        isObservingNotifications = false
        window?.delegate = nil
        let handler = onWindowDidClose
        onWindowDidClose = nil
        handler?()
    }

    func refreshNotificationAuthorizationAsync() {
        notificationAuthRefreshTask?.cancel()
        notificationAuthRefreshTask = Task { @MainActor [weak self] in
            guard let self else { return }
            let state = await self.notificationCenter.refreshAuthorizationState()
            guard !Task.isCancelled else { return }
            self.notificationAuthRefreshTask = nil
            self.agentsSectionBinder?.refreshNotificationPermissionInPlace(authState: state)
        }
    }

    // MARK: - In-Place Theme Propagation (Zero Rebuild)

    public func applyTheme(_ theme: MewtyTheme) {
        let nextPalette = SurfacePalette(theme: theme)
        palette = nextPalette

        CATransaction.withoutActions {
            window?.appearance = NSAppearance(named: theme.isDark ? .darkAqua : .aqua)
            window?.backgroundColor = nextPalette.canvas.nsColor

            detailContainer.layer?.backgroundColor = nextPalette.canvas.cgColor
            sidebarContainer.layer?.backgroundColor = nextPalette.sidebarTint.cgColor
            verticalDivider.layer?.backgroundColor = nextPalette.verticalDivider.cgColor
            topBarTitle.textColor = nextPalette.secondaryText.nsColor
            sidebarEmptyLabel.textColor = nextPalette.tertiaryText.nsColor
        }

        topFadeOverlay.applyPalette(nextPalette)
        sidebarSearchField.applyPalette(nextPalette)

        for item in sidebarItems.values {
            item.applyPalette(nextPalette)
        }

        formBuilder.applyPalette(nextPalette)
        themeSwatchGrid?.applyTheme(theme)
        typographyPreviewView?.update(
            theme: theme,
            settings: settings.values,
            palette: nextPalette
        )
    }

    // MARK: - Internal Helpers for Section Builders

    func updateSettings(_ mutate: (inout MewtySettingsValues) -> Void) {
        internalSettingsMutationDepth += 1
        defer { internalSettingsMutationDepth -= 1 }
        settings.update(mutate)
        lastObservedSettings = settings.values
    }

    func ensureThemeSwatchGrid() -> ThemeSwatchGridView {
        if let existing = themeSwatchGrid {
            existing.removeFromSuperview()
            existing.applyTheme(themeManager.activeTheme)
            return existing
        }
        let created = ThemeSwatchGridView(themeManager: themeManager)
        themeSwatchGrid = created
        return created
    }

    func updateConditionalRowsVisibility() {
        guard let customRow = customStartDirectoryRow else { return }
        let shouldShow = settings.values.workingDirectoryMode == .customPath || !activeSearchQuery.isEmpty
        customRow.setRowHidden(!shouldShow)
    }

    func rebuildCurrentSection() {
        guard !isRebuildingSection else { return }
        isRebuildingSection = true
        defer { isRebuildingSection = false }

        lastObservedSettings = settings.values

        // Detach cached swatch grid cleanly so its reusable card pool stays intact across visits.
        themeSwatchGrid?.removeFromSuperview()
        detailStack.removeAllArrangedSubviews()

        agentsSectionBinder?.cancelPendingInspection()
        typographyPreviewView = nil
        customStartDirectoryRow = nil
        agentsSectionBinder = nil

        formBuilder.reset(palette: palette, searchQuery: activeSearchQuery)
        formBuilder.addPageTitle(selectedSection.title, to: detailStack)

        let theme = themeManager.activeTheme
        switch selectedSection {
        case .general: buildGeneralSection()
        case .terminal: buildTerminalSection()
        case .appearance: buildAppearanceSection(theme: theme)
        case .workspace: buildWorkspaceSection()
        case .agents: buildAgentsSection()
        case .advanced: buildAdvancedSection()
        }

        updateConditionalRowsVisibility()
    }

    func rebuildCurrentSectionPreservingScroll() {
        let savedOrigin = detailScrollView.contentView.bounds.origin
        rebuildCurrentSection()
        detailScrollView.contentView.scroll(to: savedOrigin)
        detailScrollView.reflectScrolledClipView(detailScrollView.contentView)
    }

    // MARK: - Observers (Zero Background CPU When Closed)

    private func installObservers() {
        guard !isObservingNotifications else { return }
        isObservingNotifications = true
        let nc = NotificationCenter.default
        nc.addObserver(
            self,
            selector: #selector(handleThemeChanged),
            name: .mewtyThemeDidChange,
            object: themeManager
        )
        nc.addObserver(
            self,
            selector: #selector(handleSettingsChanged),
            name: .mewtySettingsDidChange,
            object: settings
        )
        nc.addObserver(
            self,
            selector: #selector(handleRecipesChanged),
            name: .mewtyRecipesDidChange,
            object: recipeStore
        )
        nc.addObserver(
            self,
            selector: #selector(handleNotificationAuthorizationChanged),
            name: .mewtyNotificationAuthorizationDidChange,
            object: notificationCenter
        )
    }

    @objc private func handleNotificationAuthorizationChanged() {
        guard window?.isVisible == true else {
            needsRefreshOnPresent = true
            return
        }
        if selectedSection == .agents {
            agentsSectionBinder?.refreshNotificationPermissionInPlace(
                authState: notificationCenter.authorizationState
            )
        }
    }

    @objc private func handleThemeChanged() {
        guard window?.isVisible == true else {
            needsThemeSyncOnPresent = true
            return
        }
        applyTheme(themeManager.activeTheme)
    }

    @objc private func handleSettingsChanged() {
        let latest = settings.values
        let previous = lastObservedSettings
        lastObservedSettings = latest

        guard internalSettingsMutationDepth == 0 else { return }

        // Clicking a theme swatch or toggling Auto Light/Dark persists theme slot fields
        // into `MewtySettings` via `ThemeManager`; `handleThemeChanged` already updates
        // colors, badges, and subtitles in place, so avoid redundant swatch-grid refreshes.
        if latest.matchesExcludingThemePreferences(previous) {
            if window?.isVisible != true {
                needsThemeSyncOnPresent = true
            }
            return
        }

        guard window?.isVisible == true else {
            needsRefreshOnPresent = true
            return
        }
        rebuildCurrentSectionPreservingScroll()
    }

    @objc private func handleRecipesChanged() {
        guard !isRebuildingSection else { return }
        guard window?.isVisible == true else {
            needsRefreshOnPresent = true
            return
        }
        if selectedSection == .workspace {
            rebuildCurrentSectionPreservingScroll()
        }
    }

    // MARK: - Live Sidebar Search (In-Place Highlighting)

    func applySidebarSearch(_ rawQuery: String) {
        let query = rawQuery.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        activeSearchQuery = query

        var firstMatch: SettingsSection?
        for section in SettingsSection.allCases {
            guard let item = sidebarItems[section] else { continue }
            let matches = query.isEmpty
                || section.title.lowercased().contains(query)
                || section.searchKeywords.contains { $0.contains(query) }
            item.isHidden = !matches
            if matches && firstMatch == nil {
                firstMatch = section
            }
        }

        sidebarEmptyLabel.isHidden = (firstMatch != nil)

        if let firstMatch, sidebarItems[selectedSection]?.isHidden == true {
            selectSection(firstMatch, persist: false, forceRebuild: true)
        } else {
            formBuilder.updateSearchHighlights(query: query)
            updateConditionalRowsVisibility()
        }
    }

    // MARK: - Window Chrome & Layout

    private func setupHierarchy(in window: NSWindow) {
        rootView.wantsLayer = true
        window.contentView = rootView

        // 1. Left frosted macOS sidebar (genuine behind-window vibrancy)
        sidebarBackdrop.blendingMode = .behindWindow
        sidebarBackdrop.material = .sidebar
        sidebarBackdrop.state = .followsWindowActiveState
        sidebarBackdrop.translatesAutoresizingMaskIntoConstraints = false
        rootView.addSubview(sidebarBackdrop)

        sidebarContainer.wantsLayer = true
        sidebarContainer.translatesAutoresizingMaskIntoConstraints = false
        rootView.addSubview(sidebarContainer)

        sidebarSearchField.onTextChange = { [weak self] query in
            self?.applySidebarSearch(query)
        }
        sidebarContainer.addSubview(sidebarSearchField)

        sidebarStack.orientation = .vertical
        sidebarStack.alignment = .leading
        sidebarStack.spacing = 3
        sidebarStack.translatesAutoresizingMaskIntoConstraints = false
        sidebarContainer.addSubview(sidebarStack)

        for section in SettingsSection.allCases {
            let item = SettingsSidebarItemView(section: section, palette: palette)
            item.onSelect = { [weak self] picked in
                self?.selectSection(picked)
            }
            sidebarItems[section] = item
            sidebarStack.addArrangedSubview(item)
            item.widthAnchor.constraint(equalTo: sidebarStack.widthAnchor).isActive = true
        }

        sidebarEmptyLabel.font = UITypography.caption
        sidebarEmptyLabel.alignment = .center
        sidebarEmptyLabel.isHidden = true
        sidebarEmptyLabel.translatesAutoresizingMaskIntoConstraints = false
        sidebarContainer.addSubview(sidebarEmptyLabel)

        verticalDivider.wantsLayer = true
        verticalDivider.translatesAutoresizingMaskIntoConstraints = false
        rootView.addSubview(verticalDivider)

        // 2. Right detail canvas
        detailContainer.wantsLayer = true
        detailContainer.translatesAutoresizingMaskIntoConstraints = false
        rootView.addSubview(detailContainer)

        topDragBar.translatesAutoresizingMaskIntoConstraints = false
        detailContainer.addSubview(topDragBar)

        topBarTitle.font = UITypography.rowTitle(weight: .medium)
        topBarTitle.translatesAutoresizingMaskIntoConstraints = false

        let topBarBadge = NSImageView()
        topBarBadge.image = NSImage(named: NSImage.applicationIconName)
        topBarBadge.imageScaling = .scaleProportionallyUpOrDown
        topBarBadge.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            topBarBadge.widthAnchor.constraint(equalToConstant: 24),
            topBarBadge.heightAnchor.constraint(equalToConstant: 24),
        ])

        let topTitleStack = NSStackView(views: [topBarBadge, topBarTitle])
        topTitleStack.orientation = .horizontal
        topTitleStack.alignment = .centerY
        topTitleStack.spacing = 5
        topTitleStack.translatesAutoresizingMaskIntoConstraints = false
        topDragBar.addSubview(topTitleStack)

        detailScrollView.drawsBackground = false
        detailScrollView.hasVerticalScroller = true
        detailScrollView.hasHorizontalScroller = false
        detailScrollView.autohidesScrollers = true
        detailScrollView.borderType = .noBorder
        detailScrollView.translatesAutoresizingMaskIntoConstraints = false
        detailContainer.addSubview(detailScrollView)

        detailContainer.addSubview(topFadeOverlay)

        detailDocument.translatesAutoresizingMaskIntoConstraints = false
        detailScrollView.documentView = detailDocument

        detailStack.orientation = .vertical
        detailStack.alignment = .leading
        detailStack.spacing = UISpacing.lg
        detailStack.translatesAutoresizingMaskIntoConstraints = false
        detailDocument.addSubview(detailStack)

        let sidebarWidth: CGFloat = 222
        let preferredContentWidth = detailStack.widthAnchor.constraint(equalToConstant: 680)
        preferredContentWidth.priority = .defaultHigh
        let topBarHeight = topDragBar.heightAnchor.constraint(equalToConstant: WindowChromeMetrics.defaultHeaderHeight)
        let topTitleCenterY = topTitleStack.centerYAnchor.constraint(
            equalTo: topDragBar.topAnchor,
            constant: WindowChromeMetrics.defaultTrafficLightCenterY
        )
        topDragBarHeightConstraint = topBarHeight
        topTitleStackCenterYConstraint = topTitleCenterY

        NSLayoutConstraint.activate([
            sidebarBackdrop.topAnchor.constraint(equalTo: rootView.topAnchor),
            sidebarBackdrop.leadingAnchor.constraint(equalTo: rootView.leadingAnchor),
            sidebarBackdrop.bottomAnchor.constraint(equalTo: rootView.bottomAnchor),
            sidebarBackdrop.widthAnchor.constraint(equalToConstant: sidebarWidth),

            sidebarContainer.topAnchor.constraint(equalTo: rootView.topAnchor),
            sidebarContainer.leadingAnchor.constraint(equalTo: rootView.leadingAnchor),
            sidebarContainer.bottomAnchor.constraint(equalTo: rootView.bottomAnchor),
            sidebarContainer.widthAnchor.constraint(equalToConstant: sidebarWidth),

            sidebarSearchField.topAnchor.constraint(equalTo: sidebarContainer.topAnchor, constant: 48),
            sidebarSearchField.leadingAnchor.constraint(equalTo: sidebarContainer.leadingAnchor, constant: 12),
            sidebarSearchField.trailingAnchor.constraint(equalTo: sidebarContainer.trailingAnchor, constant: -12),

            sidebarStack.topAnchor.constraint(equalTo: sidebarSearchField.bottomAnchor, constant: UISpacing.lg),
            sidebarStack.leadingAnchor.constraint(equalTo: sidebarContainer.leadingAnchor, constant: UISpacing.md),
            sidebarStack.trailingAnchor.constraint(equalTo: sidebarContainer.trailingAnchor, constant: -UISpacing.md),

            sidebarEmptyLabel.topAnchor.constraint(equalTo: sidebarSearchField.bottomAnchor, constant: UISpacing.xl),
            sidebarEmptyLabel.leadingAnchor.constraint(equalTo: sidebarContainer.leadingAnchor, constant: UISpacing.lg),
            sidebarEmptyLabel.trailingAnchor.constraint(equalTo: sidebarContainer.trailingAnchor, constant: -UISpacing.lg),

            verticalDivider.topAnchor.constraint(equalTo: rootView.topAnchor),
            verticalDivider.leadingAnchor.constraint(equalTo: sidebarContainer.trailingAnchor),
            verticalDivider.bottomAnchor.constraint(equalTo: rootView.bottomAnchor),
            verticalDivider.widthAnchor.constraint(equalToConstant: 1),

            detailContainer.topAnchor.constraint(equalTo: rootView.topAnchor),
            detailContainer.leadingAnchor.constraint(equalTo: verticalDivider.trailingAnchor),
            detailContainer.trailingAnchor.constraint(equalTo: rootView.trailingAnchor),
            detailContainer.bottomAnchor.constraint(equalTo: rootView.bottomAnchor),

            topDragBar.topAnchor.constraint(equalTo: detailContainer.topAnchor),
            topDragBar.leadingAnchor.constraint(equalTo: detailContainer.leadingAnchor),
            topDragBar.trailingAnchor.constraint(equalTo: detailContainer.trailingAnchor),
            topBarHeight,

            topTitleStack.centerXAnchor.constraint(equalTo: topDragBar.centerXAnchor),
            topTitleCenterY,

            detailScrollView.topAnchor.constraint(equalTo: topDragBar.bottomAnchor),
            detailScrollView.leadingAnchor.constraint(equalTo: detailContainer.leadingAnchor),
            detailScrollView.trailingAnchor.constraint(equalTo: detailContainer.trailingAnchor),
            detailScrollView.bottomAnchor.constraint(equalTo: detailContainer.bottomAnchor),

            topFadeOverlay.topAnchor.constraint(equalTo: detailScrollView.topAnchor),
            topFadeOverlay.leadingAnchor.constraint(equalTo: detailScrollView.leadingAnchor),
            topFadeOverlay.trailingAnchor.constraint(equalTo: detailScrollView.trailingAnchor),
            topFadeOverlay.heightAnchor.constraint(equalToConstant: 16),

            detailDocument.topAnchor.constraint(equalTo: detailScrollView.contentView.topAnchor),
            detailDocument.leadingAnchor.constraint(equalTo: detailScrollView.contentView.leadingAnchor),
            detailDocument.trailingAnchor.constraint(equalTo: detailScrollView.contentView.trailingAnchor),

            detailStack.topAnchor.constraint(equalTo: detailDocument.topAnchor, constant: 12),
            detailStack.centerXAnchor.constraint(equalTo: detailDocument.centerXAnchor),
            detailStack.widthAnchor.constraint(lessThanOrEqualToConstant: 680),
            preferredContentWidth,
            detailStack.leadingAnchor.constraint(greaterThanOrEqualTo: detailDocument.leadingAnchor, constant: 32),
            detailStack.trailingAnchor.constraint(lessThanOrEqualTo: detailDocument.trailingAnchor, constant: -32),
            detailStack.bottomAnchor.constraint(equalTo: detailDocument.bottomAnchor, constant: -36),
        ])
    }
}
