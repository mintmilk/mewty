import AppKit
import Foundation

// MARK: - Miniature Terminal Preview Drawing (High-Craft CoreGraphics)

@MainActor
private final class ThemeMiniPreviewView: NSView {
    private let previewTheme: MewtyTheme
    private var badgeText: String?
    private var showCheckmark: Bool = false
    private var accentColor: MewtyColor

    init(previewTheme: MewtyTheme, accentColor: MewtyColor) {
        self.previewTheme = previewTheme
        self.accentColor = accentColor
        super.init(frame: .zero)
        wantsLayer = true
        layer?.cornerRadius = 8
        layer?.masksToBounds = true
        translatesAutoresizingMaskIntoConstraints = false
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func updateOverlay(showCheckmark: Bool, badgeText: String?, accentColor: MewtyColor) {
        self.showCheckmark = showCheckmark
        self.badgeText = badgeText
        self.accentColor = accentColor
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }

        let rect = bounds
        let t = previewTheme

        // 1. Window background (or rich frosted desktop mesh for Glass/Acrylic themes)
        if t.windowMaterial.isTranslucent || t.terminalBackgroundIsTransparent {
            let c1 = t.isDark
                ? MewtyColor(r8: 0x3D, g8: 0x4A, b8: 0x69).nsColor
                : MewtyColor(r8: 0xDF, g8: 0xEA, b8: 0xFA).nsColor
            let c2 = t.isDark
                ? MewtyColor(r8: 0x1E, g8: 0x23, b8: 0x34).nsColor
                : MewtyColor(r8: 0xF5, g8: 0xF2, b8: 0xFA).nsColor
            if let gradient = NSGradient(starting: c1, ending: c2) {
                gradient.draw(in: rect, angle: -32)
            }
            // Soft luminous orb to convey real glass depth
            let orbColor = (t.isDark ? t.accent : MewtyColor.white).withAlpha(t.isDark ? 0.16 : 0.35)
            ctx.setFillColor(orbColor.cgColor)
            ctx.fillEllipse(in: CGRect(x: rect.width * 0.45, y: rect.height * 0.25, width: rect.width * 0.65, height: rect.height * 0.9))
        } else {
            ctx.setFillColor(t.windowBackground.cgColor)
            ctx.fill(rect)
        }

        // 2. Left Sidebar
        let sidebarWidth: CGFloat = 46
        let sidebarRect = CGRect(x: 0, y: 0, width: sidebarWidth, height: rect.height)
        if t.sidebarBackground.alpha > 0.04 {
            ctx.setFillColor(t.sidebarBackground.cgColor)
            ctx.fill(sidebarRect)
        } else if t.sidebarMaterial.isTranslucent {
            let tint = (t.isDark ? MewtyColor.white : MewtyColor.black).withAlpha(t.isDark ? 0.09 : 0.045)
            ctx.setFillColor(tint.cgColor)
            ctx.fill(sidebarRect)
        }

        // Traffic lights
        let dotY = rect.height - 10.5
        let trafficColors: [MewtyColor] = [
            MewtyColor(r8: 0xFF, g8: 0x5F, b8: 0x57),
            MewtyColor(r8: 0xFE, g8: 0xBC, b8: 0x2E),
            MewtyColor(r8: 0x28, g8: 0xC8, b8: 0x40),
        ]
        for (idx, c) in trafficColors.enumerated() {
            ctx.setFillColor(c.cgColor)
            ctx.fillEllipse(in: CGRect(x: 6.5 + CGFloat(idx) * 6.2, y: dotY, width: 3.8, height: 3.8))
        }

        // Active tab pill
        let activeRowRect = CGRect(x: 5, y: rect.height - 27, width: sidebarWidth - 10, height: 11.5)
        let tabRadius = min(4.0, max(2.5, t.tabCornerRadius * 0.45))
        let activePath = CGPath(roundedRect: activeRowRect, cornerWidth: tabRadius, cornerHeight: tabRadius, transform: nil)
        ctx.setFillColor(t.tabActiveBackground.cgColor)
        ctx.addPath(activePath)
        ctx.fillPath()
        if let activeBorder = t.tabActiveBorder {
            ctx.setStrokeColor(activeBorder.cgColor)
            ctx.setLineWidth(0.75)
            ctx.addPath(activePath)
            ctx.strokePath()
        }
        if t.tabIndicator == .bar {
            ctx.setFillColor(t.tabIndicatorColor.cgColor)
            ctx.fill(CGRect(x: activeRowRect.minX + 1.5, y: activeRowRect.minY + 2.5, width: 1.8, height: 6.5))
        }
        ctx.setFillColor(t.success.cgColor)
        ctx.fillEllipse(in: CGRect(x: activeRowRect.minX + 5.5, y: activeRowRect.midY - 1.6, width: 3.2, height: 3.2))
        ctx.setFillColor(t.tabActiveForeground.withAlpha(0.88).cgColor)
        ctx.fill(CGRect(x: activeRowRect.minX + 11.5, y: activeRowRect.midY - 1.2, width: 18, height: 2.4))

        // Inactive tab rows
        let row2Y = rect.height - 42
        ctx.setFillColor(t.warning.cgColor)
        ctx.fillEllipse(in: CGRect(x: 10.5, y: row2Y + 4, width: 3.2, height: 3.2))
        ctx.setFillColor(t.tabForeground.withAlpha(0.60).cgColor)
        ctx.fill(CGRect(x: 16.5, y: row2Y + 4.4, width: 15, height: 2.2))

        let row3Y = rect.height - 55
        ctx.setFillColor(t.tertiary.withAlpha(0.65).cgColor)
        ctx.fillEllipse(in: CGRect(x: 10.5, y: row3Y + 4, width: 3.2, height: 3.2))
        ctx.fill(CGRect(x: 16.5, y: row3Y + 4.4, width: 19, height: 2.2))

        // Sidebar divider
        if let divider = t.sidebarDividerColor {
            ctx.setFillColor(divider.cgColor)
            ctx.fill(CGRect(x: sidebarWidth, y: 0, width: 0.75, height: rect.height))
        }

        // 3. Terminal Stage (Normal or Floating Card)
        let stageRect = CGRect(x: sidebarWidth + 0.75, y: 0, width: rect.width - sidebarWidth - 0.75, height: rect.height)
        let termRect: CGRect
        if t.container.isCard {
            termRect = stageRect.insetBy(dx: 7, dy: 6.5)
            let cardRadius = min(7.5, max(4, t.container.cornerRadius * 0.45))
            let cardPath = CGPath(roundedRect: termRect, cornerWidth: cardRadius, cornerHeight: cardRadius, transform: nil)
            ctx.saveGState()
            if t.container.hasShadow {
                ctx.setShadow(
                    offset: CGSize(width: 0, height: -1.5),
                    blur: 4,
                    color: NSColor.black.withAlphaComponent(t.isDark ? 0.35 : 0.16).cgColor
                )
            }
            ctx.setFillColor((t.container.background ?? t.terminalBackground).cgColor)
            ctx.addPath(cardPath)
            ctx.fillPath()
            ctx.restoreGState()

            if let border = t.container.borderColor {
                ctx.setStrokeColor(border.cgColor)
                ctx.setLineWidth(0.75)
                ctx.addPath(cardPath)
                ctx.strokePath()
            }
        } else {
            termRect = stageRect
            if !t.terminalBackgroundIsTransparent {
                ctx.setFillColor(t.terminalBackground.cgColor)
                ctx.fill(termRect)
            }
        }

        // 4. Stylized syntax-highlighted terminal lines
        let p = t.terminalPalette
        let cRed = p.count > 1 ? p[1] : t.danger
        let cGreen = p.count > 2 ? p[2] : t.success
        let cYellow = p.count > 3 ? p[3] : t.warning
        let cBlue = p.count > 4 ? p[4] : t.accent
        let cMagenta = p.count > 5 ? p[5] : t.accent
        let cCyan = p.count > 6 ? p[6] : t.accent

        let x0 = termRect.minX + 9
        let lineH: CGFloat = 3.2

        func drawBar(x: CGFloat, y: CGFloat, w: CGFloat, color: MewtyColor) {
            let maxW = max(0, termRect.maxX - 9 - x)
            let clampedW = min(w, maxW)
            guard clampedW > 1 else { return }
            let barRect = CGRect(x: x, y: y, width: clampedW, height: lineH)
            let path = CGPath(roundedRect: barRect, cornerWidth: 1.6, cornerHeight: 1.6, transform: nil)
            ctx.setFillColor(color.cgColor)
            ctx.addPath(path)
            ctx.fillPath()
        }

        let y1 = termRect.maxY - 15
        drawBar(x: x0, y: y1, w: 9, color: t.accent)
        drawBar(x: x0 + 13, y: y1, w: 36, color: t.terminalForeground)
        drawBar(x: x0 + 53, y: y1, w: 22, color: cCyan)

        let y2 = y1 - 11
        drawBar(x: x0, y: y2, w: 18, color: cGreen)
        drawBar(x: x0 + 22, y: y2, w: 48, color: t.terminalForeground.withAlpha(0.72))

        let y3 = y2 - 11
        drawBar(x: x0, y: y3, w: 14, color: cBlue)
        drawBar(x: x0 + 18, y: y3, w: 28, color: cMagenta)
        drawBar(x: x0 + 50, y: y3, w: 24, color: cYellow)

        let y4 = y3 - 11
        drawBar(x: x0, y: y4, w: 16, color: cRed)
        drawBar(x: x0 + 20, y: y4, w: 22, color: t.secondary)
        let cursorColor = t.cursorColor ?? t.terminalForeground
        ctx.setFillColor(cursorColor.cgColor)
        let cursorRect = CGRect(x: x0 + 46, y: y4 - 1.0, width: 4.5, height: 5.5)
        let cursorPath = CGPath(roundedRect: cursorRect, cornerWidth: 1, cornerHeight: 1, transform: nil)
        ctx.addPath(cursorPath)
        ctx.fillPath()

        // 5. Optional subtle material micro-pill (bottom-right) ONLY for special Card / Glass styles
        let specialTag: String? = {
            if t.container.isCard { return "Card" }
            if t.terminalBackgroundIsTransparent || t.windowMaterial.isTranslucent || t.sidebarMaterial.isTranslucent {
                return "Glass"
            }
            return nil
        }()
        if let specialTag {
            let attr = NSAttributedString(
                string: specialTag,
                attributes: [
                    .font: NSFont.systemFont(ofSize: 8.5, weight: .semibold),
                    .foregroundColor: (t.isDark ? MewtyColor.white : MewtyColor.black).withAlpha(0.78).nsColor,
                ]
            )
            let size = attr.size()
            let pillRect = CGRect(
                x: rect.maxX - size.width - 14,
                y: 6,
                width: size.width + 9,
                height: 14
            )
            let pillPath = CGPath(roundedRect: pillRect, cornerWidth: 7, cornerHeight: 7, transform: nil)
            let pillBg = (t.isDark ? MewtyColor.black : MewtyColor.white).withAlpha(t.isDark ? 0.52 : 0.78)
            ctx.setFillColor(pillBg.cgColor)
            ctx.addPath(pillPath)
            ctx.fillPath()
            attr.draw(at: NSPoint(x: pillRect.minX + 4.5, y: pillRect.minY + (pillRect.height - size.height) / 2))
        }

        // 6. Top-right active selection badge (clean checkmark circle OR Light/Dark dual-slot pill)
        if let badgeText, !badgeText.isEmpty {
            let attr = NSAttributedString(
                string: badgeText,
                attributes: [
                    .font: NSFont.systemFont(ofSize: 9, weight: .semibold),
                    .foregroundColor: NSColor.white,
                ]
            )
            let size = attr.size()
            let pillRect = CGRect(
                x: rect.maxX - size.width - 16,
                y: rect.maxY - 22,
                width: size.width + 11,
                height: 16
            )
            let pillPath = CGPath(roundedRect: pillRect, cornerWidth: 8, cornerHeight: 8, transform: nil)
            ctx.saveGState()
            ctx.setShadow(offset: CGSize(width: 0, height: -1), blur: 3, color: NSColor.black.withAlphaComponent(0.32).cgColor)
            ctx.setFillColor(accentColor.cgColor)
            ctx.addPath(pillPath)
            ctx.fillPath()
            ctx.restoreGState()
            attr.draw(at: NSPoint(x: pillRect.minX + 5.5, y: pillRect.minY + (pillRect.height - size.height) / 2))
        } else if showCheckmark {
            let circleRect = CGRect(x: rect.maxX - 24, y: rect.maxY - 24, width: 18, height: 18)
            ctx.saveGState()
            ctx.setShadow(offset: CGSize(width: 0, height: -1), blur: 3, color: NSColor.black.withAlphaComponent(0.35).cgColor)
            ctx.setFillColor(accentColor.cgColor)
            ctx.fillEllipse(in: circleRect)
            ctx.restoreGState()

            ctx.setStrokeColor(NSColor.white.cgColor)
            ctx.setLineWidth(1.8)
            ctx.setLineCap(.round)
            ctx.setLineJoin(.round)
            ctx.move(to: CGPoint(x: circleRect.minX + 5.0, y: circleRect.midY - 0.3))
            ctx.addLine(to: CGPoint(x: circleRect.minX + 7.8, y: circleRect.minY + 5.8))
            ctx.addLine(to: CGPoint(x: circleRect.maxX - 4.8, y: circleRect.maxY - 5.8))
            ctx.strokePath()
        }

        // Subtle crisp inner edge frame
        ctx.setStrokeColor((t.isDark ? MewtyColor.white : MewtyColor.black).withAlpha(0.11).cgColor)
        ctx.setLineWidth(0.75)
        let outerPath = CGPath(roundedRect: rect.insetBy(dx: 0.375, dy: 0.375), cornerWidth: 8, cornerHeight: 8, transform: nil)
        ctx.addPath(outerPath)
        ctx.strokePath()
    }
}

