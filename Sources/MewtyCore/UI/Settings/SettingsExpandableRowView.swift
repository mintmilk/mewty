import AppKit
import Foundation
import QuartzCore

// MARK: - Compact Key-Value Metadata Strip for Expandable Settings Drawers

/// Compact read-only key-value inspection block displayed inside an expanded Settings
/// disclosure drawer (e.g. CLI binary path, Hooks config file, session data directory).
@MainActor
final class SettingsMetadataListView: NSView, PaletteUpdatable {
    private struct EntryViews {
        let keyLabel: NSTextField
        let valueLabel: NSTextField
    }

    private let stack = NSStackView()
    private var entries: [EntryViews] = []
    private var palette: SurfacePalette

    init(
        items: [(key: String, value: String, monospaced: Bool)],
        leadingInset: CGFloat = 36,
        palette: SurfacePalette
    ) {
        self.palette = palette
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false

        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 6
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)

        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: topAnchor, constant: 10),
            stack.leadingAnchor.constraint(equalTo: leadingAnchor, constant: leadingInset),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -UISpacing.xl),
            stack.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -12),
        ])

        for item in items {
            let row = NSView()
            row.translatesAutoresizingMaskIntoConstraints = false

            let keyLabel = NSTextField(labelWithString: item.key)
            keyLabel.font = UITypography.caption(weight: .medium)
            keyLabel.lineBreakMode = .byTruncatingTail
            keyLabel.translatesAutoresizingMaskIntoConstraints = false

            let valueLabel = NSTextField(labelWithString: item.value)
            valueLabel.font = item.monospaced
                ? .monospacedSystemFont(ofSize: 11.5, weight: .regular)
                : UITypography.caption
            valueLabel.lineBreakMode = .byTruncatingMiddle
            valueLabel.isSelectable = true
            valueLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
            valueLabel.translatesAutoresizingMaskIntoConstraints = false

            row.addSubview(keyLabel)
            row.addSubview(valueLabel)

            NSLayoutConstraint.activate([
                keyLabel.leadingAnchor.constraint(equalTo: row.leadingAnchor),
                keyLabel.widthAnchor.constraint(equalToConstant: 108),
                keyLabel.topAnchor.constraint(equalTo: row.topAnchor),
                keyLabel.bottomAnchor.constraint(equalTo: row.bottomAnchor),

                valueLabel.leadingAnchor.constraint(equalTo: keyLabel.trailingAnchor, constant: UISpacing.md),
                valueLabel.trailingAnchor.constraint(equalTo: row.trailingAnchor),
                valueLabel.centerYAnchor.constraint(equalTo: keyLabel.centerYAnchor),
            ])

            stack.addArrangedSubview(row)
            row.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
            entries.append(EntryViews(keyLabel: keyLabel, valueLabel: valueLabel))
        }

        applyPalette(palette)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func valueLabel(at index: Int) -> NSTextField? {
        guard entries.indices.contains(index) else { return nil }
        return entries[index].valueLabel
    }

    func updateValue(_ value: String, at index: Int) {
        guard entries.indices.contains(index) else { return }
        if entries[index].valueLabel.stringValue != value {
            entries[index].valueLabel.stringValue = value
        }
    }

    func applyPalette(_ palette: SurfacePalette) {
        self.palette = palette
        for entry in entries {
            entry.keyLabel.textColor = palette.tertiaryText.nsColor
            entry.valueLabel.textColor = palette.secondaryText.nsColor
        }
    }
}

// MARK: - Expandable Accordion Row Container

/// Interactive disclosure row for Settings cards (used by Settings -> Agents) featuring:
/// - Click-anywhere header toggle (while trailing buttons & help badges handle their own clicks)
/// - Leading SF Symbol disclosure chevron (`chevron.right` / `chevron.down`)
/// - Soft recessed expandable drawer with indented interactive rows & read-only metadata
/// - Live sidebar search highlighting & automatic search-time expansion without losing manual state
/// - Full zero-teardown in-place `SurfacePalette` updates
@MainActor
final class SettingsExpandableRowView: NSView, PaletteUpdatable {
    static let contentLeadingInset: CGFloat = 36

    private final class HeaderView: HoverTrackingView, PaletteUpdatable {
        let chevronView = NSImageView()
        let titleLabel: NSTextField
        let subtitleLabel: NSTextField

        private var palette: SurfacePalette
        private let accentBar = NSView()
        private var paletteChildren: [any PaletteUpdatable] = []
        private var isSearchMatch: Bool = false
        private var isExpandedState: Bool = false

