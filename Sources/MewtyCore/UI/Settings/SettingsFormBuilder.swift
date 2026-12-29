import AppKit
import Foundation
import QuartzCore

// MARK: - Palette-Tracked Settings Building Blocks

@MainActor
private final class PaletteTextField: NSTextField, PaletteUpdatable {
    private let colorResolver: (SurfacePalette) -> NSColor

    init(text: String, font: NSFont, palette: SurfacePalette, colorResolver: @escaping (SurfacePalette) -> NSColor) {
        self.colorResolver = colorResolver
        super.init(frame: .zero)
        stringValue = text
        isEditable = false
        isSelectable = false
        isBordered = false
        drawsBackground = false
        self.font = font
        textColor = colorResolver(palette)
        translatesAutoresizingMaskIntoConstraints = false
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func applyPalette(_ palette: SurfacePalette) {
        textColor = colorResolver(palette)
    }
}

@MainActor
private final class SettingsCardView: NSView, PaletteUpdatable {
    init(palette: SurfacePalette) {
        super.init(frame: .zero)
        wantsLayer = true
        layer?.cornerRadius = UIRadius.card
        layer?.borderWidth = 0.75
        translatesAutoresizingMaskIntoConstraints = false
        applyPalette(palette)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func applyPalette(_ palette: SurfacePalette) {
        CATransaction.withoutActions {
            layer?.backgroundColor = palette.cardSurface.cgColor
            layer?.borderColor = palette.cardBorder.cgColor
            if !palette.isDark {
                layer?.shadowColor = NSColor.black.cgColor
                layer?.shadowOpacity = 0.045
                layer?.shadowRadius = 8
                layer?.shadowOffset = CGSize(width: 0, height: -2)
            } else {
                layer?.shadowOpacity = 0
            }
        }
    }
}

@MainActor
private final class SettingsInsetDividerView: NSView, PaletteUpdatable {
    private let line = NSView()

    init(palette: SurfacePalette, topSpacing: CGFloat = 0, bottomSpacing: CGFloat = 0) {
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        line.wantsLayer = true
        line.translatesAutoresizingMaskIntoConstraints = false
        addSubview(line)

        NSLayoutConstraint.activate([
            heightAnchor.constraint(equalToConstant: 1 + topSpacing + bottomSpacing),
            line.topAnchor.constraint(equalTo: topAnchor, constant: topSpacing),
            line.heightAnchor.constraint(equalToConstant: 1),
            line.leadingAnchor.constraint(equalTo: leadingAnchor, constant: UISpacing.xl),
            line.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -UISpacing.xl),
        ])

        applyPalette(palette)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func applyPalette(_ palette: SurfacePalette) {
        CATransaction.withoutActions {
            line.layer?.backgroundColor = palette.divider.cgColor
        }
    }
}

enum SettingsStatusPillTone: Equatable, Sendable {
    case positive
    case warning
    case danger
    case neutral

    func color(in palette: SurfacePalette) -> MewtyColor {
        switch self {
        case .positive: palette.success
        case .warning: palette.warning
        case .danger: palette.danger
        case .neutral: palette.tertiaryText
        }
    }
}

@MainActor
private final class SettingsNoticeBannerView: NSView, PaletteUpdatable {
    private let tone: SettingsStatusPillTone
    private let dotView = StatusDotView(diameter: 7)
    private let titleLabel: NSTextField
    private let messageLabel: NSTextField

    init(title: String, message: String, tone: SettingsStatusPillTone, palette: SurfacePalette) {
        self.tone = tone
        self.titleLabel = NSTextField(labelWithString: title)
        self.messageLabel = NSTextField(wrappingLabelWithString: message)
        super.init(frame: .zero)

        wantsLayer = true
        layer?.cornerRadius = UIRadius.lg
        layer?.borderWidth = 0.75
        translatesAutoresizingMaskIntoConstraints = false

        titleLabel.font = UITypography.controlLabel(weight: .semibold)
        titleLabel.translatesAutoresizingMaskIntoConstraints = false

        messageLabel.font = UITypography.rowSubtitle
        messageLabel.maximumNumberOfLines = 2
        messageLabel.translatesAutoresizingMaskIntoConstraints = false

        addSubview(dotView)
        addSubview(titleLabel)
        addSubview(messageLabel)

        NSLayoutConstraint.activate([
            dotView.leadingAnchor.constraint(equalTo: leadingAnchor, constant: UISpacing.lg),
            dotView.centerYAnchor.constraint(equalTo: titleLabel.centerYAnchor),

            titleLabel.topAnchor.constraint(equalTo: topAnchor, constant: UISpacing.md),
            titleLabel.leadingAnchor.constraint(equalTo: dotView.trailingAnchor, constant: UISpacing.sm),
            titleLabel.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -UISpacing.lg),

            messageLabel.topAnchor.constraint(equalTo: titleLabel.bottomAnchor, constant: 2),
            messageLabel.leadingAnchor.constraint(equalTo: titleLabel.leadingAnchor),
            messageLabel.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -UISpacing.lg),
            messageLabel.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -UISpacing.md),
        ])

