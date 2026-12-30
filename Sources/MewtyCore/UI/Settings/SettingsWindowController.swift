import AppKit
import Foundation
import QuartzCore

/// Native AppKit Settings window (`⌘,`) owned solely by `AppDelegate`:
/// - Uses native AppKit controls (`NSSwitch`, `NSButton`, `NSTextField`, `NSPopUpButton`,
///   `NSSegmentedControl`, `NSSlider`, `NSSearchField`) and macOS semantic colors.
/// - Zero background rebuilds while closed or minimized; restores immediately on deminiaturize
///   or reopen with the latest theme and preference state.
@MainActor
public final class SettingsWindowController: NSWindowController, NSWindowDelegate, NSSearchFieldDelegate {
    private static let lastSectionDefaultsKey = "dev.mewty.settings.lastSection"

    let themeManager: ThemeManager
    let settings: MewtySettings
    let notificationCenter: AgentNotificationCenter
    let actionCoordinator: SettingsActionCoordinator
    let formBuilder = SettingsFormBuilder()
    private let userDefaults: UserDefaults

    let onReloadGhosttyConfig: (() -> Void)?
    public var onWindowDidClose: (() -> Void)?

    public private(set) var selectedSection: SettingsSection
    public private(set) var lastAppliedTheme: MewtyTheme
    private var lastAppliedAccessibility: AccessibilityDisplayOptions

    var activeSearchQuery: String = ""

    private let rootView = NSView()
    let sidebarBackdrop = ChromeMaterialBackdropView(region: .settingsSidebar)
    private let sidebarContainer = NSView()
    private let sidebarSearchField = NSSearchField()
    private let sidebarStack = NSStackView()
    private let sidebarEmptyLabel = NSTextField(labelWithString: "No matching settings")
    private var sidebarItems: [SettingsSection: NativeSettingsSidebarButton] = [:]

    private let verticalDivider = NSBox()
    private let detailContainer = NSView()
    private let topDragBar = WindowDragHeaderView()
    private let topBarTitle = NSTextField(labelWithString: "Settings")
    private var topDragBarHeightConstraint: NSLayoutConstraint?
    private var topTitleStackCenterYConstraint: NSLayoutConstraint?

    private let detailScrollView = NSScrollView()
    private let detailDocument = FlippedView()
    let detailStack = NSStackView()

    weak var typographyPreviewView: TypographyPreviewView?
    weak var themeSegmentedControl: NativeSettingsSegmentedControl?
    weak var themeSubtitleLabel: NSTextField?
    weak var customStartDirectoryRow: NativeSettingsRowView?
    var agentsSectionBinder: AgentsSectionBinder?
    var expandedAgentIntegrations: Set<AgentKind>?

    private(set) var rebuildCount: Int = 0
    private var pendingContentRefresh = false
    private var pendingThemeSync = false
    private var hasBeenPresented = false
    private var isObservingNotifications = false
    private var lastObservedSettings: MewtySettingsValues
    var notificationAuthRefreshTask: Task<Void, Never>?

    public init(
        settings: MewtySettings = .shared,
        themeManager: ThemeManager = .shared,
        notificationCenter: AgentNotificationCenter = .shared,
        userDefaults: UserDefaults = .standard,
        onReloadGhosttyConfig: (() -> Void)? = nil
    ) {
        self.settings = settings
        self.themeManager = themeManager
        self.notificationCenter = notificationCenter
        self.userDefaults = userDefaults
        self.onReloadGhosttyConfig = onReloadGhosttyConfig
        self.lastAppliedTheme = themeManager.activeTheme
        self.lastAppliedAccessibility = themeManager.accessibilityDisplayOptions
        self.lastObservedSettings = settings.values
        self.actionCoordinator = SettingsActionCoordinator(settings: settings)

        if let savedRaw = userDefaults.string(forKey: Self.lastSectionDefaultsKey),
           let savedSection = SettingsSection.fromStoredRawValue(savedRaw)
        {
            self.selectedSection = savedSection
        } else {
            self.selectedSection = .general
        }

        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 880, height: 640),
            styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        window.title = "Settings"
        WindowChromeMetrics.applyAppleCompactTitlebar(to: window, toolbarIdentifier: "MewtySettingsToolbar")
        window.minSize = NSSize(width: 720, height: 500)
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

    @available(*, unavailable)
    public required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    deinit {
        notificationAuthRefreshTask?.cancel()
        NotificationCenter.default.removeObserver(self)
    }

    private var isWindowActivelyShown: Bool {
        guard let window else { return false }
        return window.isVisible && !window.isMiniaturized
    }