// MARK: - Single Refined Theme Swatch Card

@MainActor
private final class ThemeSwatchCardView: NSView {
    let cardTheme: MewtyTheme
    private let onSelect: (MewtyTheme) -> Void

    private var palette: SettingsPalette
    private var badgeText: String?
    private var isActiveCard: Bool
    private var showCheckmark: Bool

    private let previewView: ThemeMiniPreviewView
    private let nameLabel = NSTextField(labelWithString: "")
    private let swatchStack = NSStackView()

    private var isHovered = false
    private var trackingArea: NSTrackingArea?

    init(
        cardTheme: MewtyTheme,
        palette: SettingsPalette,
        isActiveCard: Bool,
        showCheckmark: Bool,
        badgeText: String?,
        onSelect: @escaping (MewtyTheme) -> Void
    ) {
        self.cardTheme = cardTheme
        self.palette = palette
        self.isActiveCard = isActiveCard
        self.showCheckmark = showCheckmark
        self.badgeText = badgeText
        self.onSelect = onSelect
        self.previewView = ThemeMiniPreviewView(previewTheme: cardTheme, accentColor: palette.accent)
        super.init(frame: .zero)
        setup()
        applyPalette(palette)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    private func setup() {
        wantsLayer = true
        layer?.cornerRadius = 12
        layer?.borderWidth = 0.75
        translatesAutoresizingMaskIntoConstraints = false
        toolTip = cardTheme.description ?? "\(cardTheme.name) (\(cardTheme.isDark ? "Dark" : "Light"))"

        addSubview(previewView)

        nameLabel.stringValue = cardTheme.name
        nameLabel.font = NSFont.systemFont(ofSize: 12.5, weight: .medium)
        nameLabel.lineBreakMode = .byTruncatingTail
        nameLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        nameLabel.translatesAutoresizingMaskIntoConstraints = false
        addSubview(nameLabel)

        swatchStack.orientation = .horizontal
        swatchStack.alignment = .centerY
        swatchStack.spacing = 3.5
        swatchStack.translatesAutoresizingMaskIntoConstraints = false
        for color in cardTheme.swatchColors.prefix(5) {
            let dot = NSView()
            dot.wantsLayer = true
            dot.layer?.cornerRadius = 3.5
            dot.layer?.backgroundColor = color.cgColor
            dot.layer?.borderWidth = 0.5
            dot.layer?.borderColor = (cardTheme.isDark ? MewtyColor.white : MewtyColor.black).withAlpha(0.18).cgColor
            dot.translatesAutoresizingMaskIntoConstraints = false
            NSLayoutConstraint.activate([
                dot.widthAnchor.constraint(equalToConstant: 7),
                dot.heightAnchor.constraint(equalToConstant: 7),
            ])
            swatchStack.addArrangedSubview(dot)
        }
        addSubview(swatchStack)

        NSLayoutConstraint.activate([
            heightAnchor.constraint(equalToConstant: 132),

            previewView.topAnchor.constraint(equalTo: topAnchor, constant: 6),
            previewView.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 6),
            previewView.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -6),
            previewView.heightAnchor.constraint(equalToConstant: 84),

            nameLabel.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 10),
            nameLabel.trailingAnchor.constraint(lessThanOrEqualTo: swatchStack.leadingAnchor, constant: -6),
            nameLabel.centerYAnchor.constraint(equalTo: previewView.bottomAnchor, constant: 20),

            swatchStack.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -10),
            swatchStack.centerYAnchor.constraint(equalTo: nameLabel.centerYAnchor),
        ])
    }

    func updateSelection(isActiveCard: Bool, showCheckmark: Bool, badgeText: String?, palette: SettingsPalette) {
        self.isActiveCard = isActiveCard
        self.showCheckmark = showCheckmark
        self.badgeText = badgeText
        applyPalette(palette)
    }

    func applyPalette(_ palette: SettingsPalette) {
        self.palette = palette
        previewView.updateOverlay(showCheckmark: showCheckmark, badgeText: badgeText, accentColor: palette.accent)

        if isActiveCard {
            layer?.backgroundColor = palette.isDark
                ? MewtyColor.white.withAlpha(0.065).cgColor
                : palette.accent.withAlpha(0.05).cgColor
            layer?.borderWidth = 1.75
            layer?.borderColor = palette.accent.cgColor
        } else if isHovered {
            layer?.backgroundColor = palette.isDark
                ? MewtyColor.white.withAlpha(0.05).cgColor
                : MewtyColor.black.withAlpha(0.025).cgColor
            layer?.borderWidth = 0.75
            layer?.borderColor = palette.controlHighlightBorder.cgColor
        } else {
            layer?.backgroundColor = palette.isDark
                ? MewtyColor.white.withAlpha(0.024).cgColor
                : MewtyColor.black.withAlpha(0.014).cgColor
            layer?.borderWidth = 0.75
            layer?.borderColor = palette.cardBorder.cgColor
        }

        nameLabel.textColor = isActiveCard ? palette.primaryText.nsColor : palette.primaryText.withAlpha(0.84).nsColor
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
        applyPalette(palette)
    }

    override func mouseExited(with _: NSEvent) {
        isHovered = false
        applyPalette(palette)
    }

    override func mouseDown(with _: NSEvent) {
        onSelect(cardTheme)
    }
}