        applyPalette(palette)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func applyPalette(_ palette: SurfacePalette) {
        let tint = tone.color(in: palette)
        dotView.configure(color: tint.nsColor, glowOpacity: 0.45, glowRadius: 2.5)
        CATransaction.withoutActions {
            layer?.backgroundColor = tint.withAlpha(palette.isDark ? 0.12 : 0.09).cgColor
            layer?.borderColor = tint.withAlpha(0.28).cgColor
            titleLabel.textColor = tint.nsColor
            messageLabel.textColor = palette.secondaryText.nsColor
        }
    }
}

@MainActor
final class SettingsStatusPillView: NSView, PaletteUpdatable {
    private var tone: SettingsStatusPillTone
    private var currentPalette: SurfacePalette
    private let dotView = StatusDotView(diameter: 6)
    private let label: NSTextField

    init(text: String, tone: SettingsStatusPillTone, palette: SurfacePalette) {
        self.tone = tone
        self.currentPalette = palette
        self.label = NSTextField(labelWithString: text)
        super.init(frame: .zero)

        wantsLayer = true
        layer?.cornerRadius = UIRadius.xl
        layer?.borderWidth = 0.5
        translatesAutoresizingMaskIntoConstraints = false

        label.font = UITypography.caption(weight: .semibold)
        label.translatesAutoresizingMaskIntoConstraints = false

        addSubview(dotView)
        addSubview(label)

        NSLayoutConstraint.activate([
            heightAnchor.constraint(equalToConstant: 24),
            dotView.leadingAnchor.constraint(equalTo: leadingAnchor, constant: UISpacing.md),
            dotView.centerYAnchor.constraint(equalTo: centerYAnchor),
            label.leadingAnchor.constraint(equalTo: dotView.trailingAnchor, constant: UISpacing.sm),
            label.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -11),
            label.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])

        applyPalette(palette)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func update(text: String, tone: SettingsStatusPillTone) {
        self.tone = tone
        if label.stringValue != text {
            label.stringValue = text
        }
        applyPalette(currentPalette)
    }

    func applyPalette(_ palette: SurfacePalette) {
        currentPalette = palette
        let tint = tone.color(in: palette)
        dotView.configure(color: tint.nsColor)
        CATransaction.withoutActions {
            layer?.backgroundColor = tint.withAlpha(palette.isDark ? 0.16 : 0.12).cgColor
            layer?.borderColor = tint.withAlpha(0.28).cgColor
            label.textColor = tint.nsColor
        }
    }
}

// MARK: - Settings Form Builder

/// Constructs Settings cards, section headings, metric badges, and control rows while
/// automatically registering every created view for zero-rebuild in-place theme switching
/// and in-place live search highlighting.
@MainActor
final class SettingsFormBuilder {
    var palette: SurfacePalette
    var activeSearchQuery: String = ""

    private(set) var paletteUpdatables: [any PaletteUpdatable] = []
    private(set) var searchableRows: [SettingsRowContainerView] = []
    private(set) var expandableRows: [SettingsExpandableRowView] = []

    init(palette: SurfacePalette) {
        self.palette = palette
    }

    func reset(palette: SurfacePalette, searchQuery: String) {
        self.palette = palette
        self.activeSearchQuery = searchQuery
        paletteUpdatables.removeAll()
        searchableRows.removeAll()
        expandableRows.removeAll()
    }

    func registerPaletteUpdatable(_ item: any PaletteUpdatable) {
        paletteUpdatables.append(item)
    }

    func registerExpandableRow(_ row: SettingsExpandableRowView) {
        paletteUpdatables.append(row)
        expandableRows.append(row)
        if !activeSearchQuery.isEmpty {
            row.applySearchQuery(activeSearchQuery)
        }
    }

