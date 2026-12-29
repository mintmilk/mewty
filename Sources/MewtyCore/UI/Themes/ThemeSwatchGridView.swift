import AppKit
import Foundation
import QuartzCore

/// Embeddable theme swatch gallery mounted inside Settings -> Appearance.
///
/// Features:
/// - Reusable card pool cached by `theme.id` so switching themes, filtering, or resizing
///   never destroys and recreates swatch cards unnecessarily.
/// - Responsive 2–4 column grid adapting automatically to the container width.
/// - Clean `CapsuleSearchField`, `SegmentedPillControl`, `ToggleSwitch`, and `IconButton`
///   controls with full in-place `SurfacePalette` updates.
@MainActor
public final class ThemeSwatchGridView: NSView, PaletteUpdatable {
    private enum ModeFilter: Int {
        case all = 0
        case light = 1
        case dark = 2
    }

    /// Optional overrides for theme selection, Auto Light/Dark toggling, and reloading;
    /// defaults directly to the injected `themeManager` when `nil`.
    public var onSelectTheme: ((MewtyTheme) -> Void)?
    public var onToggleFollowSystem: ((Bool) -> Void)?
    public var onReloadThemes: (() -> Void)?

    private let themeManager: ThemeManager
    private var palette: SurfacePalette
    private var currentFilter: ModeFilter = .all

    private let autoRow = NSView()
    private let autoTitleLabel = NSTextField(labelWithString: "Use Separated Theme for Dark Mode")
    private let autoSubtitleLabel = NSTextField(labelWithString: "")
    private let autoSwitch: ToggleSwitch
    private let autoDivider = NSView()

    private let controlsRow = NSStackView()
    private let filterSegment: SegmentedPillControl
    private let searchField: CapsuleSearchField
    private let reloadButton: IconButton

    private let gridRowsStack = NSStackView()
    private var cardsByThemeID: [String: ThemeSwatchCardView] = [:]
    private var lastRenderedThemeIDs: [String] = []
    private var currentColumnCount: Int = 3
    private var pendingColumnRelayout = false
    private weak var emptyStateLabel: NSTextField?

    public init(themeManager: ThemeManager = .shared) {
        self.themeManager = themeManager
        let initialPalette = SurfacePalette(theme: themeManager.activeTheme)
        self.palette = initialPalette

        self.autoSwitch = ToggleSwitch(
            isOn: themeManager.followSystemAppearance,
            accessibilityLabel: "Use Separated Theme for Dark Mode"
        )

        self.filterSegment = SegmentedPillControl(
            titles: ["All", "Light", "Dark"],
            selectedIndex: 0,
            palette: initialPalette,
            height: 28
        )

        self.searchField = CapsuleSearchField(
            placeholder: "Filter themes",
            height: 28,
            font: UITypography.compactSearchInput,
            shape: .pill
        )

        self.reloadButton = IconButton(
            symbolName: "arrow.clockwise",
            accessibilityDescription: "Reload themes from user themes directory",
            palette: initialPalette,
            symbolPointSize: 11,
            pillSize: 28,
            style: .capsule
        )

        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false

        autoSwitch.onToggle = { [weak self] enabled in
            self?.handleAutoSwitchChanged(enabled)
        }
        filterSegment.onSelectIndex = { [weak self] idx in
            guard let mode = ModeFilter(rawValue: idx) else { return }
            self?.currentFilter = mode
            self?.relayoutCards(forceGridRebuild: false)
        }
        searchField.onTextChange = { [weak self] _ in
            self?.relayoutCards(forceGridRebuild: false)
        }
        reloadButton.toolTip = "Reload themes from user themes directory"
        reloadButton.onClick = { [weak self] in
            self?.handleReloadThemes()
        }

        setupHierarchy()
        relayoutCards(forceGridRebuild: true)
        applyTheme(themeManager.activeTheme)
    }

    @available(*, unavailable)
    public required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    public var filterState: (modeIndex: Int, query: String) {
        (currentFilter.rawValue, searchField.stringValue)
    }