// MARK: - Embeddable Theme Gallery Section (Inside Settings -> Appearance)

@MainActor
public final class ThemeSwatchGridView: NSView, NSTextFieldDelegate {
    private enum ModeFilter: Int {
        case all = 0
        case light = 1
        case dark = 2
    }

    private let themeManager: ThemeManager
    private var palette: SettingsPalette
    private var currentFilter: ModeFilter = .all

    private let autoRow = NSView()
    private let autoTitleLabel = NSTextField(labelWithString: "Use Separated Theme for Dark Mode")
    private let autoSubtitleLabel = NSTextField(labelWithString: "")
    private let autoSwitch = NSSwitch()
    private let autoDivider = NSView()

    private let controlsRow = NSStackView()
    private var filterSegment: OttySegmentedControl!
    private let searchContainer = NSView()
    private let searchIcon = NSImageView()
    private let searchField = NSTextField()
    private let searchClearButton = NSButton()
    private let reloadButton = NSView()
    private let reloadIcon = NSImageView()

    private let gridRowsStack = NSStackView()
    private var cardViews: [ThemeSwatchCardView] = []

    public init(themeManager: ThemeManager = .shared) {
        self.themeManager = themeManager
        self.palette = SettingsPalette(theme: themeManager.activeTheme)
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        setupHierarchy()
        rebuildCards()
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
        searchField.stringValue = query
        rebuildCards()
    }