    /// Propagates a new `SurfacePalette` to every mounted view in the active section in place.
    func applyPalette(_ palette: SurfacePalette) {
        self.palette = palette
        for item in paletteUpdatables {
            item.applyPalette(palette)
        }
    }

    /// Updates search-match highlight accents across all mounted rows in place.
    func updateSearchHighlights(query: String) {
        activeSearchQuery = query
        for row in searchableRows {
            row.setSearchMatch(row.matchesSearchQuery(query))
        }
        for expandable in expandableRows {
            expandable.applySearchQuery(query)
        }
    }

    // MARK: - Section & Card Builders

    func addPageTitle(_ text: String, to stack: NSStackView) {
        let title = PaletteTextField(
            text: text,
            font: UITypography.pageTitle,
            palette: palette,
            colorResolver: { $0.primaryText.nsColor }
        )
        paletteUpdatables.append(title)
        stack.addArrangedSubview(title)
        stack.setCustomSpacing(18, after: title)
    }

    func addSubsectionHeading(_ text: String, to stack: NSStackView, topGap: Bool = false) {
        if topGap, let last = stack.arrangedSubviews.last {
            stack.setCustomSpacing(24, after: last)
        }
        let label = PaletteTextField(
            text: text,
            font: UITypography.sectionTitle,
            palette: palette,
            colorResolver: { $0.primaryText.withAlpha(0.92).nsColor }
        )
        paletteUpdatables.append(label)
        stack.addArrangedSubview(label)
        stack.setCustomSpacing(UISpacing.md, after: label)
    }

    func makeCardContainer() -> NSView {
        let card = SettingsCardView(palette: palette)
        paletteUpdatables.append(card)
        return card
    }

    func makeNoticeBanner(
        title: String,
        message: String,
        tone: SettingsStatusPillTone = .warning
    ) -> NSView {
        let banner = SettingsNoticeBannerView(
            title: title,
            message: message,
            tone: tone,
            palette: palette
        )
        paletteUpdatables.append(banner)
        return banner
    }

    func makeStatusPill(text: String, tone: SettingsStatusPillTone) -> SettingsStatusPillView {
        let pill = SettingsStatusPillView(text: text, tone: tone, palette: palette)
        paletteUpdatables.append(pill)
        return pill
    }

    func makeStatusPill(text: String, active: Bool) -> SettingsStatusPillView {
        makeStatusPill(text: text, tone: active ? .positive : .neutral)
    }

    func makeEmptyStateRow(message: String) -> NSView {
        let emptyRow = NSView()
        emptyRow.translatesAutoresizingMaskIntoConstraints = false
        let emptyLabel = PaletteTextField(
            text: message,
            font: UITypography.controlLabel(weight: .regular),
            palette: palette,
            colorResolver: { $0.secondaryText.nsColor }
        )
        paletteUpdatables.append(emptyLabel)
        emptyRow.addSubview(emptyLabel)
        NSLayoutConstraint.activate([
            emptyRow.heightAnchor.constraint(equalToConstant: 56),
            emptyLabel.leadingAnchor.constraint(equalTo: emptyRow.leadingAnchor, constant: UISpacing.xl),
            emptyLabel.trailingAnchor.constraint(equalTo: emptyRow.trailingAnchor, constant: -UISpacing.xl),
            emptyLabel.centerYAnchor.constraint(equalTo: emptyRow.centerYAnchor),
        ])
        return emptyRow
    }

    func addCard(
        to detailStack: NSStackView,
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
            stack.topAnchor.constraint(equalTo: card.topAnchor, constant: UISpacing.xs),
            stack.leadingAnchor.constraint(equalTo: card.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: card.trailingAnchor),
            stack.bottomAnchor.constraint(equalTo: card.bottomAnchor, constant: -UISpacing.xs),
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
                let divider = makeInsetDivider(topSpacing: UISpacing.sm, bottomSpacing: UISpacing.xs)
                stack.addArrangedSubview(divider)
                divider.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
            }
            if let headerText = group.header {
                let headerContainer = NSView()
                headerContainer.translatesAutoresizingMaskIntoConstraints = false
                let headerLabel = PaletteTextField(
                    text: headerText,
                    font: UITypography.groupHeader,
                    palette: palette,
                    colorResolver: { $0.groupHeaderText.nsColor }
                )
                paletteUpdatables.append(headerLabel)
                headerContainer.addSubview(headerLabel)
                NSLayoutConstraint.activate([
                    headerContainer.heightAnchor.constraint(equalToConstant: 36),
                    headerLabel.leadingAnchor.constraint(equalTo: headerContainer.leadingAnchor, constant: UISpacing.xl),
                    headerLabel.bottomAnchor.constraint(equalTo: headerContainer.bottomAnchor, constant: -UISpacing.xs),
                ])
                stack.addArrangedSubview(headerContainer)
                headerContainer.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
            }