        init(
            title: String,
            subtitle: String,
            helpTooltip: String?,
            trailingControl: NSView,
            palette: SurfacePalette
        ) {
            self.palette = palette
            self.titleLabel = NSTextField(labelWithString: title)
            self.subtitleLabel = NSTextField(wrappingLabelWithString: subtitle)
            super.init(frame: .zero)

            isInteractive = true
            translatesAutoresizingMaskIntoConstraints = false
            setAccessibilityLabel(title)

            accentBar.wantsLayer = true
            accentBar.layer?.cornerRadius = 1.5
            accentBar.isHidden = true
            accentBar.translatesAutoresizingMaskIntoConstraints = false
            addSubview(accentBar)

            chevronView.imageScaling = .scaleProportionallyDown
            chevronView.translatesAutoresizingMaskIntoConstraints = false
            addSubview(chevronView)

            let titleRow = NSStackView()
            titleRow.orientation = .horizontal
            titleRow.alignment = .centerY
            titleRow.spacing = UISpacing.sm
            titleRow.translatesAutoresizingMaskIntoConstraints = false

            titleLabel.font = UITypography.rowTitle
            titleLabel.lineBreakMode = .byTruncatingTail
            titleLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
            titleLabel.translatesAutoresizingMaskIntoConstraints = false
            titleRow.addArrangedSubview(titleLabel)

            if let helpTooltip {
                let helpBtn = HelpBadgeButton(helpText: helpTooltip, palette: palette)
                paletteChildren.append(helpBtn)
                titleRow.addArrangedSubview(helpBtn)
            }

            subtitleLabel.font = UITypography.rowSubtitle
            subtitleLabel.maximumNumberOfLines = 2
            subtitleLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
            subtitleLabel.translatesAutoresizingMaskIntoConstraints = false

            trailingControl.translatesAutoresizingMaskIntoConstraints = false
            trailingControl.setContentHuggingPriority(.required, for: .horizontal)
            trailingControl.setContentCompressionResistancePriority(.required, for: .horizontal)
            registerPaletteDescendants(in: trailingControl)

            addSubview(titleRow)
            addSubview(subtitleLabel)
            addSubview(trailingControl)

            NSLayoutConstraint.activate([
                heightAnchor.constraint(greaterThanOrEqualToConstant: 62),

                accentBar.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 5),
                accentBar.topAnchor.constraint(equalTo: topAnchor, constant: 12),
                accentBar.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -12),
                accentBar.widthAnchor.constraint(equalToConstant: 3),

                chevronView.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 16),
                chevronView.widthAnchor.constraint(equalToConstant: 12),
                chevronView.heightAnchor.constraint(equalToConstant: 12),
                chevronView.centerYAnchor.constraint(equalTo: titleRow.centerYAnchor),

                titleRow.topAnchor.constraint(equalTo: topAnchor, constant: 13),
                titleRow.leadingAnchor.constraint(equalTo: leadingAnchor, constant: SettingsExpandableRowView.contentLeadingInset),
                titleRow.trailingAnchor.constraint(lessThanOrEqualTo: trailingControl.leadingAnchor, constant: -UISpacing.xl),

                subtitleLabel.topAnchor.constraint(equalTo: titleRow.bottomAnchor, constant: 3),
                subtitleLabel.leadingAnchor.constraint(equalTo: leadingAnchor, constant: SettingsExpandableRowView.contentLeadingInset),
                subtitleLabel.trailingAnchor.constraint(lessThanOrEqualTo: trailingControl.leadingAnchor, constant: -UISpacing.xl),
                subtitleLabel.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -13),