    public func applyTheme(_ theme: MewtyTheme) {
        palette = SettingsPalette(theme: theme)

        filterSegment.applyPalette(palette)

        searchContainer.layer?.backgroundColor = palette.sidebarSearchFill.cgColor
        searchIcon.contentTintColor = palette.tertiaryText.nsColor
        searchField.textColor = palette.primaryText.nsColor
        searchField.placeholderAttributedString = NSAttributedString(
            string: "Filter themes",
            attributes: [
                .font: NSFont.systemFont(ofSize: 12),
                .foregroundColor: palette.tertiaryText.nsColor,
            ]
        )
        searchClearButton.contentTintColor = palette.tertiaryText.nsColor

        reloadButton.layer?.backgroundColor = palette.controlFill.cgColor
        reloadButton.layer?.borderColor = palette.controlBorder.cgColor
        reloadIcon.contentTintColor = palette.secondaryText.nsColor

        autoTitleLabel.textColor = palette.primaryText.nsColor
        autoSubtitleLabel.textColor = palette.secondaryText.nsColor
        autoSwitch.state = themeManager.followSystemAppearance ? .on : .off
        autoDivider.layer?.backgroundColor = palette.divider.cgColor

        updateSummaryLabels()
        for card in cardViews {
            let state = cardSelectionState(for: card.cardTheme)
            card.updateSelection(
                isActiveCard: state.isActive,
                showCheckmark: state.showCheckmark,
                badgeText: state.badge,
                palette: palette
            )
        }
    }