    public func restoreFilterState(modeIndex: Int, query: String) {
        if let mode = ModeFilter(rawValue: modeIndex) {
            currentFilter = mode
            filterSegment.select(index: modeIndex, notify: false)
        }
        searchField.setText(query, notify: false)
        relayoutCards(forceGridRebuild: false)
    }

    public func applyTheme(_ theme: MewtyTheme) {
        applyPalette(SurfacePalette(theme: theme))
        // Reconcile the card pool in case `⌘⇧,` Reload Configuration added/removed user themes
        // (zero-cost no-op when the available theme list has not changed).
        relayoutCards(forceGridRebuild: false)
    }

    public func applyPalette(_ palette: SurfacePalette) {
        self.palette = palette

        filterSegment.applyPalette(palette)
        searchField.applyPalette(palette)
        reloadButton.applyPalette(palette)

        CATransaction.withoutActions {
            autoTitleLabel.textColor = palette.primaryText.nsColor
            autoSubtitleLabel.textColor = palette.secondaryText.nsColor
            autoSwitch.isOn = themeManager.followSystemAppearance
            autoDivider.layer?.backgroundColor = palette.divider.cgColor
            emptyStateLabel?.textColor = palette.secondaryText.nsColor
        }

        updateSummaryLabels()

        // Update all cached cards in place with zero teardown or grid rebuild.
        for card in cardsByThemeID.values {
            let state = cardSelectionState(for: card.cardTheme)
            card.updateSelection(
                isActiveCard: state.isActive,
                showCheckmark: state.showCheckmark,
                badgeText: state.badge,
                palette: palette
            )
        }
    }

    /// Reconciles cached theme swatch cards with `themeManager.themes`, active filters,
    /// and responsive column count.
    public func rebuildCards() {
        relayoutCards(forceGridRebuild: true)
    }