            for (rowIdx, row) in group.rows.enumerated() {
                if rowIdx > 0 {
                    let divider = makeInsetDivider()
                    stack.addArrangedSubview(divider)
                    divider.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
                    if let settingsRow = row as? SettingsRowContainerView {
                        settingsRow.precedingDivider = divider
                    }
                }
                stack.addArrangedSubview(row)
                row.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
            }
        }

        detailStack.addArrangedSubview(card)
        card.widthAnchor.constraint(equalTo: detailStack.widthAnchor).isActive = true
    }

    private func makeInsetDivider(topSpacing: CGFloat = 0, bottomSpacing: CGFloat = 0) -> SettingsInsetDividerView {
        let divider = SettingsInsetDividerView(
            palette: palette,
            topSpacing: topSpacing,
            bottomSpacing: bottomSpacing
        )
        paletteUpdatables.append(divider)
        return divider
    }

    // MARK: - Control Row Builders

    func makeToggleRow(
        title: String,
        subtitle: String,
        helpTooltip: String? = nil,
        isOn: Bool,
        onToggle: @escaping (Bool) -> Void
    ) -> SettingsRowContainerView {
        let toggle = ToggleSwitch(isOn: isOn, accessibilityLabel: title, onToggle: onToggle)
        return makeControlRow(title: title, subtitle: subtitle, helpTooltip: helpTooltip, control: toggle)
    }

    func makeCapsulePopUpRow(
        title: String,
        subtitle: String,
        helpTooltip: String? = nil,
        options: [String],
        selectedIndex: Int,
        onSelectIndex: @escaping (Int) -> Void
    ) -> SettingsRowContainerView {
        let popup = CapsulePopUpView(
            titles: options,
            selectedIndex: selectedIndex,
            palette: palette,
            onSelectIndex: onSelectIndex
        )
        popup.setAccessibilityLabel(title)
        return makeControlRow(title: title, subtitle: subtitle, helpTooltip: helpTooltip, control: popup)
    }

    func makeSegmentedRowWithSubtitleRef(
        title: String,
        subtitle: String,
        helpTooltip: String? = nil,
        options: [String],
        selectedIndex: Int,
        onSelectIndex: @escaping (Int) -> Void
    ) -> (row: SettingsRowContainerView, subtitleLabel: NSTextField) {
        let seg = SegmentedPillControl(
            titles: options,
            selectedIndex: selectedIndex,
            palette: palette,
            onSelectIndex: onSelectIndex
        )
        return makeControlRowWithSubtitleRef(
            title: title,
            subtitle: subtitle,
            helpTooltip: helpTooltip,
            control: seg
        )
    }

    func makeSegmentedRow(
        title: String,
        subtitle: String,
        helpTooltip: String? = nil,
        options: [String],
        selectedIndex: Int,
        onSelectIndex: @escaping (Int) -> Void
    ) -> SettingsRowContainerView {
        makeSegmentedRowWithSubtitleRef(
            title: title,
            subtitle: subtitle,
            helpTooltip: helpTooltip,
            options: options,
            selectedIndex: selectedIndex,
            onSelectIndex: onSelectIndex
        ).row
    }

    func makeSliderRow(
        title: String,
        subtitle: String,
        helpTooltip: String? = nil,
        values: [Double],
        selectedValue: Double,
        formatValue: @escaping (Double) -> String,
        onChange: @escaping (Double) -> Void
    ) -> SettingsRowContainerView {
        let slider = SteppedSliderControl(
            values: values,
            selectedValue: selectedValue,
            formatValue: formatValue,
            palette: palette,
            onChange: onChange
        )
        return makeControlRow(title: title, subtitle: subtitle, helpTooltip: helpTooltip, control: slider)
    }

    func makeControlRow(
        title: String,
        subtitle: String,
        helpTooltip: String? = nil,
        control: NSView
    ) -> SettingsRowContainerView {
        makeControlRowWithSubtitleRef(
            title: title,
            subtitle: subtitle,
            helpTooltip: helpTooltip,
            control: control
        ).row
    }

    func makeControlRowWithSubtitleRef(
        title: String,
        subtitle: String,
        helpTooltip: String? = nil,
        control: NSView,
        leadingInset: CGFloat = UISpacing.xl,
        extraSearchText: String? = nil,
        registerInFormBuilder: Bool = true
    ) -> (row: SettingsRowContainerView, subtitleLabel: NSTextField) {
        let searchableText = [title, subtitle, extraSearchText]
            .compactMap { $0 }
            .joined(separator: " ")
        let isMatch = !activeSearchQuery.isEmpty && searchableText.lowercased().contains(activeSearchQuery)
        let row = SettingsRowContainerView(
            palette: palette,
            isSearchMatch: isMatch,
            searchableText: searchableText
        )

        let titleRow = NSStackView()
        titleRow.orientation = .horizontal
        titleRow.alignment = .centerY
        titleRow.spacing = UISpacing.sm
        titleRow.translatesAutoresizingMaskIntoConstraints = false

        let titleLabel = NSTextField(labelWithString: title)
        titleLabel.font = UITypography.rowTitle
        titleLabel.textColor = palette.primaryText.nsColor
        titleLabel.lineBreakMode = .byTruncatingTail
        titleLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        titleLabel.translatesAutoresizingMaskIntoConstraints = false
        titleRow.addArrangedSubview(titleLabel)

        if let helpTooltip {
            let helpBtn = HelpBadgeButton(helpText: helpTooltip, palette: palette)
            row.registerPaletteChild(helpBtn)
            titleRow.addArrangedSubview(helpBtn)
        }

        let subtitleLabel = NSTextField(wrappingLabelWithString: subtitle)
        subtitleLabel.font = UITypography.rowSubtitle
        subtitleLabel.textColor = palette.secondaryText.nsColor
        subtitleLabel.maximumNumberOfLines = 2
        subtitleLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        subtitleLabel.translatesAutoresizingMaskIntoConstraints = false

        control.translatesAutoresizingMaskIntoConstraints = false
        control.setContentHuggingPriority(.required, for: .horizontal)
        control.setContentCompressionResistancePriority(.required, for: .horizontal)
        registerPaletteDescendants(in: control, into: row)

        row.onPaletteUpdate = { [weak titleLabel, weak subtitleLabel] nextPalette in
            titleLabel?.textColor = nextPalette.primaryText.nsColor
            subtitleLabel?.textColor = nextPalette.secondaryText.nsColor
        }

        row.addSubview(titleRow)
        row.addSubview(subtitleLabel)
        row.addSubview(control)

        NSLayoutConstraint.activate([
            row.heightAnchor.constraint(greaterThanOrEqualToConstant: 62),

            titleRow.topAnchor.constraint(equalTo: row.topAnchor, constant: 13),
            titleRow.leadingAnchor.constraint(equalTo: row.leadingAnchor, constant: leadingInset),
            titleRow.trailingAnchor.constraint(lessThanOrEqualTo: control.leadingAnchor, constant: -UISpacing.xl),

            subtitleLabel.topAnchor.constraint(equalTo: titleRow.bottomAnchor, constant: 3),
            subtitleLabel.leadingAnchor.constraint(equalTo: row.leadingAnchor, constant: leadingInset),
            subtitleLabel.trailingAnchor.constraint(lessThanOrEqualTo: control.leadingAnchor, constant: -UISpacing.xl),
            subtitleLabel.bottomAnchor.constraint(equalTo: row.bottomAnchor, constant: -13),

            control.trailingAnchor.constraint(equalTo: row.trailingAnchor, constant: -UISpacing.xl),
            control.centerYAnchor.constraint(equalTo: row.centerYAnchor),
        ])

        if registerInFormBuilder {
            paletteUpdatables.append(row)
            searchableRows.append(row)
        }
        return (row, subtitleLabel)
    }

    private func registerPaletteDescendants(in view: NSView, into row: SettingsRowContainerView) {
        if let updatable = view as? any PaletteUpdatable {
            row.registerPaletteChild(updatable)
            return
        }
        for subview in view.subviews {
            registerPaletteDescendants(in: subview, into: row)
        }
    }
}