    private func setupHierarchy() {
        // 1. Auto Light / Dark row
        autoRow.translatesAutoresizingMaskIntoConstraints = false
        autoTitleLabel.font = NSFont.systemFont(ofSize: 13.5, weight: .regular)
        autoTitleLabel.translatesAutoresizingMaskIntoConstraints = false
        autoSubtitleLabel.font = NSFont.systemFont(ofSize: 12, weight: .regular)
        autoSubtitleLabel.translatesAutoresizingMaskIntoConstraints = false
        autoSwitch.controlSize = .regular
        autoSwitch.target = self
        autoSwitch.action = #selector(handleAutoSwitchChanged)
        autoSwitch.translatesAutoresizingMaskIntoConstraints = false

        autoRow.addSubview(autoTitleLabel)
        autoRow.addSubview(autoSubtitleLabel)
        autoRow.addSubview(autoSwitch)
        addSubview(autoRow)

        autoDivider.wantsLayer = true
        autoDivider.translatesAutoresizingMaskIntoConstraints = false
        addSubview(autoDivider)

        // 2. Segmented filter + capsule search + reload button
        filterSegment = OttySegmentedControl(
            titles: ["All", "Light", "Dark"],
            selectedIndex: 0,
            palette: palette,
            height: 28
        ) { [weak self] idx in
            guard let mode = ModeFilter(rawValue: idx) else { return }
            self?.currentFilter = mode
            self?.rebuildCards()
        }

        searchContainer.wantsLayer = true
        searchContainer.layer?.cornerRadius = 14
        searchContainer.translatesAutoresizingMaskIntoConstraints = false

        let searchCfg = NSImage.SymbolConfiguration(pointSize: 11, weight: .medium)
        searchIcon.image = NSImage(systemSymbolName: "magnifyingglass", accessibilityDescription: "Filter")?
            .withSymbolConfiguration(searchCfg)
        searchIcon.translatesAutoresizingMaskIntoConstraints = false
        searchContainer.addSubview(searchIcon)

        searchField.isBordered = false
        searchField.drawsBackground = false
        searchField.focusRingType = .none
        searchField.font = NSFont.systemFont(ofSize: 12)
        searchField.delegate = self
        searchField.translatesAutoresizingMaskIntoConstraints = false
        searchContainer.addSubview(searchField)

        let clearCfg = NSImage.SymbolConfiguration(pointSize: 11, weight: .medium)
        searchClearButton.image = NSImage(systemSymbolName: "xmark.circle.fill", accessibilityDescription: "Clear")?
            .withSymbolConfiguration(clearCfg)
        searchClearButton.isBordered = false
        searchClearButton.target = self
        searchClearButton.action = #selector(handleClearSearch)
        searchClearButton.isHidden = true
        searchClearButton.translatesAutoresizingMaskIntoConstraints = false
        searchContainer.addSubview(searchClearButton)

        // Circular reload icon button
        reloadButton.wantsLayer = true
        reloadButton.layer?.cornerRadius = 14
        reloadButton.layer?.borderWidth = 0.5
        reloadButton.toolTip = "Reload themes from ~/.config/otty/themes/"
        reloadButton.translatesAutoresizingMaskIntoConstraints = false

        let reloadCfg = NSImage.SymbolConfiguration(pointSize: 11, weight: .medium)
        reloadIcon.image = NSImage(systemSymbolName: "arrow.clockwise", accessibilityDescription: "Reload")?
            .withSymbolConfiguration(reloadCfg)
        reloadIcon.translatesAutoresizingMaskIntoConstraints = false
        reloadButton.addSubview(reloadIcon)

        let reloadClick = NSClickGestureRecognizer(target: self, action: #selector(handleReloadThemes))
        reloadButton.addGestureRecognizer(reloadClick)

        controlsRow.orientation = .horizontal
        controlsRow.alignment = .centerY
        controlsRow.spacing = 10
        controlsRow.translatesAutoresizingMaskIntoConstraints = false
        controlsRow.addArrangedSubview(filterSegment)
        controlsRow.addArrangedSubview(searchContainer)
        controlsRow.addArrangedSubview(reloadButton)
        addSubview(controlsRow)

        // 3. 3-column swatch grid
        gridRowsStack.orientation = .vertical
        gridRowsStack.alignment = .leading
        gridRowsStack.spacing = 12
        gridRowsStack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(gridRowsStack)

        NSLayoutConstraint.activate([
            autoRow.topAnchor.constraint(equalTo: topAnchor, constant: 2),
            autoRow.leadingAnchor.constraint(equalTo: leadingAnchor),
            autoRow.trailingAnchor.constraint(equalTo: trailingAnchor),
            autoRow.heightAnchor.constraint(equalToConstant: 62),

            autoTitleLabel.topAnchor.constraint(equalTo: autoRow.topAnchor, constant: 13),
            autoTitleLabel.leadingAnchor.constraint(equalTo: autoRow.leadingAnchor, constant: 20),
            autoTitleLabel.trailingAnchor.constraint(lessThanOrEqualTo: autoSwitch.leadingAnchor, constant: -16),

            autoSubtitleLabel.topAnchor.constraint(equalTo: autoTitleLabel.bottomAnchor, constant: 3),
            autoSubtitleLabel.leadingAnchor.constraint(equalTo: autoTitleLabel.leadingAnchor),
            autoSubtitleLabel.trailingAnchor.constraint(lessThanOrEqualTo: autoSwitch.leadingAnchor, constant: -16),

            autoSwitch.trailingAnchor.constraint(equalTo: autoRow.trailingAnchor, constant: -20),
            autoSwitch.centerYAnchor.constraint(equalTo: autoRow.centerYAnchor),

            autoDivider.topAnchor.constraint(equalTo: autoRow.bottomAnchor),
            autoDivider.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 20),
            autoDivider.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -20),
            autoDivider.heightAnchor.constraint(equalToConstant: 1),

            controlsRow.topAnchor.constraint(equalTo: autoDivider.bottomAnchor, constant: 14),
            controlsRow.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 20),
            controlsRow.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -20),