    // MARK: - Presentation & Navigation

    public func present(section: SettingsSection? = nil, relativeTo parentWindow: NSWindow? = nil) {
        if window?.delegate == nil {
            window?.delegate = self
        }
        if !isObservingNotifications {
            installObservers()
        }

        let wasHiddenOrMiniaturized = !isWindowActivelyShown
        let settingsStale = (settings.values != lastObservedSettings)
        let shouldForceRebuildOnReopen = (hasBeenPresented && wasHiddenOrMiniaturized) || settingsStale
        var didRebuildAgents = false

        if let section {
            let willRebuild = (selectedSection != section)
                || detailStack.arrangedSubviews.isEmpty
                || shouldForceRebuildOnReopen
                || pendingContentRefresh
            selectSection(
                section,
                persist: true,
                forceRebuild: shouldForceRebuildOnReopen || pendingContentRefresh
            )
            didRebuildAgents = willRebuild && section == .agents
            pendingContentRefresh = false
        } else if pendingContentRefresh || settingsStale {
            rebuildCurrentSectionPreservingScroll()
            didRebuildAgents = (selectedSection == .agents)
            pendingContentRefresh = false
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
        syncPendingThemeIfNeeded()

        if let window {
            if window.isMiniaturized {
                window.deminiaturize(nil)
            } else if !window.isVisible {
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
            item.isSelectedSection = (sec == section)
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

    public func windowDidDeminiaturize(_: Notification) {
        syncPendingStateIfNeeded()
    }

    public func windowDidBecomeKey(_: Notification) {
        syncPendingStateIfNeeded()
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

    /// Reconciles deferred theme or settings updates immediately when a minimized or hidden
    /// Settings window is restored from the Dock or becomes key again.
    func syncPendingStateIfNeeded() {
        syncPendingThemeIfNeeded()
        if pendingContentRefresh || settings.values != lastObservedSettings {
            pendingContentRefresh = false
            rebuildCurrentSectionPreservingScroll()
        } else if selectedSection == .agents {
            agentsSectionBinder?.refreshNotificationPermissionInPlace(
                authState: notificationCenter.authorizationState
            )
        }
    }

    private func syncPendingThemeIfNeeded() {
        let currentTheme = themeManager.activeTheme
        let currentAccessibility = themeManager.accessibilityDisplayOptions
        if pendingThemeSync || lastAppliedTheme != currentTheme || lastAppliedAccessibility != currentAccessibility {
            pendingThemeSync = false
            applyTheme(currentTheme)
        }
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

    // MARK: - In-Place Theme Propagation

    public func applyTheme(_ theme: MewtyTheme) {
        let accessibility = themeManager.accessibilityDisplayOptions
        lastAppliedTheme = theme
        lastAppliedAccessibility = accessibility
        pendingThemeSync = false

        let usesGlass = theme.usesFrostedGlass(accessibility: accessibility)
        sidebarBackdrop.apply(theme: theme, accessibility: accessibility)

        CATransaction.withoutActions {
            window?.appearance = theme.appearance
            window?.isOpaque = !usesGlass
            window?.backgroundColor = usesGlass ? .clear : .windowBackgroundColor
            // `cgColor` freezes a dynamic color in the current appearance, which is not the window's.
            theme.appearance?.performAsCurrentDrawingAppearance {
                detailContainer.layer?.backgroundColor = NSColor.windowBackgroundColor.cgColor
            }
        }

        if let themeIndex = themeManager.themes.firstIndex(where: { $0.id == theme.id }) {
            themeSegmentedControl?.select(index: themeIndex, notify: false)
        }
        themeSubtitleLabel?.stringValue = Self.themeSelectionSubtitle(for: theme)
        typographyPreviewView?.update(
            theme: theme,
            settings: settings.values
        )
    }

    // MARK: - Internal Helpers for Section Builders

    func updateSettings(_ mutate: (inout MewtySettingsValues) -> Void) {
        let next = settings.values.changed(by: mutate)
        lastObservedSettings = next
        settings.replaceValues(with: next)
    }

    func updateConditionalRowsVisibility() {
        guard let customRow = customStartDirectoryRow else { return }
        let shouldShow = settings.values.workingDirectoryMode == .customPath || !activeSearchQuery.isEmpty
        customRow.setRowHidden(!shouldShow)
    }

    func rebuildCurrentSection() {
        rebuildCount += 1
        lastObservedSettings = settings.values

        detailStack.removeAllArrangedSubviews()

        agentsSectionBinder?.cancelPendingInspection()
        typographyPreviewView = nil
        themeSegmentedControl = nil
        themeSubtitleLabel = nil
        customStartDirectoryRow = nil
        agentsSectionBinder = nil

        formBuilder.reset(searchQuery: activeSearchQuery)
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

    // MARK: - Observers (Zero Background Rebuilds When Closed or Minimized)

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
            selector: #selector(handleNotificationAuthorizationChanged),
            name: .mewtyNotificationAuthorizationDidChange,
            object: notificationCenter
        )
    }

    @objc private func handleNotificationAuthorizationChanged() {
        guard isWindowActivelyShown else {
            pendingContentRefresh = true
            return
        }
        if selectedSection == .agents {
            agentsSectionBinder?.refreshNotificationPermissionInPlace(
                authState: notificationCenter.authorizationState
            )
        }
    }

    @objc private func handleThemeChanged() {
        guard isWindowActivelyShown else {
            pendingThemeSync = true
            return
        }
        applyTheme(themeManager.activeTheme)
    }

    @objc private func handleSettingsChanged() {
        let latest = settings.values
        let previous = lastObservedSettings
        guard latest != previous else { return }
        lastObservedSettings = latest

        if latest.matchesExcludingThemePreferences(previous) {
            if !isWindowActivelyShown {
                pendingThemeSync = true
            }
            return
        }

        guard isWindowActivelyShown else {
            pendingContentRefresh = true
            return
        }
        rebuildCurrentSectionPreservingScroll()
    }

    // MARK: - Live Sidebar Search (`NSSearchFieldDelegate`)

    public func controlTextDidChange(_ notification: Notification) {
        guard notification.object as? NSSearchField === sidebarSearchField else { return }
        applySidebarSearch(sidebarSearchField.stringValue)
    }

    public func control(
        _ control: NSControl,
        textView: NSTextView,
        doCommandBy commandSelector: Selector
    ) -> Bool {
        guard control === sidebarSearchField else { return false }
        if commandSelector == #selector(NSResponder.insertNewline(_:)), textView.hasMarkedText() {
            return false
        }
        if commandSelector == #selector(NSResponder.cancelOperation(_:)), !textView.hasMarkedText() {
            if !sidebarSearchField.stringValue.isEmpty {
                sidebarSearchField.stringValue = ""
                applySidebarSearch("")
                return true
            }
        }
        return false
    }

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

        rootView.addSubview(sidebarBackdrop)

        sidebarContainer.translatesAutoresizingMaskIntoConstraints = false
        rootView.addSubview(sidebarContainer)

        sidebarSearchField.placeholderString = "Search"
        sidebarSearchField.sendsSearchStringImmediately = true
        sidebarSearchField.sendsWholeSearchString = false
        sidebarSearchField.delegate = self
        sidebarSearchField.setAccessibilityLabel("Search Settings")
        sidebarSearchField.translatesAutoresizingMaskIntoConstraints = false
        sidebarContainer.addSubview(sidebarSearchField)

        sidebarStack.orientation = .vertical
        sidebarStack.alignment = .leading
        sidebarStack.spacing = 2
        sidebarStack.translatesAutoresizingMaskIntoConstraints = false
        sidebarContainer.addSubview(sidebarStack)

        for section in SettingsSection.allCases {
            let item = NativeSettingsSidebarButton(section: section)
            item.onSelect = { [weak self] picked in
                self?.selectSection(picked)
            }
            sidebarItems[section] = item
            sidebarStack.addArrangedSubview(item)
            item.widthAnchor.constraint(equalTo: sidebarStack.widthAnchor).isActive = true
        }

        sidebarEmptyLabel.font = .systemFont(ofSize: 12)
        sidebarEmptyLabel.textColor = .tertiaryLabelColor
        sidebarEmptyLabel.alignment = .center
        sidebarEmptyLabel.isHidden = true
        sidebarEmptyLabel.translatesAutoresizingMaskIntoConstraints = false
        sidebarContainer.addSubview(sidebarEmptyLabel)

        detailContainer.wantsLayer = true
        detailContainer.translatesAutoresizingMaskIntoConstraints = false
        rootView.addSubview(detailContainer)

        // Lies on the detail pane, because a line of its own would let the desktop through a glass window.
        verticalDivider.boxType = .separator
        verticalDivider.translatesAutoresizingMaskIntoConstraints = false
        rootView.addSubview(verticalDivider)

        topDragBar.translatesAutoresizingMaskIntoConstraints = false
        detailContainer.addSubview(topDragBar)

        topBarTitle.font = .systemFont(ofSize: 13, weight: .medium)
        topBarTitle.textColor = .secondaryLabelColor
        topBarTitle.translatesAutoresizingMaskIntoConstraints = false

        let topBarBadge = NSImageView()
        topBarBadge.image = NSImage(named: NSImage.applicationIconName)
        topBarBadge.imageScaling = .scaleProportionallyUpOrDown
        topBarBadge.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            topBarBadge.widthAnchor.constraint(equalToConstant: 20),
            topBarBadge.heightAnchor.constraint(equalToConstant: 20),
        ])

        let topTitleStack = NSStackView(views: [topBarBadge, topBarTitle])
        topTitleStack.orientation = .horizontal
        topTitleStack.alignment = .centerY
        topTitleStack.spacing = 6
        topTitleStack.translatesAutoresizingMaskIntoConstraints = false
        topDragBar.addSubview(topTitleStack)

        detailScrollView.drawsBackground = false
        detailScrollView.hasVerticalScroller = true
        detailScrollView.hasHorizontalScroller = false
        detailScrollView.autohidesScrollers = true
        detailScrollView.borderType = .noBorder
        detailScrollView.translatesAutoresizingMaskIntoConstraints = false
        detailContainer.addSubview(detailScrollView)

        detailDocument.translatesAutoresizingMaskIntoConstraints = false
        detailScrollView.documentView = detailDocument

        detailStack.orientation = .vertical
        detailStack.alignment = .leading
        detailStack.spacing = 14
        detailStack.translatesAutoresizingMaskIntoConstraints = false
        detailDocument.addSubview(detailStack)

        let sidebarWidth: CGFloat = 216
        let preferredContentWidth = detailStack.widthAnchor.constraint(equalToConstant: 640)
        // Below what holds the window at its size, so that the user can make it narrower.
        preferredContentWidth.priority = .init(NSLayoutConstraint.Priority.dragThatCannotResizeWindow.rawValue - 1)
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

            sidebarSearchField.topAnchor.constraint(equalTo: sidebarContainer.topAnchor, constant: 44),
            sidebarSearchField.leadingAnchor.constraint(equalTo: sidebarContainer.leadingAnchor, constant: 12),
            sidebarSearchField.trailingAnchor.constraint(equalTo: sidebarContainer.trailingAnchor, constant: -12),

            sidebarStack.topAnchor.constraint(equalTo: sidebarSearchField.bottomAnchor, constant: 12),
            sidebarStack.leadingAnchor.constraint(equalTo: sidebarContainer.leadingAnchor, constant: 10),
            sidebarStack.trailingAnchor.constraint(equalTo: sidebarContainer.trailingAnchor, constant: -10),

            sidebarEmptyLabel.topAnchor.constraint(equalTo: sidebarSearchField.bottomAnchor, constant: 24),
            sidebarEmptyLabel.leadingAnchor.constraint(equalTo: sidebarContainer.leadingAnchor, constant: 16),
            sidebarEmptyLabel.trailingAnchor.constraint(equalTo: sidebarContainer.trailingAnchor, constant: -16),

            verticalDivider.topAnchor.constraint(equalTo: rootView.topAnchor),
            verticalDivider.leadingAnchor.constraint(equalTo: sidebarContainer.trailingAnchor),
            verticalDivider.bottomAnchor.constraint(equalTo: rootView.bottomAnchor),
            verticalDivider.widthAnchor.constraint(equalToConstant: 1),

            detailContainer.topAnchor.constraint(equalTo: rootView.topAnchor),
            detailContainer.leadingAnchor.constraint(equalTo: sidebarContainer.trailingAnchor),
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

            detailDocument.topAnchor.constraint(equalTo: detailScrollView.contentView.topAnchor),
            detailDocument.leadingAnchor.constraint(equalTo: detailScrollView.contentView.leadingAnchor),
            detailDocument.trailingAnchor.constraint(equalTo: detailScrollView.contentView.trailingAnchor),

            detailStack.topAnchor.constraint(equalTo: detailDocument.topAnchor, constant: 10),
            detailStack.centerXAnchor.constraint(equalTo: detailDocument.centerXAnchor),
            detailStack.widthAnchor.constraint(lessThanOrEqualToConstant: 640),
            preferredContentWidth,
            detailStack.leadingAnchor.constraint(greaterThanOrEqualTo: detailDocument.leadingAnchor, constant: 28),
            detailStack.trailingAnchor.constraint(lessThanOrEqualTo: detailDocument.trailingAnchor, constant: -28),
            detailStack.bottomAnchor.constraint(equalTo: detailDocument.bottomAnchor, constant: -32),
        ])
    }
}