                trailingControl.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -UISpacing.xl),
                trailingControl.centerYAnchor.constraint(equalTo: centerYAnchor),
            ])

            setExpandedVisual(false)
            performAppearanceUpdate()
        }

        func setSearchMatch(_ matched: Bool) {
            guard isSearchMatch != matched else { return }
            isSearchMatch = matched
            accentBar.isHidden = !matched
            performAppearanceUpdate()
        }

        func setExpandedVisual(_ expanded: Bool) {
            isExpandedState = expanded
            let symbolName = expanded ? "chevron.down" : "chevron.right"
            let config = NSImage.SymbolConfiguration(pointSize: 10.5, weight: .semibold)
            chevronView.image = NSImage(
                systemSymbolName: symbolName,
                accessibilityDescription: expanded ? "Expanded" : "Collapsed"
            )?.withSymbolConfiguration(config)
        }

        func applyPalette(_ palette: SurfacePalette) {
            self.palette = palette
            performAppearanceUpdate()
            for child in paletteChildren {
                child.applyPalette(palette)
            }
        }

        override func updateAppearance() {
            accentBar.layer?.backgroundColor = palette.accent.cgColor
            titleLabel.textColor = palette.primaryText.nsColor
            subtitleLabel.textColor = palette.secondaryText.nsColor
            chevronView.contentTintColor = (isHovered || isPressed)
                ? palette.secondaryText.nsColor
                : palette.tertiaryText.nsColor

            if isSearchMatch {
                layer?.backgroundColor = palette.searchMatchTint.cgColor
            } else if isPressed {
                layer?.backgroundColor = palette.controlFill.cgColor
            } else if isHovered {
                layer?.backgroundColor = palette.rowHoverFill.cgColor
            } else {
                layer?.backgroundColor = NSColor.clear.cgColor
            }
        }

        override func accessibilityValue() -> Any? {
            NSNumber(value: isExpandedState)
        }

        private func registerPaletteDescendants(in view: NSView) {
            if let updatable = view as? any PaletteUpdatable {
                paletteChildren.append(updatable)
                return
            }
            for subview in view.subviews {
                registerPaletteDescendants(in: subview)
            }
        }
    }

    var onExpandedChange: ((Bool) -> Void)?

    var subtitleLabel: NSTextField { headerView.subtitleLabel }

    /// Whether the drawer is currently visible (either manually expanded or expanded by live search).
    var isExpanded: Bool {
        isManuallyExpanded || isSearchForcedExpanded
    }

    /// Exposed for unit tests & programmatic toggling without requiring synthetic mouse events.
    var headerInteractiveView: HoverTrackingView { headerView }

    private var palette: SurfacePalette
    private var isManuallyExpanded: Bool
    private var isSearchForcedExpanded: Bool = false
    private let headerSearchableText: String
    private let drawerSearchableText: String
    private let drawerSearchableRows: [SettingsRowContainerView]
    private var drawerPaletteChildren: [any PaletteUpdatable] = []

    private let outerStack = NSStackView()
    private let headerView: HeaderView
    private let drawerContainer = NSView()
    private let drawerTopDivider = NSView()
    private let drawerStack = NSStackView()
    private var drawerInnerDividers: [NSView] = []

    init(
        title: String,
        subtitle: String,
        helpTooltip: String? = nil,
        trailingControl: NSView,
        drawerViews: [NSView],
        drawerSearchableRows: [SettingsRowContainerView] = [],
        extraHeaderSearchText: String = "",
        extraDrawerSearchText: String = "",
        initiallyExpanded: Bool = false,
        palette: SurfacePalette
    ) {
        self.palette = palette
        self.isManuallyExpanded = initiallyExpanded
        self.headerSearchableText = "\(title) \(subtitle) \(extraHeaderSearchText)".lowercased()
        self.drawerSearchableText = extraDrawerSearchText.lowercased()
        self.drawerSearchableRows = drawerSearchableRows
        self.headerView = HeaderView(
            title: title,
            subtitle: subtitle,
            helpTooltip: helpTooltip,
            trailingControl: trailingControl,
            palette: palette
        )

        super.init(frame: .zero)
        wantsLayer = true
        translatesAutoresizingMaskIntoConstraints = false

        outerStack.orientation = .vertical
        outerStack.alignment = .leading
        outerStack.spacing = 0
        outerStack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(outerStack)

        NSLayoutConstraint.activate([
            outerStack.topAnchor.constraint(equalTo: topAnchor),
            outerStack.leadingAnchor.constraint(equalTo: leadingAnchor),
            outerStack.trailingAnchor.constraint(equalTo: trailingAnchor),
            outerStack.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])

        headerView.onAction = { [weak self] in
            self?.toggleExpanded()
        }
        outerStack.addArrangedSubview(headerView)
        headerView.widthAnchor.constraint(equalTo: outerStack.widthAnchor).isActive = true

        drawerContainer.wantsLayer = true
        drawerContainer.translatesAutoresizingMaskIntoConstraints = false

        drawerTopDivider.wantsLayer = true
        drawerTopDivider.translatesAutoresizingMaskIntoConstraints = false
        drawerContainer.addSubview(drawerTopDivider)

        drawerStack.orientation = .vertical
        drawerStack.alignment = .leading
        drawerStack.spacing = 0
        drawerStack.translatesAutoresizingMaskIntoConstraints = false
        drawerContainer.addSubview(drawerStack)

        NSLayoutConstraint.activate([
            drawerTopDivider.topAnchor.constraint(equalTo: drawerContainer.topAnchor),
            drawerTopDivider.leadingAnchor.constraint(equalTo: drawerContainer.leadingAnchor, constant: Self.contentLeadingInset),
            drawerTopDivider.trailingAnchor.constraint(equalTo: drawerContainer.trailingAnchor, constant: -UISpacing.xl),
            drawerTopDivider.heightAnchor.constraint(equalToConstant: 1),

            drawerStack.topAnchor.constraint(equalTo: drawerTopDivider.bottomAnchor),
            drawerStack.leadingAnchor.constraint(equalTo: drawerContainer.leadingAnchor),
            drawerStack.trailingAnchor.constraint(equalTo: drawerContainer.trailingAnchor),
            drawerStack.bottomAnchor.constraint(equalTo: drawerContainer.bottomAnchor),
        ])

        for (index, view) in drawerViews.enumerated() {
            if index > 0 {
                let innerDividerContainer = NSView()
                innerDividerContainer.translatesAutoresizingMaskIntoConstraints = false
                let line = NSView()
                line.wantsLayer = true
                line.translatesAutoresizingMaskIntoConstraints = false
                innerDividerContainer.addSubview(line)
                NSLayoutConstraint.activate([
                    innerDividerContainer.heightAnchor.constraint(equalToConstant: 1),
                    line.topAnchor.constraint(equalTo: innerDividerContainer.topAnchor),
                    line.bottomAnchor.constraint(equalTo: innerDividerContainer.bottomAnchor),
                    line.leadingAnchor.constraint(equalTo: innerDividerContainer.leadingAnchor, constant: Self.contentLeadingInset),
                    line.trailingAnchor.constraint(equalTo: innerDividerContainer.trailingAnchor, constant: -UISpacing.xl),
                ])
                drawerInnerDividers.append(line)
                drawerStack.addArrangedSubview(innerDividerContainer)
                innerDividerContainer.widthAnchor.constraint(equalTo: drawerStack.widthAnchor).isActive = true
            }
            registerDrawerPaletteDescendants(in: view)
            drawerStack.addArrangedSubview(view)
            view.widthAnchor.constraint(equalTo: drawerStack.widthAnchor).isActive = true
        }

        outerStack.addArrangedSubview(drawerContainer)
        drawerContainer.widthAnchor.constraint(equalTo: outerStack.widthAnchor).isActive = true

        syncExpansionVisuals()
        applyPalette(palette)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func toggleExpanded() {
        setExpanded(!isExpanded, notify: true)
    }

    func setExpanded(_ expanded: Bool, notify: Bool = true) {
        isSearchForcedExpanded = false
        let changed = (isManuallyExpanded != expanded)
        isManuallyExpanded = expanded
        syncExpansionVisuals()
        if notify && changed {
            onExpandedChange?(expanded)
        }
    }

    func applySearchQuery(_ lowercasedQuery: String) {
        guard !lowercasedQuery.isEmpty else {
            isSearchForcedExpanded = false
            headerView.setSearchMatch(false)
            for row in drawerSearchableRows {
                row.setSearchMatch(false)
            }
            syncExpansionVisuals()
            return
        }

        let headerMatches = headerSearchableText.contains(lowercasedQuery)
        var anyDrawerRowMatched = false
        for row in drawerSearchableRows {
            let matched = row.matchesSearchQuery(lowercasedQuery)
            row.setSearchMatch(matched)
            if matched {
                anyDrawerRowMatched = true
            }
        }
        let drawerMetadataMatches = drawerSearchableText.contains(lowercasedQuery)
        let drawerMatches = anyDrawerRowMatched || drawerMetadataMatches

        isSearchForcedExpanded = drawerMatches
        // Highlight header if header matched, or if drawer metadata matched without a highlighted child row.
        headerView.setSearchMatch(headerMatches || (drawerMetadataMatches && !anyDrawerRowMatched))
        syncExpansionVisuals()
    }

    func applyPalette(_ palette: SurfacePalette) {
        self.palette = palette
        headerView.applyPalette(palette)

        let drawerTint = palette.isDark
            ? MewtyColor.white.withAlpha(0.022)
            : MewtyColor.black.withAlpha(0.018)
        CATransaction.withoutActions {
            drawerContainer.layer?.backgroundColor = drawerTint.cgColor
            drawerTopDivider.layer?.backgroundColor = palette.divider.cgColor
            for divider in drawerInnerDividers {
                divider.layer?.backgroundColor = palette.divider.cgColor
            }
        }

        for child in drawerPaletteChildren {
            child.applyPalette(palette)
        }
    }

    private func syncExpansionVisuals() {
        let effective = isExpanded
        drawerContainer.isHidden = !effective
        headerView.setExpandedVisual(effective)
    }

    private func registerDrawerPaletteDescendants(in view: NSView) {
        if let updatable = view as? any PaletteUpdatable {
            drawerPaletteChildren.append(updatable)
            return
        }
        for subview in view.subviews {
            registerDrawerPaletteDescendants(in: subview)
        }
    }
}