            searchContainer.heightAnchor.constraint(equalToConstant: 28),
            searchContainer.widthAnchor.constraint(greaterThanOrEqualToConstant: 120),
            searchIcon.leadingAnchor.constraint(equalTo: searchContainer.leadingAnchor, constant: 10),
            searchIcon.centerYAnchor.constraint(equalTo: searchContainer.centerYAnchor),
            searchField.leadingAnchor.constraint(equalTo: searchIcon.trailingAnchor, constant: 6),
            searchField.trailingAnchor.constraint(equalTo: searchClearButton.leadingAnchor, constant: -4),
            searchField.centerYAnchor.constraint(equalTo: searchContainer.centerYAnchor),
            searchClearButton.trailingAnchor.constraint(equalTo: searchContainer.trailingAnchor, constant: -8),
            searchClearButton.centerYAnchor.constraint(equalTo: searchContainer.centerYAnchor),
            searchClearButton.widthAnchor.constraint(equalToConstant: 16),

            reloadButton.widthAnchor.constraint(equalToConstant: 28),
            reloadButton.heightAnchor.constraint(equalToConstant: 28),
            reloadIcon.centerXAnchor.constraint(equalTo: reloadButton.centerXAnchor),
            reloadIcon.centerYAnchor.constraint(equalTo: reloadButton.centerYAnchor),