    public override func layout() {
        super.layout()
        let targetColumns = Self.columnCount(for: bounds.width)
        if targetColumns != currentColumnCount {
            currentColumnCount = targetColumns
            guard !pendingColumnRelayout else { return }
            pendingColumnRelayout = true
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.pendingColumnRelayout = false
                self.relayoutCards(forceGridRebuild: true)
            }
        }
    }

    // MARK: - Layout & Card Pool Management

    private static func columnCount(for width: CGFloat) -> Int {
        guard width > 1 else { return 3 }
        return width >= 500 ? 3 : 2
    }

    private func setupHierarchy() {
        // 1. Auto Light / Dark row
        autoRow.translatesAutoresizingMaskIntoConstraints = false
        autoTitleLabel.font = UITypography.rowTitle
        autoTitleLabel.translatesAutoresizingMaskIntoConstraints = false
        autoSubtitleLabel.font = UITypography.rowSubtitle
        autoSubtitleLabel.translatesAutoresizingMaskIntoConstraints = false

        autoRow.addSubview(autoTitleLabel)
        autoRow.addSubview(autoSubtitleLabel)
        autoRow.addSubview(autoSwitch)
        addSubview(autoRow)

        autoDivider.wantsLayer = true
        autoDivider.translatesAutoresizingMaskIntoConstraints = false
        addSubview(autoDivider)

        // 2. Segmented filter + capsule search + reload icon button
        controlsRow.orientation = .horizontal
        controlsRow.alignment = .centerY
        controlsRow.spacing = UISpacing.md
        controlsRow.translatesAutoresizingMaskIntoConstraints = false
        controlsRow.addArrangedSubview(filterSegment)
        controlsRow.addArrangedSubview(searchField)
        controlsRow.addArrangedSubview(reloadButton)
        addSubview(controlsRow)

        // 3. Responsive swatch grid
        gridRowsStack.orientation = .vertical
        gridRowsStack.alignment = .leading
        gridRowsStack.spacing = 12
        gridRowsStack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(gridRowsStack)

        NSLayoutConstraint.activate([
            autoRow.topAnchor.constraint(equalTo: topAnchor, constant: UISpacing.xxs),
            autoRow.leadingAnchor.constraint(equalTo: leadingAnchor),
            autoRow.trailingAnchor.constraint(equalTo: trailingAnchor),
            autoRow.heightAnchor.constraint(equalToConstant: 62),

            autoTitleLabel.topAnchor.constraint(equalTo: autoRow.topAnchor, constant: 13),
            autoTitleLabel.leadingAnchor.constraint(equalTo: autoRow.leadingAnchor, constant: UISpacing.xl),
            autoTitleLabel.trailingAnchor.constraint(lessThanOrEqualTo: autoSwitch.leadingAnchor, constant: -16),

            autoSubtitleLabel.topAnchor.constraint(equalTo: autoTitleLabel.bottomAnchor, constant: 3),
            autoSubtitleLabel.leadingAnchor.constraint(equalTo: autoTitleLabel.leadingAnchor),
            autoSubtitleLabel.trailingAnchor.constraint(lessThanOrEqualTo: autoSwitch.leadingAnchor, constant: -16),

            autoSwitch.trailingAnchor.constraint(equalTo: autoRow.trailingAnchor, constant: -UISpacing.xl),
            autoSwitch.centerYAnchor.constraint(equalTo: autoRow.centerYAnchor),

            autoDivider.topAnchor.constraint(equalTo: autoRow.bottomAnchor),
            autoDivider.leadingAnchor.constraint(equalTo: leadingAnchor, constant: UISpacing.xl),
            autoDivider.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -UISpacing.xl),
            autoDivider.heightAnchor.constraint(equalToConstant: 1),

            controlsRow.topAnchor.constraint(equalTo: autoDivider.bottomAnchor, constant: UISpacing.lg),
            controlsRow.leadingAnchor.constraint(equalTo: leadingAnchor, constant: UISpacing.xl),
            controlsRow.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -UISpacing.xl),

            searchField.widthAnchor.constraint(greaterThanOrEqualToConstant: 120),

            gridRowsStack.topAnchor.constraint(equalTo: controlsRow.bottomAnchor, constant: UISpacing.lg),
            gridRowsStack.leadingAnchor.constraint(equalTo: leadingAnchor, constant: UISpacing.xl),
            gridRowsStack.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -UISpacing.xl),
            gridRowsStack.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -UISpacing.xl),
        ])
    }

    private func updateSummaryLabels() {
        filterSegment.setTitles([
            "All \(themeManager.themes.count)",
            "Light \(themeManager.lightThemes.count)",
            "Dark \(themeManager.darkThemes.count)",
        ])

        if themeManager.followSystemAppearance {
            autoSubtitleLabel.stringValue = "Light: \(themeManager.lightThemeName) · Dark: \(themeManager.darkThemeName)"
        } else {
            autoSubtitleLabel.stringValue = "Using \(themeManager.activeTheme.name) in both Light and Dark mode"
        }
    }

    private func cardSelectionState(for cardTheme: MewtyTheme) -> (isActive: Bool, showCheckmark: Bool, badge: String?) {
        let active = themeManager.activeTheme
        if themeManager.followSystemAppearance {
            let isLightSlot = cardTheme.name.caseInsensitiveCompare(themeManager.lightThemeName) == .orderedSame
            let isDarkSlot = cardTheme.name.caseInsensitiveCompare(themeManager.darkThemeName) == .orderedSame
            if isLightSlot && isDarkSlot { return (true, false, "☀ ☾") }
            if isLightSlot { return (cardTheme.id == active.id, false, "☀ Light") }
            if isDarkSlot { return (cardTheme.id == active.id, false, "☾ Dark") }
            return (false, false, nil)
        } else {
            let isCurrent = cardTheme.id == active.id
            return (isCurrent, isCurrent, nil)
        }
    }

    private func reconcileCardPool(with themes: [MewtyTheme]) -> Bool {
        let validIDs = Set(themes.map(\.id))
        var poolMutated = false

        for existingID in Array(cardsByThemeID.keys) where !validIDs.contains(existingID) {
            cardsByThemeID.removeValue(forKey: existingID)
            poolMutated = true
        }

        for theme in themes {
            if let existing = cardsByThemeID[theme.id], existing.cardTheme == theme {
                let state = cardSelectionState(for: theme)
                existing.updateSelection(
                    isActiveCard: state.isActive,
                    showCheckmark: state.showCheckmark,
                    badgeText: state.badge,
                    palette: palette
                )
            } else {
                let state = cardSelectionState(for: theme)
                let card = ThemeSwatchCardView(
                    cardTheme: theme,
                    palette: palette,
                    isActiveCard: state.isActive,
                    showCheckmark: state.showCheckmark,
                    badgeText: state.badge
                ) { [weak self] picked in
                    self?.handleSelectTheme(picked)
                }
                cardsByThemeID[theme.id] = card
                poolMutated = true
            }
        }
        return poolMutated
    }

    private func detachAllGridRows() {
        for subview in gridRowsStack.arrangedSubviews {
            if let rowStack = subview as? NSStackView {
                rowStack.removeAllArrangedSubviews()
            }
            gridRowsStack.removeArrangedSubview(subview)
            subview.removeFromSuperview()
        }
        emptyStateLabel = nil
    }

    private func relayoutCards(forceGridRebuild: Bool) {
        let poolMutated = reconcileCardPool(with: themeManager.themes)

        let query = searchField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let filtered = themeManager.themes.filter { theme in
            switch currentFilter {
            case .all: break
            case .light: if theme.isDark { return false }
            case .dark: if !theme.isDark { return false }
            }
            guard !query.isEmpty else { return true }
            return theme.name.lowercased().contains(query)
                || (theme.description?.lowercased().contains(query) ?? false)
        }

        let filteredIDs = filtered.map(\.id)
        if !forceGridRebuild && !poolMutated && filteredIDs == lastRenderedThemeIDs && !gridRowsStack.arrangedSubviews.isEmpty {
            updateSummaryLabels()
            return
        }
        lastRenderedThemeIDs = filteredIDs

        detachAllGridRows()

        if filtered.isEmpty {
            let emptyLabel = NSTextField(labelWithString: "No matching themes")
            emptyLabel.font = UITypography.searchInput
            emptyLabel.textColor = palette.secondaryText.nsColor
            emptyLabel.alignment = .center
            emptyLabel.translatesAutoresizingMaskIntoConstraints = false
            emptyStateLabel = emptyLabel
            gridRowsStack.addArrangedSubview(emptyLabel)
            emptyLabel.widthAnchor.constraint(equalTo: gridRowsStack.widthAnchor).isActive = true
            emptyLabel.heightAnchor.constraint(equalToConstant: 72).isActive = true
            updateSummaryLabels()
            return
        }

        let columns = max(2, min(4, currentColumnCount))
        var idx = 0
        while idx < filtered.count {
            let rowStack = NSStackView()
            rowStack.orientation = .horizontal
            rowStack.distribution = .fillEqually
            rowStack.spacing = 12
            rowStack.translatesAutoresizingMaskIntoConstraints = false

            for col in 0 ..< columns {
                let itemIdx = idx + col
                if itemIdx < filtered.count, let card = cardsByThemeID[filtered[itemIdx].id] {
                    rowStack.addArrangedSubview(card)
                } else {
                    let spacer = NSView()
                    spacer.translatesAutoresizingMaskIntoConstraints = false
                    rowStack.addArrangedSubview(spacer)
                }
            }

            gridRowsStack.addArrangedSubview(rowStack)
            rowStack.widthAnchor.constraint(equalTo: gridRowsStack.widthAnchor).isActive = true
            idx += columns
        }

        updateSummaryLabels()
    }

    // MARK: - Actions

    private func handleSelectTheme(_ picked: MewtyTheme) {
        if let onSelectTheme {
            onSelectTheme(picked)
        } else {
            themeManager.selectTheme(named: picked.name, respectAutoSlots: true)
        }
    }

    private func handleAutoSwitchChanged(_ enabled: Bool) {
        if let onToggleFollowSystem {
            onToggleFollowSystem(enabled)
        } else {
            themeManager.setFollowSystemAppearance(enabled)
        }
    }

    private func handleReloadThemes() {
        if let onReloadThemes {
            onReloadThemes()
            relayoutCards(forceGridRebuild: true)
            return
        }
        Task { @MainActor [weak self] in
            guard let self else { return }
            await self.themeManager.reloadThemesAsync()
            self.relayoutCards(forceGridRebuild: true)
        }
    }
}
