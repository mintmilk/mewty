import AppKit
import Foundation

// MARK: - Helpers

@MainActor
private final class SettingsFlippedView: NSView {
    override var isFlipped: Bool { true }
}

@MainActor
private final class SettingsWindowDragBar: NSView {
    override var mouseDownCanMoveWindow: Bool { true }

    override func mouseDown(with event: NSEvent) {
        if event.clickCount == 2 {
            window?.zoom(nil)
        }
    }
}

/// Refined frosted sidebar navigation row matching Otty's Settings sidebar.
@MainActor
private final class SettingsSidebarItemView: NSView {
    let section: SettingsSection
    var onSelect: ((SettingsSection) -> Void)?
    var isSelected: Bool = false {
        didSet { applyStyle() }
    }

    private var palette: SettingsPalette
    private let iconView = NSImageView()
    private let titleLabel = NSTextField(labelWithString: "")
    private var isHovered = false
    private var trackingArea: NSTrackingArea?

    init(section: SettingsSection, palette: SettingsPalette) {
        self.section = section
        self.palette = palette
        super.init(frame: .zero)
        wantsLayer = true
        layer?.cornerRadius = 9
        translatesAutoresizingMaskIntoConstraints = false

        let cfg = NSImage.SymbolConfiguration(pointSize: 14, weight: .regular)
        iconView.image = NSImage(systemSymbolName: section.symbolName, accessibilityDescription: section.title)?
            .withSymbolConfiguration(cfg)
        iconView.imageScaling = .scaleProportionallyDown
        iconView.translatesAutoresizingMaskIntoConstraints = false

        titleLabel.stringValue = section.title
        titleLabel.font = NSFont.systemFont(ofSize: 13.5, weight: .regular)
        titleLabel.lineBreakMode = .byTruncatingTail
        titleLabel.translatesAutoresizingMaskIntoConstraints = false

        addSubview(iconView)
        addSubview(titleLabel)

        NSLayoutConstraint.activate([
            heightAnchor.constraint(equalToConstant: 34),
            iconView.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 11),
            iconView.centerYAnchor.constraint(equalTo: centerYAnchor),
            iconView.widthAnchor.constraint(equalToConstant: 19),
            titleLabel.leadingAnchor.constraint(equalTo: iconView.trailingAnchor, constant: 10),
            titleLabel.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -10),
            titleLabel.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
        applyStyle()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func applyPalette(_ palette: SettingsPalette) {
        self.palette = palette
        applyStyle()
    }

    private func applyStyle() {
        if isSelected {
            layer?.backgroundColor = palette.sidebarSelectionFill.cgColor
            layer?.borderWidth = 0.5
            layer?.borderColor = palette.sidebarSelectionBorder.cgColor
            iconView.contentTintColor = palette.primaryText.nsColor
            titleLabel.textColor = palette.primaryText.nsColor
            titleLabel.font = NSFont.systemFont(ofSize: 13.5, weight: .medium)
        } else if isHovered {
            layer?.backgroundColor = palette.sidebarHoverFill.cgColor
            layer?.borderWidth = 0
            iconView.contentTintColor = palette.primaryText.withAlpha(0.82).nsColor
            titleLabel.textColor = palette.primaryText.withAlpha(0.88).nsColor
            titleLabel.font = NSFont.systemFont(ofSize: 13.5, weight: .regular)
        } else {
            layer?.backgroundColor = NSColor.clear.cgColor
            layer?.borderWidth = 0
            iconView.contentTintColor = palette.primaryText.withAlpha(0.68).nsColor
            titleLabel.textColor = palette.primaryText.withAlpha(0.80).nsColor
            titleLabel.font = NSFont.systemFont(ofSize: 13.5, weight: .regular)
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
        isHovered = true
        applyStyle()
    }

    override func mouseExited(with _: NSEvent) {
        isHovered = false
        applyStyle()
    }

    override func mouseDown(with _: NSEvent) {
        onSelect?(section)
    }
}

// MARK: - Otty-Style Unified Settings Window Controller (`⌘,`)

/// Native AppKit Settings window modeled after Otty + macOS Sequoia/Tahoe design craft:
/// - True translucent frosted `.sidebar` vibrancy with full-pill search & 10 sections.
/// - Calm neutral graphite/porcelain elevation hierarchy (Canvas → Card → Capsule Control).
/// - Centered readable column (`maxWidth: 680pt`), custom capsule popups, segmented pills,
///   stepped sliders with tabular readouts, sculpted keycaps, interactive `?` popovers,
///   and a live terminal preview inside `Appearance`.
@MainActor
public final class SettingsWindowController: NSWindowController, NSTextFieldDelegate {
    private static let lastSectionDefaultsKey = "dev.mewty.settings.lastSection"

    private let themeManager: ThemeManager
    private let settings: MewtySettings
    private let completionDB: CompletionDatabase
    private let recipeStore: RecipeStore
    private weak var tabStore: TabStore?

    public private(set) var selectedSection: SettingsSection
    private var palette: SettingsPalette
    private var activeSearchQuery: String = ""

    private let rootView = NSView()
    private let sidebarBackdrop = NSVisualEffectView()
    private let sidebarContainer = NSView()
    private let sidebarSearchBox = NSView()
    private let sidebarSearchIcon = NSImageView()
    private let sidebarSearchField = NSTextField()
    private let sidebarSearchClearButton = NSButton()
    private let sidebarStack = NSStackView()
    private var sidebarItems: [SettingsSection: SettingsSidebarItemView] = [:]

    private let verticalDivider = NSView()
    private let detailContainer = NSView()
    private let topDragBar = SettingsWindowDragBar()
    private let topBarTitle = NSTextField(labelWithString: "Settings")
    private let topFadeOverlay = SettingsTopFadeOverlayView()
    private var topDragBarHeightConstraint: NSLayoutConstraint?
    private var topTitleStackCenterYConstraint: NSLayoutConstraint?

    private let detailScrollView = NSScrollView()
    private let detailDocument = SettingsFlippedView()
    private let detailStack = NSStackView()

    private var themeSwatchGrid: ThemeSwatchGridView?
    private weak var typographyPreviewView: OttyTypographyPreviewView?
    private weak var completionStatusSubtitleLabel: NSTextField?
    private weak var completionUpdateButton: OttyCapsuleButton?

    public init(
        tabStore: TabStore?,
        themeManager: ThemeManager = .shared,
        settings: MewtySettings = .shared,
        completionDB: CompletionDatabase = .shared,
        recipeStore: RecipeStore = .shared
    ) {
        self.tabStore = tabStore
        self.themeManager = themeManager
        self.settings = settings
        self.completionDB = completionDB
        self.recipeStore = recipeStore

        self.palette = SettingsPalette(theme: themeManager.activeTheme)

        if let savedRaw = UserDefaults.standard.string(forKey: Self.lastSectionDefaultsKey),
           let savedSection = SettingsSection(rawValue: savedRaw)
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
        setupHierarchy(in: window)
        let chromeLayout = WindowChromeMetrics.measure(in: window)
        topDragBarHeightConstraint?.constant = chromeLayout.headerHeight
        topTitleStackCenterYConstraint?.constant = chromeLayout.trafficLightCenterY
        applyTheme(themeManager.activeTheme)
        selectSection(selectedSection, persist: false)

        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleThemeChanged),
            name: .mewtyThemeDidChange,
            object: themeManager
        )
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleCompletionDBUpdated),
            name: .mewtyCompletionDatabaseDidUpdate,
            object: completionDB
        )
    }

    @available(*, unavailable)
    public required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    deinit {
        NotificationCenter.default.removeObserver(self)
    }

    public func present(section: SettingsSection? = nil, relativeTo parentWindow: NSWindow?) {
        if let section {
            selectSection(section)
        } else {
            rebuildCurrentSection()
        }
        applyTheme(themeManager.activeTheme)
        if let window {
            if !window.isVisible {
                if let parentWindow {
                    let p = parentWindow.frame
                    window.setFrameOrigin(NSPoint(
                        x: p.midX - window.frame.width / 2,
                        y: p.midY - window.frame.height / 2
                    ))
                } else {
                    window.center()
                }
            }
            window.makeKeyAndOrderFront(nil)
        }
    }

    public func selectSection(_ section: SettingsSection) {
        selectSection(section, persist: true)
    }

    private func selectSection(_ section: SettingsSection, persist: Bool) {
        selectedSection = section
        if persist {
            UserDefaults.standard.set(section.rawValue, forKey: Self.lastSectionDefaultsKey)
        }
        for (sec, item) in sidebarItems {
            item.isSelected = (sec == section)
        }
        rebuildCurrentSection()
        detailScrollView.contentView.scroll(to: .zero)
        detailScrollView.reflectScrolledClipView(detailScrollView.contentView)
    }

    // MARK: - Window Chrome & Layout

    private func setupHierarchy(in window: NSWindow) {
        rootView.wantsLayer = true
        window.contentView = rootView

        // 1. Left frosted macOS sidebar (genuine behind-window vibrancy!)
        sidebarBackdrop.blendingMode = .behindWindow
        sidebarBackdrop.material = .sidebar
        sidebarBackdrop.state = .followsWindowActiveState
        sidebarBackdrop.translatesAutoresizingMaskIntoConstraints = false
        rootView.addSubview(sidebarBackdrop)

        sidebarContainer.wantsLayer = true
        sidebarContainer.translatesAutoresizingMaskIntoConstraints = false
        rootView.addSubview(sidebarContainer)

        // Full-pill recessed search field matching Otty's screenshot
        sidebarSearchBox.wantsLayer = true
        sidebarSearchBox.layer?.cornerRadius = 15
        sidebarSearchBox.layer?.borderWidth = 0
        sidebarSearchBox.translatesAutoresizingMaskIntoConstraints = false
        sidebarContainer.addSubview(sidebarSearchBox)

        let searchCfg = NSImage.SymbolConfiguration(pointSize: 12, weight: .medium)
        sidebarSearchIcon.image = NSImage(systemSymbolName: "magnifyingglass", accessibilityDescription: "Search")?
            .withSymbolConfiguration(searchCfg)
        sidebarSearchIcon.translatesAutoresizingMaskIntoConstraints = false
        sidebarSearchBox.addSubview(sidebarSearchIcon)

        sidebarSearchField.isBordered = false
        sidebarSearchField.drawsBackground = false
        sidebarSearchField.focusRingType = .none
        sidebarSearchField.font = NSFont.systemFont(ofSize: 13)
        sidebarSearchField.delegate = self
        sidebarSearchField.translatesAutoresizingMaskIntoConstraints = false
        sidebarSearchBox.addSubview(sidebarSearchField)

        let clearCfg = NSImage.SymbolConfiguration(pointSize: 11.5, weight: .medium)
        sidebarSearchClearButton.image = NSImage(systemSymbolName: "xmark.circle.fill", accessibilityDescription: "Clear Search")?
            .withSymbolConfiguration(clearCfg)
        sidebarSearchClearButton.isBordered = false
        sidebarSearchClearButton.target = self
        sidebarSearchClearButton.action = #selector(handleClearSidebarSearch)
        sidebarSearchClearButton.isHidden = true
        sidebarSearchClearButton.translatesAutoresizingMaskIntoConstraints = false
        sidebarSearchBox.addSubview(sidebarSearchClearButton)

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

        verticalDivider.wantsLayer = true
        verticalDivider.translatesAutoresizingMaskIntoConstraints = false
        rootView.addSubview(verticalDivider)

        // 2. Right detail canvas
        detailContainer.wantsLayer = true
        detailContainer.translatesAutoresizingMaskIntoConstraints = false
        rootView.addSubview(detailContainer)

        topDragBar.translatesAutoresizingMaskIntoConstraints = false
        detailContainer.addSubview(topDragBar)

        topBarTitle.font = NSFont.systemFont(ofSize: 13.5, weight: .medium)
        topBarTitle.translatesAutoresizingMaskIntoConstraints = false

        let topBarBadge = NSImageView()
        topBarBadge.image = NSImage(named: NSImage.applicationIconName)
        topBarBadge.imageScaling = .scaleProportionallyUpOrDown
        topBarBadge.translatesAutoresizingMaskIntoConstraints = false
        // The app icon includes transparent margins around the 20 pt visible glyph.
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
        detailStack.spacing = 14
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

            sidebarSearchBox.topAnchor.constraint(equalTo: sidebarContainer.topAnchor, constant: 48),
            sidebarSearchBox.leadingAnchor.constraint(equalTo: sidebarContainer.leadingAnchor, constant: 12),
            sidebarSearchBox.trailingAnchor.constraint(equalTo: sidebarContainer.trailingAnchor, constant: -12),
            sidebarSearchBox.heightAnchor.constraint(equalToConstant: 30),

            sidebarSearchIcon.leadingAnchor.constraint(equalTo: sidebarSearchBox.leadingAnchor, constant: 11),
            sidebarSearchIcon.centerYAnchor.constraint(equalTo: sidebarSearchBox.centerYAnchor),

            sidebarSearchField.leadingAnchor.constraint(equalTo: sidebarSearchIcon.trailingAnchor, constant: 7),
            sidebarSearchField.trailingAnchor.constraint(equalTo: sidebarSearchClearButton.leadingAnchor, constant: -4),
            sidebarSearchField.centerYAnchor.constraint(equalTo: sidebarSearchBox.centerYAnchor),

            sidebarSearchClearButton.trailingAnchor.constraint(equalTo: sidebarSearchBox.trailingAnchor, constant: -9),
            sidebarSearchClearButton.centerYAnchor.constraint(equalTo: sidebarSearchBox.centerYAnchor),
            sidebarSearchClearButton.widthAnchor.constraint(equalToConstant: 16),

            sidebarStack.topAnchor.constraint(equalTo: sidebarSearchBox.bottomAnchor, constant: 14),
            sidebarStack.leadingAnchor.constraint(equalTo: sidebarContainer.leadingAnchor, constant: 10),
            sidebarStack.trailingAnchor.constraint(equalTo: sidebarContainer.trailingAnchor, constant: -10),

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

    // MARK: - Dynamic Theme Sync

    public func applyTheme(_ theme: MewtyTheme) {
        palette = SettingsPalette(theme: theme)

        window?.appearance = NSAppearance(named: theme.isDark ? .darkAqua : .aqua)
        window?.backgroundColor = palette.canvas.nsColor

        detailContainer.layer?.backgroundColor = palette.canvas.cgColor
        sidebarContainer.layer?.backgroundColor = palette.sidebarTint.cgColor
        verticalDivider.layer?.backgroundColor = palette.verticalDivider.cgColor
        topFadeOverlay.setFadeColor(palette.canvas.nsColor)

        sidebarSearchBox.layer?.backgroundColor = palette.sidebarSearchFill.cgColor
        sidebarSearchIcon.contentTintColor = palette.tertiaryText.nsColor
        sidebarSearchClearButton.contentTintColor = palette.tertiaryText.nsColor
        sidebarSearchField.textColor = palette.primaryText.nsColor
        sidebarSearchField.placeholderAttributedString = NSAttributedString(
            string: "Search",
            attributes: [
                .font: NSFont.systemFont(ofSize: 13),
                .foregroundColor: palette.tertiaryText.nsColor,
            ]
        )

        topBarTitle.textColor = palette.secondaryText.nsColor

        for item in sidebarItems.values {
            item.applyPalette(palette)
        }

        let savedOrigin = detailScrollView.contentView.bounds.origin
        let savedThemeFilter = (selectedSection == .appearance) ? themeSwatchGrid?.filterState : nil
        if selectedSection == .appearance, let swatchGrid = themeSwatchGrid {
            swatchGrid.applyTheme(theme)
            rebuildCurrentSection()
            if let savedThemeFilter {
                themeSwatchGrid?.restoreFilterState(
                    modeIndex: savedThemeFilter.modeIndex,
                    query: savedThemeFilter.query
                )
            }
        } else {
            rebuildCurrentSection()
        }
        detailScrollView.contentView.scroll(to: savedOrigin)
        detailScrollView.reflectScrolledClipView(detailScrollView.contentView)
    }

    @objc private func handleThemeChanged() {
        applyTheme(themeManager.activeTheme)
    }

    @objc private func handleCompletionDBUpdated() {
        completionStatusSubtitleLabel?.stringValue = completionDB.statusSummary
        completionUpdateButton?.setTitle(completionDB.isUpdating ? "Updating…" : "Update Now")
    }

    // MARK: - Live Sidebar Search

    public func controlTextDidBeginEditing(_ notification: Notification) {
        if let field = notification.object as? NSTextField, field === sidebarSearchField {
            sidebarSearchBox.layer?.borderWidth = 1.25
            sidebarSearchBox.layer?.borderColor = palette.sidebarSearchFocusBorder.cgColor
        }
    }

    public func controlTextDidEndEditing(_ notification: Notification) {
        if let field = notification.object as? NSTextField, field === sidebarSearchField {
            sidebarSearchBox.layer?.borderWidth = 0
        }
    }

    public func controlTextDidChange(_: Notification) {
        applySidebarSearch(sidebarSearchField.stringValue)
    }

    @objc private func handleClearSidebarSearch() {
        sidebarSearchField.stringValue = ""
        applySidebarSearch("")
    }

    private func applySidebarSearch(_ rawQuery: String) {
        let query = rawQuery.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        activeSearchQuery = query
        sidebarSearchClearButton.isHidden = query.isEmpty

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
        if let firstMatch, sidebarItems[selectedSection]?.isHidden == true {
            selectSection(firstMatch, persist: false)
        } else {
            rebuildCurrentSection()
        }
    }

    private func rowMatchesSearch(title: String, subtitle: String) -> Bool {
        guard !activeSearchQuery.isEmpty else { return false }
        return title.lowercased().contains(activeSearchQuery)
            || subtitle.lowercased().contains(activeSearchQuery)
    }

    // MARK: - Section Rendering

    private func rebuildCurrentSection() {
        for view in detailStack.arrangedSubviews {
            detailStack.removeArrangedSubview(view)
            view.removeFromSuperview()
        }
        completionStatusSubtitleLabel = nil
        completionUpdateButton = nil
        typographyPreviewView = nil

        let theme = themeManager.activeTheme

        // Large bold section title (`26pt`)
        let pageTitle = NSTextField(labelWithString: selectedSection.title)
        pageTitle.font = NSFont.systemFont(ofSize: 26, weight: .bold)
        pageTitle.textColor = palette.primaryText.nsColor
        pageTitle.translatesAutoresizingMaskIntoConstraints = false
        detailStack.addArrangedSubview(pageTitle)
        detailStack.setCustomSpacing(18, after: pageTitle)

        switch selectedSection {
        case .general: buildGeneralSection()
        case .shell: buildShellSection()
        case .controls: buildControlsSection()
        case .editor: buildEditorSection()
        case .agents: buildAgentsSection()
        case .view: buildViewSection()
        case .appearance: buildAppearanceSection(theme: theme)
        case .recipes: buildRecipesSection()
        case .keyBindings: buildKeyBindingsSection()
        case .advanced: buildAdvancedSection()
        }
    }

    // 1. GENERAL
    private func buildGeneralSection() {
        let v = settings.values
        addSubsectionHeading("Application")
        addCard(groups: [
            (
                header: "Startup & Closing",
                rows: [
                    makeToggleRow(
                        title: "Quit When Last Window Closes",
                        subtitle: "Exit Mewty automatically after closing the final terminal window",
                        isOn: v.quitWhenLastWindowClosed
                    ) { [weak self] on in
                        self?.settings.update { $0.quitWhenLastWindowClosed = on }
                    },
                    makeToggleRow(
                        title: "Confirm Before Closing Active Tabs",
                        subtitle: "Ask for confirmation if a command or coding agent is still running",
                        isOn: v.confirmBeforeClosingActiveTabs
                    ) { [weak self] on in
                        self?.settings.update { $0.confirmBeforeClosingActiveTabs = on }
                    },
                    makeToggleRow(
                        title: "Ignore Idle Coding Agents",
                        subtitle: "Do not prompt when Claude, Codex, Pi, or Agy is sitting idle at its prompt",
                        isOn: v.ignoreIdleAgentsOnClose
                    ) { [weak self] on in
                        self?.settings.update { $0.ignoreIdleAgentsOnClose = on }
                    },
                ]
            ),
            (
                header: "External Tools",
                rows: [
                    makeCapsulePopUpRow(
                        title: "Open With App",
                        subtitle: "Default app used by the Details Panel Open action",
                        options: ExternalEditorApp.allCases.map(\.displayTitle),
                        selectedIndex: ExternalEditorApp.allCases.firstIndex(of: v.externalEditor) ?? 0
                    ) { [weak self] idx in
                        self?.settings.update { $0.externalEditor = ExternalEditorApp.allCases[idx] }
                    },
                ]
            ),
        ])
    }

    // 2. SHELL
    private func buildShellSection() {
        let v = settings.values
        let scrollbackOptions: [Double] = [5, 10, 25, 50]

        var startupRows: [NSView] = [
            makeControlRow(
                title: "Shell Program",
                subtitle: "Leave blank to use your login shell (\(TerminalSession.loginShellPath()))",
                control: OttyTextInputView(
                    value: v.customShellPath,
                    placeholder: "/bin/zsh",
                    width: 196,
                    palette: palette
                ) { [weak self] val in
                    self?.settings.update { $0.customShellPath = val }
                }
            ),
            makeCapsulePopUpRow(
                title: "New Tab Working Directory",
                subtitle: "Where newly opened tabs start",
                options: WorkingDirectoryInheritance.allCases.map(\.displayTitle),
                selectedIndex: WorkingDirectoryInheritance.allCases.firstIndex(of: v.workingDirectoryMode) ?? 0
            ) { [weak self] idx in
                self?.settings.update { $0.workingDirectoryMode = WorkingDirectoryInheritance.allCases[idx] }
                self?.rebuildCurrentSection()
            },
        ]
        if v.workingDirectoryMode == .customPath || !activeSearchQuery.isEmpty {
            startupRows.append(
                makeControlRow(
                    title: "Custom Start Directory",
                    subtitle: "Used when New Tab Working Directory is set to Custom Path",
                    control: OttyTextInputView(
                        value: v.customWorkingDirectory,
                        placeholder: "~/Developer",
                        width: 196,
                        palette: palette
                    ) { [weak self] val in
                        self?.settings.update { $0.customWorkingDirectory = val }
                    }
                )
            )
        }
        startupRows.append(
            makeSegmentedRow(
                title: "Terminal Identity ($TERM)",
                subtitle: "Advertised terminal capability string for new sessions",
                options: ["xterm-ghostty", "xterm-256color"],
                selectedIndex: v.termValue == "xterm-256color" ? 1 : 0
            ) { [weak self] idx in
                self?.settings.update { $0.termValue = idx == 1 ? "xterm-256color" : "xterm-ghostty" }
            }
        )

        addSubsectionHeading("Environment")
        addCard(groups: [
            (
                header: "Session Startup",
                rows: startupRows
            ),
            (
                header: "Terminal Behavior",
                rows: [
                    makeToggleRow(
                        title: "Shell Integration",
                        subtitle: "Report prompt boundaries (OSC 133) and working directory (OSC 7)",
                        helpTooltip: "Enables zero-polling CWD updates, prompt jump anchors, and smart autocomplete context.",
                        isOn: v.shellIntegration
                    ) { [weak self] on in
                        self?.settings.update { $0.shellIntegration = on }
                    },
                    makeToggleRow(
                        title: "Option Key as Alt",
                        subtitle: "Send Esc+ sequences when holding Option for readline/emacs navigation",
                        isOn: v.optionAsAlt
                    ) { [weak self] on in
                        self?.settings.update { $0.optionAsAlt = on }
                    },
                    makeSliderRow(
                        title: "Scrollback Limit",
                        subtitle: "Memory ceiling per tab for terminal scrollback buffer",
                        values: scrollbackOptions,
                        selectedValue: Double(v.scrollbackLimitMB),
                        formatValue: { "\(Int($0)) MB" }
                    ) { [weak self] val in
                        self?.settings.update { $0.scrollbackLimitMB = Int(val) }
                    },
                ]
            ),
        ])
    }

    // 3. CONTROLS (Faithfully mirrors Otty's screenshot with bespoke capsule controls!)
    private func buildControlsSection() {
        let v = settings.values
        addSubsectionHeading("Autocomplete")

        let dbUpdateButton = OttyCapsuleButton(
            title: completionDB.isUpdating ? "Updating…" : "Update Now",
            palette: palette,
            style: .secondary
        )
        dbUpdateButton.onClick = { [weak self] in
            guard let self else { return }
            Task { @MainActor in
                await self.completionDB.updateNow(
                    skipSecrets: self.settings.values.skipSecretsEnabled,
                    includeHistory: self.settings.values.onDeviceLearningEnabled
                )
            }
        }
        completionUpdateButton = dbUpdateButton

        let (dbRow, dbSubtitle) = makeControlRowWithSubtitleRef(
            title: "Completion Database",
            subtitle: completionDB.statusSummary,
            control: dbUpdateButton
        )
        completionStatusSubtitleLabel = dbSubtitle

        addCard(groups: [
            (
                header: "Suggestions",
                rows: [
                    makeCapsulePopUpRow(
                        title: "Accept Suggestion",
                        subtitle: "Accepts a single match or the selected candidate",
                        helpTooltip: "Choose which key commits the faded inline preview or the highlighted candidate from the panel.",
                        options: AcceptSuggestionKey.allCases.map(\.displayTitle),
                        selectedIndex: AcceptSuggestionKey.allCases.firstIndex(of: v.acceptSuggestionKey) ?? 0
                    ) { [weak self] idx in
                        self?.settings.update { $0.acceptSuggestionKey = AcceptSuggestionKey.allCases[idx] }
                    },
                    makeCapsulePopUpRow(
                        title: "Candidate Panel",
                        subtitle: "When to show the candidate panel",
                        options: CandidatePanelTrigger.allCases.map(\.displayTitle),
                        selectedIndex: CandidatePanelTrigger.allCases.firstIndex(of: v.candidatePanelTrigger) ?? 0
                    ) { [weak self] idx in
                        self?.settings.update { $0.candidatePanelTrigger = CandidatePanelTrigger.allCases[idx] }
                    },
                    makeToggleRow(
                        title: "Inline Suggestion",
                        subtitle: "A faded preview when one suggestion clearly leads",
                        isOn: v.inlineSuggestionEnabled
                    ) { [weak self] on in
                        self?.settings.update { $0.inlineSuggestionEnabled = on }
                    },
                    makeToggleRow(
                        title: "Tab to Resolve Paths",
                        subtitle: "Turns pinyin, romaji, and typos into the real path",
                        isOn: v.tabToResolvePaths
                    ) { [weak self] on in
                        self?.settings.update { $0.tabToResolvePaths = on }
                    },
                ]
            ),
            (
                header: "Learning",
                rows: [
                    makeToggleRow(
                        title: "On-device Learning",
                        subtitle: "Learns from what you run. Nothing leaves this device.",
                        helpTooltip: "Records safe commands locally at ~/.config/mewty/completions.json to rank your most-used workflows first.",
                        isOn: v.onDeviceLearningEnabled
                    ) { [weak self] on in
                        self?.settings.update { $0.onDeviceLearningEnabled = on }
                    },
                    makeToggleRow(
                        title: "Skip Secrets",
                        subtitle: "Never record a command that looks like a credential",
                        helpTooltip: "Automatically ignores API keys (sk-, ghp_, AKIA…), Bearer tokens, passwords, JWTs, and URL credentials.",
                        isOn: v.skipSecretsEnabled
                    ) { [weak self] on in
                        self?.settings.update { $0.skipSecretsEnabled = on }
                    },
                    dbRow,
                ]
            ),
        ])

        addSubsectionHeading("Input & Clipboard", topGap: true)
        addCard(groups: [
            (
                header: nil,
                rows: [
                    makeToggleRow(
                        title: "Copy on Select",
                        subtitle: "Automatically copy highlighted terminal text to the clipboard",
                        isOn: v.copyOnSelect
                    ) { [weak self] on in
                        self?.settings.update { $0.copyOnSelect = on }
                    },
                    makeToggleRow(
                        title: "Paste Protection",
                        subtitle: "Confirm before pasting multi-line or potentially unsafe commands",
                        isOn: v.pasteProtection
                    ) { [weak self] on in
                        self?.settings.update { $0.pasteProtection = on }
                    },
                ]
            ),
        ])
    }

    // 4. EDITOR
    private func buildEditorSection() {
        let v = settings.values
        let durations = [1.5, 2.2, 3.5]

        addSubsectionHeading("Files & Prompt Navigation")
        addCard(groups: [
            (
                header: "Workspace Integration",
                rows: [
                    makeCapsulePopUpRow(
                        title: "Preferred Editor",
                        subtitle: "Application launched when opening files or working directories",
                        options: ExternalEditorApp.allCases.map(\.displayTitle),
                        selectedIndex: ExternalEditorApp.allCases.firstIndex(of: v.externalEditor) ?? 0
                    ) { [weak self] idx in
                        self?.settings.update { $0.externalEditor = ExternalEditorApp.allCases[idx] }
                    },
                    makeSegmentedRow(
                        title: "Clicking a File in Info Panel",
                        subtitle: "Action performed on single-click in the right sidebar file list",
                        options: ["Copy Path", "Editor", "Finder"],
                        selectedIndex: FileClickBehavior.allCases.firstIndex(of: v.clickFileBehavior) ?? 0
                    ) { [weak self] idx in
                        self?.settings.update { $0.clickFileBehavior = FileClickBehavior.allCases[idx] }
                    },
                    makeSegmentedRow(
                        title: "Prompt Jump Highlight",
                        subtitle: "Duration matched scrollback text stays highlighted after jumping",
                        options: ["1.5 s", "2.2 s", "3.5 s"],
                        selectedIndex: durations.firstIndex(where: { abs($0 - v.promptJumpHighlightSeconds) < 0.1 }) ?? 1
                    ) { [weak self] idx in
                        self?.settings.update { $0.promptJumpHighlightSeconds = durations[idx] }
                    },
                ]
            ),
        ])
    }

    // 5. AGENTS
    private func buildAgentsSection() {
        let v = settings.values
        let agentKinds: [AgentKind] = [.claude, .codex, .pi, .agy]
        let claudeSettingsURL = ClaudeHookInstaller.settingsURL(claudeConfigDir: v.claudeConfigDir)
        let isClaudeHooksInstalled = ClaudeHookInstaller.isInstalled(settingsURL: claudeSettingsURL)
        let displayClaudeSettingsPath = claudeSettingsURL.path.replacingOccurrences(
            of: NSHomeDirectory(),
            with: "~"
        )
        let socketActive = FileManager.default.fileExists(atPath: HookSocketServer.defaultSocketPath())

        // Sleek 2-pill live health summary strip at top of Agents
        let summaryStack = NSStackView()
        summaryStack.orientation = .horizontal
        summaryStack.distribution = .fillEqually
        summaryStack.spacing = 12
        summaryStack.translatesAutoresizingMaskIntoConstraints = false

        summaryStack.addArrangedSubview(makeMetricStatusCard(
            title: "Claude Code Hooks",
            statusText: isClaudeHooksInstalled ? "Connected" : "Not Installed",
            detailText: isClaudeHooksInstalled ? displayClaudeSettingsPath : "Install for instant status",
            isHealthy: isClaudeHooksInstalled
        ))
        summaryStack.addArrangedSubview(makeMetricStatusCard(
            title: "Local Event Socket",
            statusText: socketActive ? "Listening" : "Inactive",
            detailText: "AF_UNIX zero-polling IPC",
            isHealthy: socketActive
        ))
        detailStack.addArrangedSubview(summaryStack)
        summaryStack.widthAnchor.constraint(equalTo: detailStack.widthAnchor).isActive = true
        detailStack.setCustomSpacing(20, after: summaryStack)

        let hookButton = OttyCapsuleButton(
            title: isClaudeHooksInstalled ? "Uninstall Hooks" : "Install Hooks",
            palette: palette,
            style: isClaudeHooksInstalled ? .destructive : .accent
        )
        hookButton.onClick = { [weak self] in
            guard let self else { return }
            let targetURL = ClaudeHookInstaller.settingsURL(claudeConfigDir: self.settings.values.claudeConfigDir)
            if ClaudeHookInstaller.isInstalled(settingsURL: targetURL) {
                ClaudeHookInstaller.uninstall(settingsURL: targetURL)
            } else {
                ClaudeHookInstaller.install(settingsURL: targetURL)
            }
            self.rebuildCurrentSection()
        }

        addSubsectionHeading("Coding Agents")
        addCard(groups: [
            (
                header: "Status & Attention",
                rows: [
                    makeSegmentedRow(
                        title: "Default Coding Agent",
                        subtitle: "Preferred agent CLI for quick agent tabs",
                        options: agentKinds.map { $0.displayName.capitalized },
                        selectedIndex: agentKinds.firstIndex(of: v.resolvedDefaultAgent) ?? 0
                    ) { [weak self] idx in
                        self?.settings.update { $0.defaultAgent = agentKinds[idx].rawValue }
                    },
                    makeToggleRow(
                        title: "Prevent Sleep While Processing",
                        subtitle: "Keep Mac awake automatically while any coding agent tab is running",
                        helpTooltip: "Holds a lightweight macOS idleSystemSleepDisabled activity assertion strictly while an agent tab is active.",
                        isOn: v.preventSleepWhileProcessing
                    ) { [weak self] on in
                        self?.settings.update { $0.preventSleepWhileProcessing = on }
                        self?.tabStore?.syncSleepPrevention()
                    },
                    makeToggleRow(
                        title: "Notify When Waiting for Input",
                        subtitle: "Play alert sound and bounce dock icon when a background agent needs approval",
                        isOn: v.notifyWhenWaitingInput
                    ) { [weak self] on in
                        self?.settings.update { $0.notifyWhenWaitingInput = on }
                    },
                    makeToggleRow(
                        title: "Auto-Discover Agent Transcripts",
                        subtitle: "Tail local Claude / Pi JSONL transcripts via kqueue for the Prompts quick-jump panel",
                        isOn: v.autoDiscoverTranscriptPrompts
                    ) { [weak self] on in
                        self?.settings.update { $0.autoDiscoverTranscriptPrompts = on }
                    },
                ]
            ),
            (
                header: "Hooks & Config Homes",
                rows: [
                    makeControlRow(
                        title: "Claude Code Lifecycle Hooks",
                        subtitle: isClaudeHooksInstalled
                            ? "Installed in \(displayClaudeSettingsPath) for sub-millisecond state sync"
                            : "Install hooks in \(displayClaudeSettingsPath) for instant waiting_input, prompt history, and subagent updates",
                        control: hookButton
                    ),
                    makeControlRow(
                        title: "CLAUDE_CONFIG_DIR",
                        subtitle: "Optional custom configuration directory passed to new sessions",
                        control: OttyTextInputView(
                            value: v.claudeConfigDir,
                            placeholder: "~/.claude",
                            width: 196,
                            palette: palette
                        ) { [weak self] val in
                            self?.settings.update { $0.claudeConfigDir = val }
                            self?.rebuildCurrentSection()
                        }
                    ),
                    makeControlRow(
                        title: "CODEX_HOME",
                        subtitle: "Optional custom Codex home directory passed to new sessions",
                        control: OttyTextInputView(
                            value: v.codexHomeDir,
                            placeholder: "~/.codex",
                            width: 196,
                            palette: palette
                        ) { [weak self] val in
                            self?.settings.update { $0.codexHomeDir = val }
                        }
                    ),
                ]
            ),
        ])
    }

    // 6. VIEW
    private func buildViewSection() {
        let v = settings.values
        let sidebarWidths: [Double] = [168, 176, 188, 200, 216, 228, 240]
        let detailsWidths: [Double] = [200, 220, 240, 260, 280, 300]

        addSubsectionHeading("Workspace Chrome")
        addCard(groups: [
            (
                header: "Sidebars",
                rows: [
                    makeToggleRow(
                        title: "Show Left Tabs Rail on Launch",
                        subtitle: "Start new windows with the conversation tabs rail visible (⌘\\)",
                        isOn: v.showSidebarOnLaunch
                    ) { [weak self] on in
                        self?.settings.update { $0.showSidebarOnLaunch = on }
                    },
                    makeToggleRow(
                        title: "Show Right Details Panel on Launch",
                        subtitle: "Start new windows with Info & Prompts panel expanded (⌘⇧R)",
                        isOn: v.showDetailsPanelOnLaunch
                    ) { [weak self] on in
                        self?.settings.update { $0.showDetailsPanelOnLaunch = on }
                    },
                    makeSliderRow(
                        title: "Left Sidebar Width",
                        subtitle: "Width of the collapsible conversation tabs rail",
                        values: sidebarWidths,
                        selectedValue: v.sidebarWidth,
                        formatValue: { "\(Int($0)) pt" }
                    ) { [weak self] val in
                        self?.settings.update { $0.sidebarWidth = val }
                    },
                    makeSliderRow(
                        title: "Details Panel Width",
                        subtitle: "Width of the right-hand Info & Prompts inspector",
                        values: detailsWidths,
                        selectedValue: v.detailsPanelWidth,
                        formatValue: { "\(Int($0)) pt" }
                    ) { [weak self] val in
                        self?.settings.update { $0.detailsPanelWidth = val }
                    },
                ]
            ),
            (
                header: "Tabs",
                rows: [
                    makeToggleRow(
                        title: "Show Tab Shortcut Numbers",
                        subtitle: "Display 1–9 index badges on the right side of each tab row",
                        isOn: v.showTabShortcutNumbers
                    ) { [weak self] on in
                        self?.settings.update { $0.showTabShortcutNumbers = on }
                    },
                    makeToggleRow(
                        title: "Programs Can Set the Title",
                        subtitle: "Allow shell programs (OSC 2) to override the Git project name in tabs (coding agent titles always sync)",
                        isOn: v.allowProgramsToSetTitle
                    ) { [weak self] on in
                        self?.settings.update { $0.allowProgramsToSetTitle = on }
                    },
                    makeSegmentedRow(
                        title: "Status Indicator Style",
                        subtitle: "How running and waiting-for-input agents are highlighted in the tab rail",
                        options: ["Glow Dot", "Minimal", "Accent Bar"],
                        selectedIndex: TabStatusIndicatorStyle.allCases.firstIndex(of: v.statusIndicatorStyle) ?? 0
                    ) { [weak self] idx in
                        self?.settings.update { $0.statusIndicatorStyle = TabStatusIndicatorStyle.allCases[idx] }
                    },
                ]
            ),
        ])
    }

    // 7. APPEARANCE (Themes Swatches + Live Terminal Preview + Typography & Cursor)
    private func buildAppearanceSection(theme: MewtyTheme) {
        let v = settings.values

        // Themes Section (All 25 local Otty swatch cards!)
        addSubsectionHeading("Themes")
        let themesCard = makeCardContainer()
        let swatchGrid = ThemeSwatchGridView(themeManager: themeManager)
        themeSwatchGrid = swatchGrid
        themesCard.addSubview(swatchGrid)
        NSLayoutConstraint.activate([
            swatchGrid.topAnchor.constraint(equalTo: themesCard.topAnchor),
            swatchGrid.leadingAnchor.constraint(equalTo: themesCard.leadingAnchor),
            swatchGrid.trailingAnchor.constraint(equalTo: themesCard.trailingAnchor),
            swatchGrid.bottomAnchor.constraint(equalTo: themesCard.bottomAnchor),
        ])
        detailStack.addArrangedSubview(themesCard)
        themesCard.widthAnchor.constraint(equalTo: detailStack.widthAnchor).isActive = true

        // Typography & Terminal Section with Live Preview Banner!
        let fontSizes: [Double] = [11, 12, 13, 14, 15, 16, 17, 18, 20]
        let paddings: [Double] = [0, 4, 6, 8, 10, 12, 14, 18]
        let opacities: [Double] = [70, 75, 80, 85, 90, 95, 100]

        addSubsectionHeading("Typography & Terminal", topGap: true)

        let previewWrapper = NSView()
        previewWrapper.translatesAutoresizingMaskIntoConstraints = false
        let preview = OttyTypographyPreviewView(theme: theme, settingsValues: v, palette: palette)
        typographyPreviewView = preview
        previewWrapper.addSubview(preview)
        NSLayoutConstraint.activate([
            preview.topAnchor.constraint(equalTo: previewWrapper.topAnchor, constant: 16),
            preview.bottomAnchor.constraint(equalTo: previewWrapper.bottomAnchor, constant: -10),
            preview.leadingAnchor.constraint(equalTo: previewWrapper.leadingAnchor, constant: 20),
            preview.trailingAnchor.constraint(equalTo: previewWrapper.trailingAnchor, constant: -20),
        ])

        let refreshPreview: () -> Void = { [weak self] in
            guard let self else { return }
            self.typographyPreviewView?.update(
                theme: self.themeManager.activeTheme,
                settingsValues: self.settings.values,
                palette: self.palette
            )
        }

        addCard(
            headerAccessory: previewWrapper,
            groups: [
                (
                    header: "Font",
                    rows: [
                        makeControlRow(
                            title: "Font Family",
                            subtitle: "Monospace font family for terminal cells (blank = Ghostty default)",
                            control: OttyTextInputView(
                                value: v.fontFamily,
                                placeholder: "JetBrains Mono",
                                width: 196,
                                palette: palette
                            ) { [weak self] val in
                                self?.settings.update { $0.fontFamily = val }
                                refreshPreview()
                            }
                        ),
                        makeSliderRow(
                            title: "Font Size",
                            subtitle: "Live terminal font size in points",
                            values: fontSizes,
                            selectedValue: v.fontSize,
                            formatValue: { "\(Int($0)) pt" }
                        ) { [weak self] val in
                            self?.settings.update { $0.fontSize = val }
                            refreshPreview()
                        },
                        makeToggleRow(
                            title: "Font Thicken",
                            subtitle: "Draw slightly heavier glyph strokes on Retina displays",
                            isOn: v.fontThicken
                        ) { [weak self] on in
                            self?.settings.update { $0.fontThicken = on }
                            refreshPreview()
                        },
                    ]
                ),
                (
                    header: "Cursor & Spacing",
                    rows: [
                        makeSegmentedRow(
                            title: "Cursor Style",
                            subtitle: "Terminal text cursor shape",
                            options: MewtyCursorStyle.allCases.map(\.displayTitle),
                            selectedIndex: MewtyCursorStyle.allCases.firstIndex(of: v.cursorStyle) ?? 0
                        ) { [weak self] idx in
                            self?.settings.update { $0.cursorStyle = MewtyCursorStyle.allCases[idx] }
                            refreshPreview()
                        },
                        makeToggleRow(
                            title: "Cursor Blink",
                            subtitle: "Blink the cursor when the terminal window is focused",
                            isOn: v.cursorBlink
                        ) { [weak self] on in
                            self?.settings.update { $0.cursorBlink = on }
                        },
                        makeSliderRow(
                            title: "Horizontal Padding",
                            subtitle: "Left and right breathing room around the terminal grid",
                            values: paddings,
                            selectedValue: Double(v.windowPaddingX),
                            formatValue: { "\(Int($0)) pt" }
                        ) { [weak self] val in
                            self?.settings.update { $0.windowPaddingX = Int(val) }
                            refreshPreview()
                        },
                        makeSliderRow(
                            title: "Vertical Padding",
                            subtitle: "Top and bottom breathing room around the terminal grid",
                            values: paddings,
                            selectedValue: Double(v.windowPaddingY),
                            formatValue: { "\(Int($0)) pt" }
                        ) { [weak self] val in
                            self?.settings.update { $0.windowPaddingY = Int(val) }
                            refreshPreview()
                        },
                        makeSliderRow(
                            title: "Background Opacity",
                            subtitle: "Applies to opaque themes (glass themes use native translucency)",
                            values: opacities,
                            selectedValue: Double(v.backgroundOpacityPercent),
                            formatValue: { "\(Int($0))%" }
                        ) { [weak self] val in
                            self?.settings.update { $0.backgroundOpacityPercent = Int(val) }
                            refreshPreview()
                        },
                    ]
                ),
            ]
        )
    }

    // 8. RECIPES
    private func buildRecipesSection() {
        recipeStore.reload()

        let saveButton = OttyCapsuleButton(title: "Save Snapshot", palette: palette, style: .accent)
        saveButton.onClick = { [weak self] in
            self?.promptSaveRecipe()
        }

        let quickAgentPairButton = OttyCapsuleButton(title: "Launch", palette: palette, style: .secondary)
        quickAgentPairButton.onClick = { [weak self] in
            guard let self, let store = self.tabStore else { return }
            let cwd = store.activeSession?.resolvedWorkingDirectory ?? NSHomeDirectory()
            let defaultAgent = self.settings.values.resolvedDefaultAgent
            let starter = MewtyRecipe(
                name: "Agent + Shell",
                tabs: [
                    RecipeTabItem(workingDirectory: cwd, agentKind: defaultAgent),
                    RecipeTabItem(workingDirectory: cwd, agentKind: .shell),
                ]
            )
            store.launchRecipe(starter)
        }

        addSubsectionHeading("Workspace Snapshots")

        var savedRows: [NSView] = []
        if recipeStore.recipes.isEmpty {
            let emptyRow = NSView()
            emptyRow.translatesAutoresizingMaskIntoConstraints = false
            let emptyLabel = NSTextField(labelWithString: "No saved recipes yet — capture your current tabs above to relaunch anytime.")
            emptyLabel.font = NSFont.systemFont(ofSize: 12.5, weight: .regular)
            emptyLabel.textColor = palette.secondaryText.nsColor
            emptyLabel.translatesAutoresizingMaskIntoConstraints = false
            emptyRow.addSubview(emptyLabel)
            NSLayoutConstraint.activate([
                emptyRow.heightAnchor.constraint(equalToConstant: 56),
                emptyLabel.leadingAnchor.constraint(equalTo: emptyRow.leadingAnchor, constant: 20),
                emptyLabel.trailingAnchor.constraint(equalTo: emptyRow.trailingAnchor, constant: -20),
                emptyLabel.centerYAnchor.constraint(equalTo: emptyRow.centerYAnchor),
            ])
            savedRows.append(emptyRow)
        } else {
            for recipe in recipeStore.recipes {
                let actionsStack = NSStackView()
                actionsStack.orientation = .horizontal
                actionsStack.alignment = .centerY
                actionsStack.spacing = 8
                actionsStack.translatesAutoresizingMaskIntoConstraints = false

                let launchBtn = OttyCapsuleButton(title: "Launch", palette: palette, style: .secondary)
                launchBtn.onClick = { [weak self] in
                    self?.tabStore?.launchRecipe(recipe)
                }
                let deleteBtn = OttyCapsuleButton(title: "Delete", palette: palette, style: .destructive)
                deleteBtn.onClick = { [weak self] in
                    self?.recipeStore.deleteRecipe(id: recipe.id)
                    self?.rebuildCurrentSection()
                }
                actionsStack.addArrangedSubview(launchBtn)
                actionsStack.addArrangedSubview(deleteBtn)

                savedRows.append(
                    makeControlRow(
                        title: recipe.name,
                        subtitle: recipe.summary,
                        control: actionsStack
                    )
                )
            }
        }

        addCard(groups: [
            (
                header: "Quick Actions",
                rows: [
                    makeControlRow(
                        title: "Save Current Tabs as Recipe",
                        subtitle: "Capture open tabs, working directories, and active coding agents",
                        control: saveButton
                    ),
                    makeControlRow(
                        title: "Quick Starter: \(settings.values.resolvedDefaultAgent.displayName.capitalized) + Shell",
                        subtitle: "Opens an agent tab alongside a shell tab in your active working directory",
                        control: quickAgentPairButton
                    ),
                ]
            ),
            (
                header: "Saved Recipes",
                rows: savedRows
            ),
        ])
    }

    private func promptSaveRecipe() {
        guard let store = tabStore, !store.snapshots.isEmpty else { return }
        let alert = NSAlert()
        alert.messageText = "Save Workspace Recipe"
        alert.informativeText = "Save \(store.snapshots.count) open tab(s) so you can relaunch this workspace anytime."
        alert.addButton(withTitle: "Save")
        alert.addButton(withTitle: "Cancel")

        let input = NSTextField(frame: NSRect(x: 0, y: 0, width: 260, height: 24))
        input.placeholderString = "e.g. Mewty Dev"
        input.stringValue = store.activeSession?.projectName ?? "Workspace"
        alert.accessoryView = input

        if alert.runModal() == .alertFirstButtonReturn {
            _ = recipeStore.saveRecipe(name: input.stringValue, snapshots: store.snapshots)
            rebuildCurrentSection()
        }
    }

    // 9. KEY BINDINGS
    private func buildKeyBindingsSection() {
        let defaultAgentName = settings.values.resolvedDefaultAgent.displayName.capitalized
        let bindings: [(group: String, items: [(String, String, String)])] = [
            (
                "Tabs & Navigation (Ghostty-Aligned)",
                [
                    ("Command Palette & Quick Switcher", "Fuzzy search tabs, subagents, launch agents & commands (! waiting · > commands)", "⌘⇧P"),
                    ("New Tab", "Open a new shell tab", "⌘T"),
                    ("New Default Agent Tab", "Launch a new \(defaultAgentName) coding agent tab", "⌘⇧T"),
                    ("Close Tab / Close Window", "Close active tab or entire window", "⌘W / ⌘⇧W"),
                    ("Switch Tab 1–8", "Jump directly to tab 1 through 8", "⌘1 – ⌘8"),
                    ("Last Tab", "Jump directly to the last tab (Ghostty last_tab)", "⌘9"),
                    ("Previous / Next Tab", "Cycle tabs (supports both Ghostty bindings)", "⌘⇧[ / ⌘⇧]"),
                    ("Cycle Tabs (Control+Tab)", "Cycle next or previous tab", "⌃⇥ / ⌃⇧⇥"),
                    ("Next Waiting Tab", "Jump to the next tab or subagent waiting for input", "⌘⇧U"),
                ]
            ),
            (
                "Terminal & Ghostty Native",
                [
                    ("Clear Screen", "Ghostty native clear_screen on active surface", "⌘K"),
                    ("Font Size Zoom", "Increase, decrease, or reset terminal font size", "⌘+ / ⌘- / ⌘0"),
                    ("Jump to Prompt", "Navigate previous or next shell prompt (OSC 133)", "⌘↑ / ⌘↓"),
                    ("Reload Configuration", "Hot-reload Ghostty config, Mewty settings & themes", "⌘⇧,"),
                    ("Toggle Full Screen", "Enter or exit native macOS full screen", "⌘⌃F"),
                ]
            ),
            (
                "Panels & Settings",
                [
                    ("Toggle Left Sidebar", "Show or hide the conversation tabs rail", "⌘\\"),
                    ("Toggle Subagent Tree", "Expand or collapse subagents under the active tab", "⌘⇧E"),
                    ("Toggle Inbox", "Filter tabs needing attention or actively running", "⌘⇧I"),
                    ("Toggle Details Panel", "Show or hide right-side Info & Prompts inspector", "⌘⇧R"),
                    ("Open Settings", "Open this Settings window", "⌘,"),
                ]
            ),
            (
                "Shell Autocomplete",
                [
                    ("Accept Suggestion", "Insert faded inline ghost text or selected candidate", settings.values.acceptSuggestionKey.displayTitle),
                    ("Accept Next Word", "Accept only the next word chunk of the inline preview", "⌥→"),
                    ("Candidate Panel", "Open ranked command and path suggestions", settings.values.candidatePanelTrigger.displayTitle),
                    ("Resolve Path (Pinyin / Typo)", "Resolve non-literal path when enabled", "Tab"),
                ]
            ),
        ]

        addSubsectionHeading("Shortcuts")
        addCard(
            groups: bindings.map { group in
                (
                    header: group.group,
                    rows: group.items.map { item in
                        makeControlRow(
                            title: item.0,
                            subtitle: item.1,
                            control: OttyKeycapGroupView(shortcut: item.2, palette: palette)
                        )
                    }
                )
            }
        )
    }

    // 10. ADVANCED
    private func buildAdvancedSection() {
        let revealConfigBtn = OttyCapsuleButton(title: "Reveal", palette: palette, style: .secondary)
        revealConfigBtn.onClick = { [weak self] in
            guard let self else { return }
            self.settings.ensureConfigFileExists()
            NSWorkspace.shared.activateFileViewerSelecting([self.settings.configFileURL])
        }

        let openThemesBtn = OttyCapsuleButton(title: "Open Folder", palette: palette, style: .secondary)
        openThemesBtn.onClick = {
            let fm = FileManager.default
            let home = fm.homeDirectoryForCurrentUser
            let ottyDir = home.appendingPathComponent(".config/otty/themes", isDirectory: true)
            if fm.fileExists(atPath: ottyDir.path) {
                NSWorkspace.shared.open(ottyDir)
            } else {
                let mewtyDir = home.appendingPathComponent(".config/mewty/themes", isDirectory: true)
                try? fm.createDirectory(at: mewtyDir, withIntermediateDirectories: true)
                NSWorkspace.shared.open(mewtyDir)
            }
        }

        let clearHistoryBtn = OttyCapsuleButton(title: "Clear", palette: palette, style: .destructive)
        clearHistoryBtn.onClick = { [weak self] in
            self?.completionDB.clearLearnedHistory()
            self?.rebuildCurrentSection()
        }

        let resetBtn = OttyCapsuleButton(title: "Reset Defaults", palette: palette, style: .destructive)
        resetBtn.onClick = { [weak self] in
            let alert = NSAlert()
            alert.messageText = "Reset All Settings?"
            alert.informativeText = "Restores all Mewty preferences to their default values. Your Otty themes and saved recipes will not be deleted."
            alert.addButton(withTitle: "Reset")
            alert.addButton(withTitle: "Cancel")
            if alert.runModal() == .alertFirstButtonReturn {
                self?.settings.resetToDefaults()
                self?.rebuildCurrentSection()
            }
        }

        let socketPath = HookSocketServer.defaultSocketPath()
        let socketActive = FileManager.default.fileExists(atPath: socketPath)

        addSubsectionHeading("Files & Diagnostics")
        addCard(groups: [
            (
                header: "Configuration & Storage",
                rows: [
                    makeControlRow(
                        title: "Mewty Settings File",
                        subtitle: "~/.config/mewty/settings.json",
                        control: revealConfigBtn
                    ),
                    makeControlRow(
                        title: "Otty Themes Directory",
                        subtitle: "~/.config/otty/themes/ (\(themeManager.themes.count) themes loaded)",
                        control: openThemesBtn
                    ),
                    makeControlRow(
                        title: "Local Hook Socket",
                        subtitle: socketPath,
                        control: makeStatusPill(text: socketActive ? "Listening" : "Offline", active: socketActive)
                    ),
                ]
            ),
            (
                header: "Maintenance",
                rows: [
                    makeControlRow(
                        title: "Clear Learned Completions",
                        subtitle: completionDB.statusSummary,
                        control: clearHistoryBtn
                    ),
                    makeControlRow(
                        title: "Reset All Settings",
                        subtitle: "Restore default values across all settings categories",
                        control: resetBtn
                    ),
                ]
            ),
        ])
    }

    // MARK: - Card, Metric & Row Builders (Refined Otty Design Language)

    private func addSubsectionHeading(_ text: String, topGap: Bool = false) {
        if topGap, let last = detailStack.arrangedSubviews.last {
            detailStack.setCustomSpacing(24, after: last)
        }
        let label = NSTextField(labelWithString: text)
        label.font = NSFont.systemFont(ofSize: 14, weight: .semibold)
        label.textColor = palette.primaryText.withAlpha(0.92).nsColor
        label.translatesAutoresizingMaskIntoConstraints = false
        detailStack.addArrangedSubview(label)
        detailStack.setCustomSpacing(10, after: label)
    }

    private func makeCardContainer() -> NSView {
        let card = NSView()
        card.wantsLayer = true
        card.layer?.cornerRadius = 14
        card.layer?.backgroundColor = palette.cardSurface.cgColor
        card.layer?.borderWidth = 0.75
        card.layer?.borderColor = palette.cardBorder.cgColor
        if !palette.isDark {
            card.layer?.shadowColor = NSColor.black.cgColor
            card.layer?.shadowOpacity = 0.045
            card.layer?.shadowRadius = 8
            card.layer?.shadowOffset = CGSize(width: 0, height: -2)
        }
        card.translatesAutoresizingMaskIntoConstraints = false
        return card
    }

    private func makeMetricStatusCard(title: String, statusText: String, detailText: String, isHealthy: Bool) -> NSView {
        let card = makeCardContainer()

        let dot = NSView()
        dot.wantsLayer = true
        dot.layer?.cornerRadius = 4
        let dotColor = isHealthy ? palette.success : palette.tertiaryText
        dot.layer?.backgroundColor = dotColor.cgColor
        if isHealthy {
            dot.layer?.shadowColor = dotColor.cgColor
            dot.layer?.shadowOpacity = 0.65
            dot.layer?.shadowRadius = 4
            dot.layer?.shadowOffset = .zero
        }
        dot.translatesAutoresizingMaskIntoConstraints = false

        let statusLabel = NSTextField(labelWithString: statusText)
        statusLabel.font = NSFont.systemFont(ofSize: 11.5, weight: .semibold)
        statusLabel.textColor = (isHealthy ? palette.success : palette.secondaryText).nsColor
        statusLabel.translatesAutoresizingMaskIntoConstraints = false

        let titleLabel = NSTextField(labelWithString: title)
        titleLabel.font = NSFont.systemFont(ofSize: 13.5, weight: .semibold)
        titleLabel.textColor = palette.primaryText.nsColor
        titleLabel.translatesAutoresizingMaskIntoConstraints = false

        let detailLabel = NSTextField(labelWithString: detailText)
        detailLabel.font = NSFont.systemFont(ofSize: 11.5, weight: .regular)
        detailLabel.textColor = palette.secondaryText.nsColor
        detailLabel.lineBreakMode = .byTruncatingMiddle
        detailLabel.translatesAutoresizingMaskIntoConstraints = false

        card.addSubview(titleLabel)
        card.addSubview(dot)
        card.addSubview(statusLabel)
        card.addSubview(detailLabel)

        NSLayoutConstraint.activate([
            card.heightAnchor.constraint(equalToConstant: 72),

            titleLabel.topAnchor.constraint(equalTo: card.topAnchor, constant: 14),
            titleLabel.leadingAnchor.constraint(equalTo: card.leadingAnchor, constant: 18),
            titleLabel.trailingAnchor.constraint(lessThanOrEqualTo: dot.leadingAnchor, constant: -10),

            statusLabel.trailingAnchor.constraint(equalTo: card.trailingAnchor, constant: -18),
            statusLabel.centerYAnchor.constraint(equalTo: titleLabel.centerYAnchor),

            dot.trailingAnchor.constraint(equalTo: statusLabel.leadingAnchor, constant: -6),
            dot.centerYAnchor.constraint(equalTo: statusLabel.centerYAnchor),
            dot.widthAnchor.constraint(equalToConstant: 8),
            dot.heightAnchor.constraint(equalToConstant: 8),

            detailLabel.topAnchor.constraint(equalTo: titleLabel.bottomAnchor, constant: 5),
            detailLabel.leadingAnchor.constraint(equalTo: titleLabel.leadingAnchor),
            detailLabel.trailingAnchor.constraint(equalTo: card.trailingAnchor, constant: -18),
        ])

        return card
    }

    private func addCard(
        headerAccessory: NSView? = nil,
        groups: [(header: String?, rows: [NSView])]
    ) {
        let card = makeCardContainer()
        let stack = NSStackView()
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 0
        stack.translatesAutoresizingMaskIntoConstraints = false
        card.addSubview(stack)

        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: card.topAnchor, constant: 4),
            stack.leadingAnchor.constraint(equalTo: card.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: card.trailingAnchor),
            stack.bottomAnchor.constraint(equalTo: card.bottomAnchor, constant: -4),
        ])

        if let headerAccessory {
            stack.addArrangedSubview(headerAccessory)
            headerAccessory.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
            let divider = makeInsetDivider()
            stack.addArrangedSubview(divider)
            divider.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
        }

        for (groupIdx, group) in groups.enumerated() {
            if groupIdx > 0 {
                let divider = makeInsetDivider(topSpacing: 6, bottomSpacing: 4)
                stack.addArrangedSubview(divider)
                divider.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
            }
            if let headerText = group.header {
                let headerContainer = NSView()
                headerContainer.translatesAutoresizingMaskIntoConstraints = false
                let headerLabel = NSTextField(labelWithString: headerText)
                headerLabel.font = NSFont.systemFont(ofSize: 12.5, weight: .medium)
                headerLabel.textColor = palette.groupHeaderText.nsColor
                headerLabel.translatesAutoresizingMaskIntoConstraints = false
                headerContainer.addSubview(headerLabel)
                NSLayoutConstraint.activate([
                    headerContainer.heightAnchor.constraint(equalToConstant: 36),
                    headerLabel.leadingAnchor.constraint(equalTo: headerContainer.leadingAnchor, constant: 20),
                    headerLabel.bottomAnchor.constraint(equalTo: headerContainer.bottomAnchor, constant: -4),
                ])
                stack.addArrangedSubview(headerContainer)
                headerContainer.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
            }

            for (rowIdx, row) in group.rows.enumerated() {
                if rowIdx > 0 {
                    let divider = makeInsetDivider()
                    stack.addArrangedSubview(divider)
                    divider.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
                }
                stack.addArrangedSubview(row)
                row.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
            }
        }

        detailStack.addArrangedSubview(card)
        card.widthAnchor.constraint(equalTo: detailStack.widthAnchor).isActive = true
    }

    private func makeInsetDivider(topSpacing: CGFloat = 0, bottomSpacing: CGFloat = 0) -> NSView {
        let wrapper = NSView()
        wrapper.translatesAutoresizingMaskIntoConstraints = false
        let line = NSView()
        line.wantsLayer = true
        line.layer?.backgroundColor = palette.divider.cgColor
        line.translatesAutoresizingMaskIntoConstraints = false
        wrapper.addSubview(line)
        NSLayoutConstraint.activate([
            wrapper.heightAnchor.constraint(equalToConstant: 1 + topSpacing + bottomSpacing),
            line.topAnchor.constraint(equalTo: wrapper.topAnchor, constant: topSpacing),
            line.heightAnchor.constraint(equalToConstant: 1),
            line.leadingAnchor.constraint(equalTo: wrapper.leadingAnchor, constant: 20),
            line.trailingAnchor.constraint(equalTo: wrapper.trailingAnchor, constant: -20),
        ])
        return wrapper
    }

    private func makeToggleRow(
        title: String,
        subtitle: String,
        helpTooltip: String? = nil,
        isOn: Bool,
        onToggle: @escaping (Bool) -> Void
    ) -> NSView {
        let toggle = OttySwitch(isOn: isOn, onToggle: onToggle)
        return makeControlRow(title: title, subtitle: subtitle, helpTooltip: helpTooltip, control: toggle)
    }

    private func makeCapsulePopUpRow(
        title: String,
        subtitle: String,
        helpTooltip: String? = nil,
        options: [String],
        selectedIndex: Int,
        onSelectIndex: @escaping (Int) -> Void
    ) -> NSView {
        let popup = OttyCapsulePopUpView(
            titles: options,
            selectedIndex: selectedIndex,
            palette: palette,
            onSelectIndex: onSelectIndex
        )
        return makeControlRow(title: title, subtitle: subtitle, helpTooltip: helpTooltip, control: popup)
    }

    private func makeSegmentedRow(
        title: String,
        subtitle: String,
        helpTooltip: String? = nil,
        options: [String],
        selectedIndex: Int,
        onSelectIndex: @escaping (Int) -> Void
    ) -> NSView {
        let seg = OttySegmentedControl(
            titles: options,
            selectedIndex: selectedIndex,
            palette: palette,
            onSelectIndex: onSelectIndex
        )
        return makeControlRow(title: title, subtitle: subtitle, helpTooltip: helpTooltip, control: seg)
    }

    private func makeSliderRow(
        title: String,
        subtitle: String,
        helpTooltip: String? = nil,
        values: [Double],
        selectedValue: Double,
        formatValue: @escaping (Double) -> String,
        onChange: @escaping (Double) -> Void
    ) -> NSView {
        let slider = OttySteppedSliderControl(
            values: values,
            selectedValue: selectedValue,
            formatValue: formatValue,
            palette: palette,
            onChange: onChange
        )
        return makeControlRow(title: title, subtitle: subtitle, helpTooltip: helpTooltip, control: slider)
    }

    private func makeStatusPill(text: String, active: Bool) -> NSView {
        let pill = NSView()
        pill.wantsLayer = true
        pill.layer?.cornerRadius = 12
        let tint = active ? palette.success : palette.tertiaryText
        pill.layer?.backgroundColor = tint.withAlpha(palette.isDark ? 0.16 : 0.12).cgColor
        pill.layer?.borderWidth = 0.5
        pill.layer?.borderColor = tint.withAlpha(0.28).cgColor
        pill.translatesAutoresizingMaskIntoConstraints = false

        let dot = NSView()
        dot.wantsLayer = true
        dot.layer?.cornerRadius = 3
        dot.layer?.backgroundColor = tint.cgColor
        dot.translatesAutoresizingMaskIntoConstraints = false

        let label = NSTextField(labelWithString: text)
        label.font = NSFont.systemFont(ofSize: 11.5, weight: .semibold)
        label.textColor = tint.nsColor
        label.translatesAutoresizingMaskIntoConstraints = false

        pill.addSubview(dot)
        pill.addSubview(label)
        NSLayoutConstraint.activate([
            pill.heightAnchor.constraint(equalToConstant: 24),
            dot.leadingAnchor.constraint(equalTo: pill.leadingAnchor, constant: 10),
            dot.centerYAnchor.constraint(equalTo: pill.centerYAnchor),
            dot.widthAnchor.constraint(equalToConstant: 6),
            dot.heightAnchor.constraint(equalToConstant: 6),
            label.leadingAnchor.constraint(equalTo: dot.trailingAnchor, constant: 6),
            label.trailingAnchor.constraint(equalTo: pill.trailingAnchor, constant: -11),
            label.centerYAnchor.constraint(equalTo: pill.centerYAnchor),
        ])
        return pill
    }

    private func makeControlRow(
        title: String,
        subtitle: String,
        helpTooltip: String? = nil,
        control: NSView
    ) -> NSView {
        makeControlRowWithSubtitleRef(
            title: title,
            subtitle: subtitle,
            helpTooltip: helpTooltip,
            control: control
        ).row
    }

    private func makeControlRowWithSubtitleRef(
        title: String,
        subtitle: String,
        helpTooltip: String? = nil,
        control: NSView
    ) -> (row: NSView, subtitleLabel: NSTextField) {
        let isMatch = rowMatchesSearch(title: title, subtitle: subtitle)
        let row = SettingsRowContainerView(palette: palette, isSearchMatch: isMatch)

        let titleRow = NSStackView()
        titleRow.orientation = .horizontal
        titleRow.alignment = .centerY
        titleRow.spacing = 6
        titleRow.translatesAutoresizingMaskIntoConstraints = false

        let titleLabel = NSTextField(labelWithString: title)
        titleLabel.font = NSFont.systemFont(ofSize: 13.5, weight: .regular)
        titleLabel.textColor = palette.primaryText.nsColor
        titleLabel.lineBreakMode = .byTruncatingTail
        titleLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        titleLabel.translatesAutoresizingMaskIntoConstraints = false
        titleRow.addArrangedSubview(titleLabel)

        if let helpTooltip {
            let helpBtn = OttyHelpBadgeButton(helpText: helpTooltip, palette: palette)
            titleRow.addArrangedSubview(helpBtn)
        }

        let subtitleLabel = NSTextField(wrappingLabelWithString: subtitle)
        subtitleLabel.font = NSFont.systemFont(ofSize: 12, weight: .regular)
        subtitleLabel.textColor = palette.secondaryText.nsColor
        subtitleLabel.maximumNumberOfLines = 2
        subtitleLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        subtitleLabel.translatesAutoresizingMaskIntoConstraints = false

        control.translatesAutoresizingMaskIntoConstraints = false
        control.setContentHuggingPriority(.required, for: .horizontal)
        control.setContentCompressionResistancePriority(.required, for: .horizontal)

        row.addSubview(titleRow)
        row.addSubview(subtitleLabel)
        row.addSubview(control)

        NSLayoutConstraint.activate([
            row.heightAnchor.constraint(greaterThanOrEqualToConstant: 62),

            titleRow.topAnchor.constraint(equalTo: row.topAnchor, constant: 13),
            titleRow.leadingAnchor.constraint(equalTo: row.leadingAnchor, constant: 20),
            titleRow.trailingAnchor.constraint(lessThanOrEqualTo: control.leadingAnchor, constant: -20),

            subtitleLabel.topAnchor.constraint(equalTo: titleRow.bottomAnchor, constant: 3),
            subtitleLabel.leadingAnchor.constraint(equalTo: row.leadingAnchor, constant: 20),
            subtitleLabel.trailingAnchor.constraint(lessThanOrEqualTo: control.leadingAnchor, constant: -20),
            subtitleLabel.bottomAnchor.constraint(equalTo: row.bottomAnchor, constant: -13),

            control.trailingAnchor.constraint(equalTo: row.trailingAnchor, constant: -20),
            control.centerYAnchor.constraint(equalTo: row.centerYAnchor),
        ])

        return (row, subtitleLabel)
    }
}