            gridRowsStack.topAnchor.constraint(equalTo: controlsRow.bottomAnchor, constant: 14),
            gridRowsStack.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 20),
            gridRowsStack.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -20),
            gridRowsStack.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -20),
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

    public func rebuildCards() {
        for subview in gridRowsStack.arrangedSubviews {
            gridRowsStack.removeArrangedSubview(subview)
            subview.removeFromSuperview()
        }
        cardViews.removeAll()

        let query = searchField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        searchClearButton.isHidden = query.isEmpty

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

        if filtered.isEmpty {
            let emptyLabel = NSTextField(labelWithString: "No matching themes")
            emptyLabel.font = NSFont.systemFont(ofSize: 13, weight: .regular)
            emptyLabel.textColor = palette.secondaryText.nsColor
            emptyLabel.alignment = .center
            emptyLabel.translatesAutoresizingMaskIntoConstraints = false
            gridRowsStack.addArrangedSubview(emptyLabel)
            emptyLabel.widthAnchor.constraint(equalTo: gridRowsStack.widthAnchor).isActive = true
            emptyLabel.heightAnchor.constraint(equalToConstant: 72).isActive = true
            updateSummaryLabels()
            return
        }

        let columns = 3
        var idx = 0
        while idx < filtered.count {
            let rowStack = NSStackView()
            rowStack.orientation = .horizontal
            rowStack.distribution = .fillEqually
            rowStack.spacing = 12
            rowStack.translatesAutoresizingMaskIntoConstraints = false

            for col in 0 ..< columns {
                let itemIdx = idx + col
                if itemIdx < filtered.count {
                    let theme = filtered[itemIdx]
                    let state = cardSelectionState(for: theme)
                    let card = ThemeSwatchCardView(
                        cardTheme: theme,
                        palette: palette,
                        isActiveCard: state.isActive,
                        showCheckmark: state.showCheckmark,
                        badgeText: state.badge
                    ) { [weak self] picked in
                        self?.themeManager.selectTheme(named: picked.name, respectAutoSlots: true)
                    }
                    cardViews.append(card)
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

    @objc private func handleAutoSwitchChanged() {
        themeManager.setFollowSystemAppearance(autoSwitch.state == .on)
    }

    @objc private func handleReloadThemes() {
        themeManager.reloadThemes()
        rebuildCards()
    }

    @objc private func handleClearSearch() {
        searchField.stringValue = ""
        rebuildCards()
    }

    public func controlTextDidChange(_: Notification) {
        rebuildCards()
    }
}
