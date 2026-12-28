import AppKit
import Foundation

// MARK: - Refined Neutral + Subtle-Ambient Settings Palette

/// Calm, high-craft macOS native elevation palette for the Settings window.
/// Mirrors Otty's disciplined graphite/porcelain hierarchy while blending a subtle ~5%
/// ambient hue from the active terminal theme so Settings always feels cohesive yet crisp.
@MainActor
public struct SettingsPalette: Sendable {
    public let isDark: Bool
    public let accent: WispColor
    public let success: WispColor
    public let warning: WispColor
    public let danger: WispColor

    public let canvas: WispColor
    public let cardSurface: WispColor
    public let cardBorder: WispColor
    public let cardInnerTopHighlight: WispColor
    public let divider: WispColor
    public let verticalDivider: WispColor

    public let sidebarTint: WispColor
    public let sidebarSelectionFill: WispColor
    public let sidebarSelectionBorder: WispColor
    public let sidebarHoverFill: WispColor
    public let sidebarSearchFill: WispColor
    public let sidebarSearchFocusBorder: WispColor

    public let controlFill: WispColor
    public let controlHoverFill: WispColor
    public let controlPressedFill: WispColor
    public let controlBorder: WispColor
    public let controlHighlightBorder: WispColor

    public let segmentedTrackFill: WispColor
    public let segmentedSelectedFill: WispColor
    public let segmentedSelectedBorder: WispColor

    public let inputFill: WispColor
    public let inputBorder: WispColor
    public let rowHoverFill: WispColor
    public let searchMatchTint: WispColor

    public let primaryText: WispColor
    public let secondaryText: WispColor
    public let tertiaryText: WispColor
    public let groupHeaderText: WispColor

    public init(theme: WispTheme) {
        self.isDark = theme.isDark
        self.accent = theme.accent
        self.success = theme.success
        self.warning = theme.warning
        self.danger = theme.danger

        let ambientBase = theme.terminalBackground.withAlpha(1.0)

        if theme.isDark {
            let pureCanvas = WispColor(r8: 0x15, g8: 0x15, b8: 0x17)
            let pureCard = WispColor(r8: 0x1D, g8: 0x1E, b8: 0x21)
            self.canvas = pureCanvas.blended(withFraction: 0.06, of: ambientBase)
            self.cardSurface = pureCard.blended(withFraction: 0.05, of: ambientBase)
            self.cardBorder = WispColor.white.withAlpha(0.075)
            self.cardInnerTopHighlight = WispColor.white.withAlpha(0.05)
            self.divider = WispColor.white.withAlpha(0.055)
            self.verticalDivider = WispColor.white.withAlpha(0.07)

            self.sidebarTint = WispColor(r8: 0x14, g8: 0x14, b8: 0x18).withAlpha(0.16)
            self.sidebarSelectionFill = WispColor.white.withAlpha(0.105)
            self.sidebarSelectionBorder = WispColor.white.withAlpha(0.085)
            self.sidebarHoverFill = WispColor.white.withAlpha(0.055)
            self.sidebarSearchFill = WispColor.white.withAlpha(0.085)
            self.sidebarSearchFocusBorder = theme.accent.withAlpha(0.65)

            self.controlFill = WispColor.white.withAlpha(0.08)
            self.controlHoverFill = WispColor.white.withAlpha(0.125)
            self.controlPressedFill = WispColor.white.withAlpha(0.165)
            self.controlBorder = WispColor.white.withAlpha(0.10)
            self.controlHighlightBorder = WispColor.white.withAlpha(0.18)

            self.segmentedTrackFill = WispColor.black.withAlpha(0.28)
            self.segmentedSelectedFill = WispColor.white.withAlpha(0.13)
            self.segmentedSelectedBorder = WispColor.white.withAlpha(0.11)

            self.inputFill = WispColor.black.withAlpha(0.26)
            self.inputBorder = WispColor.white.withAlpha(0.10)
            self.rowHoverFill = WispColor.white.withAlpha(0.022)
            self.searchMatchTint = theme.accent.withAlpha(0.09)

            self.primaryText = WispColor.white.withAlpha(0.92)
            self.secondaryText = WispColor.white.withAlpha(0.50)
            self.tertiaryText = WispColor.white.withAlpha(0.36)
            self.groupHeaderText = WispColor.white.withAlpha(0.45)
        } else {
            let pureCanvas = WispColor(r8: 0xF4, g8: 0xF5, b8: 0xF7)
            let pureCard = WispColor(r8: 0xFF, g8: 0xFF, b8: 0xFF)
            self.canvas = pureCanvas.blended(withFraction: 0.04, of: ambientBase)
            self.cardSurface = pureCard
            self.cardBorder = WispColor.black.withAlpha(0.075)
            self.cardInnerTopHighlight = WispColor.white.withAlpha(0.90)
            self.divider = WispColor.black.withAlpha(0.06)
            self.verticalDivider = WispColor.black.withAlpha(0.08)

            self.sidebarTint = WispColor(r8: 0xF4, g8: 0xF5, b8: 0xF8).withAlpha(0.12)
            self.sidebarSelectionFill = WispColor.black.withAlpha(0.075)
            self.sidebarSelectionBorder = WispColor.black.withAlpha(0.06)
            self.sidebarHoverFill = WispColor.black.withAlpha(0.04)
            self.sidebarSearchFill = WispColor.black.withAlpha(0.055)
            self.sidebarSearchFocusBorder = theme.accent.withAlpha(0.65)

            self.controlFill = WispColor.black.withAlpha(0.048)
            self.controlHoverFill = WispColor.black.withAlpha(0.082)
            self.controlPressedFill = WispColor.black.withAlpha(0.115)
            self.controlBorder = WispColor.black.withAlpha(0.09)
            self.controlHighlightBorder = WispColor.black.withAlpha(0.15)

            self.segmentedTrackFill = WispColor.black.withAlpha(0.055)
            self.segmentedSelectedFill = WispColor.white
            self.segmentedSelectedBorder = WispColor.black.withAlpha(0.08)

            self.inputFill = WispColor.black.withAlpha(0.032)
            self.inputBorder = WispColor.black.withAlpha(0.10)
            self.rowHoverFill = WispColor.black.withAlpha(0.018)
            self.searchMatchTint = theme.accent.withAlpha(0.07)

            self.primaryText = WispColor.black.withAlpha(0.88)
            self.secondaryText = WispColor.black.withAlpha(0.52)
            self.tertiaryText = WispColor.black.withAlpha(0.36)
            self.groupHeaderText = WispColor.black.withAlpha(0.46)
        }
    }
}

// MARK: - Circular App Emblem Badge (Settings Titlebar)

@MainActor
final class OttyAppBadgeView: NSView {
    private var palette: SettingsPalette

    init(palette: SettingsPalette) {
        self.palette = palette
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            widthAnchor.constraint(equalToConstant: 20),
            heightAnchor.constraint(equalToConstant: 20),
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func applyPalette(_ palette: SettingsPalette) {
        self.palette = palette
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }

        let circleRect = bounds.insetBy(dx: 0.75, dy: 0.75)
        let fill = palette.isDark
            ? WispColor.white.withAlpha(0.14)
            : WispColor.black.withAlpha(0.10)
        let stroke = palette.isDark
            ? WispColor.white.withAlpha(0.16)
            : WispColor.black.withAlpha(0.12)

        ctx.setFillColor(fill.cgColor)
        ctx.fillEllipse(in: circleRect)
        ctx.setStrokeColor(stroke.cgColor)
        ctx.setLineWidth(0.75)
        ctx.strokeEllipse(in: circleRect)

        // Minimal `>_` glyph + subtle accent spark dot
        let glyphColor = palette.isDark
            ? WispColor.white.withAlpha(0.82)
            : WispColor.black.withAlpha(0.72)
        ctx.setStrokeColor(glyphColor.cgColor)
        ctx.setLineWidth(1.35)
        ctx.setLineCap(.round)
        ctx.setLineJoin(.round)

        // `>` chevron
        ctx.move(to: CGPoint(x: 6.2, y: 12.6))
        ctx.addLine(to: CGPoint(x: 9.0, y: 10.0))
        ctx.addLine(to: CGPoint(x: 6.2, y: 7.4))
        ctx.strokePath()

        // `_` underscore
        ctx.move(to: CGPoint(x: 10.4, y: 7.4))
        ctx.addLine(to: CGPoint(x: 13.6, y: 7.4))
        ctx.strokePath()

        // Tiny spark dot
        ctx.setFillColor(palette.accent.withAlpha(0.95).cgColor)
        ctx.fillEllipse(in: CGRect(x: 12.2, y: 11.4, width: 2.3, height: 2.3))
    }
}

// MARK: - Top Scroll Edge Gradient Mask

@MainActor
final class SettingsTopFadeOverlayView: NSView {
    private var fadeColor: NSColor = .clear

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        translatesAutoresizingMaskIntoConstraints = false
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func hitTest(_: NSPoint) -> NSView? { nil }

    func setFadeColor(_ color: NSColor) {
        fadeColor = color
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        guard let gradient = NSGradient(
            starting: fadeColor.withAlphaComponent(0.0),
            ending: fadeColor.withAlphaComponent(0.96)
        ) else { return }
        gradient.draw(in: bounds, angle: 90)
    }
}

// MARK: - Custom Otty Full-Capsule Dropdown (`Tab ↕`, `Escape Key ↕`)

@MainActor
final class OttyCapsulePopUpView: NSView {
    private let titles: [String]
    private var selectedIndex: Int
    private var palette: SettingsPalette
    private let onSelectIndex: (Int) -> Void

    private let titleLabel = NSTextField(labelWithString: "")
    private let chevronView = NSImageView()
    private var isHovered = false
    private var isPressed = false
    private var trackingArea: NSTrackingArea?

    init(
        titles: [String],
        selectedIndex: Int,
        palette: SettingsPalette,
        minWidth: CGFloat = 136,
        onSelectIndex: @escaping (Int) -> Void
    ) {
        self.titles = titles
        self.selectedIndex = max(0, min(selectedIndex, max(0, titles.count - 1)))
        self.palette = palette
        self.onSelectIndex = onSelectIndex
        super.init(frame: .zero)

        wantsLayer = true
        layer?.cornerRadius = 15
        layer?.borderWidth = 0.75
        translatesAutoresizingMaskIntoConstraints = false

        titleLabel.stringValue = titles.indices.contains(self.selectedIndex) ? titles[self.selectedIndex] : ""
        titleLabel.font = NSFont.systemFont(ofSize: 12.5, weight: .regular)
        titleLabel.lineBreakMode = .byTruncatingTail
        titleLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        titleLabel.translatesAutoresizingMaskIntoConstraints = false

        let cfg = NSImage.SymbolConfiguration(pointSize: 9.5, weight: .semibold)
        chevronView.image = NSImage(systemSymbolName: "chevron.up.chevron.down", accessibilityDescription: nil)?
            .withSymbolConfiguration(cfg)
        chevronView.translatesAutoresizingMaskIntoConstraints = false

        addSubview(titleLabel)
        addSubview(chevronView)

        NSLayoutConstraint.activate([
            heightAnchor.constraint(equalToConstant: 30),
            widthAnchor.constraint(greaterThanOrEqualToConstant: minWidth),

            titleLabel.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 14),
            titleLabel.trailingAnchor.constraint(lessThanOrEqualTo: chevronView.leadingAnchor, constant: -10),
            titleLabel.centerYAnchor.constraint(equalTo: centerYAnchor),

            chevronView.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -11),
            chevronView.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
        applyStyle()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    private func applyStyle() {
        if isPressed {
            layer?.backgroundColor = palette.controlPressedFill.cgColor
            layer?.borderColor = palette.controlHighlightBorder.cgColor
        } else if isHovered {
            layer?.backgroundColor = palette.controlHoverFill.cgColor
            layer?.borderColor = palette.controlHighlightBorder.cgColor
        } else {
            layer?.backgroundColor = palette.controlFill.cgColor
            layer?.borderColor = palette.controlBorder.cgColor
        }
        titleLabel.textColor = palette.primaryText.nsColor
        chevronView.contentTintColor = palette.secondaryText.nsColor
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
        isPressed = false
        applyStyle()
    }

    override func mouseDown(with _: NSEvent) {
        isPressed = true
        applyStyle()

        let menu = NSMenu()
        menu.autoenablesItems = false
        menu.font = NSFont.systemFont(ofSize: 13)
        for (idx, title) in titles.enumerated() {
            let item = NSMenuItem(title: title, action: #selector(handleMenuItem(_:)), keyEquivalent: "")
            item.target = self
            item.tag = idx
            item.state = (idx == selectedIndex) ? .on : .off
            menu.addItem(item)
        }
        menu.minimumWidth = max(bounds.width, 150)

        let anchorPoint = NSPoint(x: 0, y: -4)
        menu.popUp(positioning: nil, at: anchorPoint, in: self)

        isPressed = false
        applyStyle()
    }

    @objc private func handleMenuItem(_ sender: NSMenuItem) {
        let idx = sender.tag
        guard titles.indices.contains(idx) else { return }
        selectedIndex = idx
        titleLabel.stringValue = titles[idx]
        onSelectIndex(idx)
    }
}

// MARK: - Tactile Capsule Action Button (`Update Now`, `Install Hooks`, `Reset`)

@MainActor
final class OttyCapsuleButton: NSView {
    enum Style {
        case secondary
        case accent
        case destructive
    }

    var onClick: (() -> Void)?

    private var palette: SettingsPalette
    private let style: Style
    private let label = NSTextField(labelWithString: "")
    private var isHovered = false
    private var isPressed = false
    private var trackingArea: NSTrackingArea?

    init(title: String, palette: SettingsPalette, style: Style = .secondary) {
        self.palette = palette
        self.style = style
        super.init(frame: .zero)

        wantsLayer = true
        layer?.cornerRadius = 15
        layer?.borderWidth = 0.75
        translatesAutoresizingMaskIntoConstraints = false

        label.stringValue = title
        label.font = NSFont.systemFont(ofSize: 12.5, weight: .medium)
        label.translatesAutoresizingMaskIntoConstraints = false
        addSubview(label)

        NSLayoutConstraint.activate([
            heightAnchor.constraint(equalToConstant: 30),
            label.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 15),
            label.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -15),
            label.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
        applyStyle()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func setTitle(_ title: String) {
        label.stringValue = title
    }

    private func applyStyle() {
        switch style {
        case .secondary:
            if isPressed {
                layer?.backgroundColor = palette.controlPressedFill.cgColor
            } else if isHovered {
                layer?.backgroundColor = palette.controlHoverFill.cgColor
            } else {
                layer?.backgroundColor = palette.controlFill.cgColor
            }
            layer?.borderColor = (isHovered ? palette.controlHighlightBorder : palette.controlBorder).cgColor
            label.textColor = palette.primaryText.nsColor

        case .accent:
            let baseAlpha: CGFloat = palette.isDark ? 0.22 : 0.14
            let alpha = isPressed ? baseAlpha + 0.14 : (isHovered ? baseAlpha + 0.08 : baseAlpha)
            layer?.backgroundColor = palette.accent.withAlpha(alpha).cgColor
            layer?.borderColor = palette.accent.withAlpha(isHovered ? 0.55 : 0.35).cgColor
            label.textColor = palette.isDark ? palette.accent.blended(withFraction: 0.28, of: .white).nsColor : palette.accent.nsColor

        case .destructive:
            let baseAlpha: CGFloat = palette.isDark ? 0.14 : 0.09
            let alpha = isPressed ? baseAlpha + 0.14 : (isHovered ? baseAlpha + 0.08 : baseAlpha)
            layer?.backgroundColor = palette.danger.withAlpha(alpha).cgColor
            layer?.borderColor = palette.danger.withAlpha(isHovered ? 0.50 : 0.30).cgColor
            label.textColor = palette.danger.nsColor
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
        isPressed = false
        applyStyle()
    }

    override func mouseDown(with _: NSEvent) {
        isPressed = true
        applyStyle()
    }

    override func mouseUp(with event: NSEvent) {
        let inside = bounds.contains(convert(event.locationInWindow, from: nil))
        isPressed = false
        applyStyle()
        if inside {
            onClick?()
        }
    }
}

// MARK: - Segmented Pill Control (2–4 Option Choices)

@MainActor
final class OttySegmentedControl: NSView {
    private var titles: [String]
    private var selectedIndex: Int
    private var palette: SettingsPalette
    private let onSelectIndex: (Int) -> Void

    private let stack = NSStackView()
    private var segments: [SegmentItemView] = []

    @MainActor
    private final class SegmentItemView: NSView {
        let index: Int
        var onClick: ((Int) -> Void)?
        var isSelected: Bool = false { didSet { applyStyle() } }
        private var palette: SettingsPalette
        private let label = NSTextField(labelWithString: "")
        private var isHovered = false
        private var trackingArea: NSTrackingArea?

        init(index: Int, title: String, palette: SettingsPalette, cornerRadius: CGFloat) {
            self.index = index
            self.palette = palette
            super.init(frame: .zero)
            wantsLayer = true
            layer?.cornerRadius = cornerRadius
            translatesAutoresizingMaskIntoConstraints = false

            label.stringValue = title
            label.font = NSFont.systemFont(ofSize: 12, weight: .medium)
            label.alignment = .center
            label.translatesAutoresizingMaskIntoConstraints = false
            addSubview(label)

            NSLayoutConstraint.activate([
                label.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 11),
                label.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -11),
                label.centerYAnchor.constraint(equalTo: centerYAnchor),
            ])
            applyStyle()
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) {
            fatalError("init(coder:) has not been implemented")
        }

        func setTitle(_ title: String) {
            label.stringValue = title
        }

        func applyPalette(_ palette: SettingsPalette) {
            self.palette = palette
            applyStyle()
        }

        private func applyStyle() {
            if isSelected {
                layer?.backgroundColor = palette.segmentedSelectedFill.cgColor
                layer?.borderWidth = 0.5
                layer?.borderColor = palette.segmentedSelectedBorder.cgColor
                if !palette.isDark {
                    layer?.shadowColor = NSColor.black.cgColor
                    layer?.shadowOpacity = 0.08
                    layer?.shadowRadius = 2.5
                    layer?.shadowOffset = CGSize(width: 0, height: -0.5)
                } else {
                    layer?.shadowOpacity = 0
                }
                label.textColor = palette.primaryText.nsColor
                label.font = NSFont.systemFont(ofSize: 12, weight: .medium)
            } else if isHovered {
                layer?.backgroundColor = palette.sidebarHoverFill.cgColor
                layer?.borderWidth = 0
                layer?.shadowOpacity = 0
                label.textColor = palette.primaryText.withAlpha(0.85).nsColor
                label.font = NSFont.systemFont(ofSize: 12, weight: .regular)
            } else {
                layer?.backgroundColor = NSColor.clear.cgColor
                layer?.borderWidth = 0
                layer?.shadowOpacity = 0
                label.textColor = palette.secondaryText.nsColor
                label.font = NSFont.systemFont(ofSize: 12, weight: .regular)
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
            onClick?(index)
        }
    }

    init(
        titles: [String],
        selectedIndex: Int,
        palette: SettingsPalette,
        height: CGFloat = 30,
        onSelectIndex: @escaping (Int) -> Void
    ) {
        self.titles = titles
        self.selectedIndex = max(0, min(selectedIndex, max(0, titles.count - 1)))
        self.palette = palette
        self.onSelectIndex = onSelectIndex
        super.init(frame: .zero)

        wantsLayer = true
        layer?.cornerRadius = height / 2
        layer?.borderWidth = 0.5
        translatesAutoresizingMaskIntoConstraints = false

        stack.orientation = .horizontal
        stack.alignment = .centerY
        stack.spacing = 2
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)

        let itemHeight = height - 6
        let itemRadius = itemHeight / 2

        for (idx, title) in titles.enumerated() {
            let item = SegmentItemView(index: idx, title: title, palette: palette, cornerRadius: itemRadius)
            item.isSelected = (idx == self.selectedIndex)
            item.onClick = { [weak self] picked in
                self?.select(index: picked, notify: true)
            }
            segments.append(item)
            stack.addArrangedSubview(item)
            item.heightAnchor.constraint(equalToConstant: itemHeight).isActive = true
        }

        NSLayoutConstraint.activate([
            heightAnchor.constraint(equalToConstant: height),
            stack.topAnchor.constraint(equalTo: topAnchor, constant: 3),
            stack.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -3),
            stack.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 3),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -3),
        ])
        applyPalette(palette)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func setTitles(_ newTitles: [String]) {
        guard newTitles.count == segments.count else { return }
        titles = newTitles
        for (idx, title) in newTitles.enumerated() {
            segments[idx].setTitle(title)
        }
    }

    func select(index: Int, notify: Bool) {
        guard segments.indices.contains(index) else { return }
        selectedIndex = index
        for (i, seg) in segments.enumerated() {
            seg.isSelected = (i == index)
        }
        if notify {
            onSelectIndex(index)
        }
    }

    func applyPalette(_ palette: SettingsPalette) {
        self.palette = palette
        layer?.backgroundColor = palette.segmentedTrackFill.cgColor
        layer?.borderColor = palette.controlBorder.cgColor
        for seg in segments {
            seg.applyPalette(palette)
        }
    }
}

// MARK: - Precision Stepped Slider with Tabular Readout Badge

@MainActor
final class OttySteppedSliderControl: NSView {
    private let values: [Double]
    private var selectedIndex: Int
    private let formatValue: (Double) -> String
    private var palette: SettingsPalette
    private let onChange: (Double) -> Void

    private let trackView: SliderTrackCanvas
    private let readoutPill = NSView()
    private let readoutLabel = NSTextField(labelWithString: "")

    @MainActor
    private final class SliderTrackCanvas: NSView {
        var stepCount: Int
        var currentIndex: Int { didSet { needsDisplay = true } }
        var palette: SettingsPalette { didSet { needsDisplay = true } }
        var onStepSelected: ((Int) -> Void)?

        private var isDragging = false
        private var isHovered = false
        private var trackingArea: NSTrackingArea?

        init(stepCount: Int, currentIndex: Int, palette: SettingsPalette) {
            self.stepCount = max(2, stepCount)
            self.currentIndex = currentIndex
            self.palette = palette
            super.init(frame: .zero)
            translatesAutoresizingMaskIntoConstraints = false
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) {
            fatalError("init(coder:) has not been implemented")
        }

        private func fractionForCurrentIndex() -> CGFloat {
            guard stepCount > 1 else { return 0 }
            return CGFloat(currentIndex) / CGFloat(stepCount - 1)
        }

        override func draw(_ dirtyRect: NSRect) {
            super.draw(dirtyRect)
            guard let ctx = NSGraphicsContext.current?.cgContext else { return }

            let inset: CGFloat = 8
            let trackWidth = max(1, bounds.width - inset * 2)
            let trackHeight: CGFloat = 4
            let trackY = bounds.midY - trackHeight / 2
            let trackRect = CGRect(x: inset, y: trackY, width: trackWidth, height: trackHeight)

            // Unfilled track
            let trackPath = CGPath(roundedRect: trackRect, cornerWidth: 2, cornerHeight: 2, transform: nil)
            ctx.setFillColor(palette.controlHoverFill.cgColor)
            ctx.addPath(trackPath)
            ctx.fillPath()

            // Filled active track
            let frac = fractionForCurrentIndex()
            let filledWidth = max(4, trackWidth * frac)
            let filledRect = CGRect(x: inset, y: trackY, width: filledWidth, height: trackHeight)
            let filledPath = CGPath(roundedRect: filledRect, cornerWidth: 2, cornerHeight: 2, transform: nil)
            ctx.setFillColor(palette.accent.cgColor)
            ctx.addPath(filledPath)
            ctx.fillPath()

            // Crisp circular knob with subtle shadow
            let knobSize: CGFloat = isDragging ? 15.5 : (isHovered ? 14.5 : 13.5)
            let knobCenterX = inset + trackWidth * frac
            let knobRect = CGRect(
                x: knobCenterX - knobSize / 2,
                y: bounds.midY - knobSize / 2,
                width: knobSize,
                height: knobSize
            )

            ctx.saveGState()
            ctx.setShadow(
                offset: CGSize(width: 0, height: -1),
                blur: 3,
                color: NSColor.black.withAlphaComponent(palette.isDark ? 0.45 : 0.22).cgColor
            )
            ctx.setFillColor(NSColor.white.cgColor)
            ctx.fillEllipse(in: knobRect)
            ctx.restoreGState()

            ctx.setStrokeColor(WispColor.black.withAlpha(palette.isDark ? 0.15 : 0.14).cgColor)
            ctx.setLineWidth(0.5)
            ctx.strokeEllipse(in: knobRect)
        }

        private func updateFromEvent(_ event: NSEvent) {
            let point = convert(event.locationInWindow, from: nil)
            let inset: CGFloat = 8
            let trackWidth = max(1, bounds.width - inset * 2)
            let ratio = max(0, min(1, (point.x - inset) / trackWidth))
            let newIdx = Int(round(ratio * CGFloat(stepCount - 1)))
            if newIdx != currentIndex {
                currentIndex = newIdx
                onStepSelected?(newIdx)
            }
        }

        override func mouseDown(with event: NSEvent) {
            isDragging = true
            updateFromEvent(event)
            needsDisplay = true
        }

        override func mouseDragged(with event: NSEvent) {
            updateFromEvent(event)
        }

        override func mouseUp(with _: NSEvent) {
            isDragging = false
            needsDisplay = true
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
            needsDisplay = true
        }

        override func mouseExited(with _: NSEvent) {
            isHovered = false
            needsDisplay = true
        }
    }

    init(
        values: [Double],
        selectedValue: Double,
        formatValue: @escaping (Double) -> String,
        palette: SettingsPalette,
        trackWidth: CGFloat = 116,
        onChange: @escaping (Double) -> Void
    ) {
        self.values = values
        self.formatValue = formatValue
        self.palette = palette
        self.onChange = onChange

        var bestIdx = 0
        var bestDiff = Double.greatestFiniteMagnitude
        for (i, val) in values.enumerated() {
            let diff = abs(val - selectedValue)
            if diff < bestDiff {
                bestDiff = diff
                bestIdx = i
            }
        }
        self.selectedIndex = bestIdx
        self.trackView = SliderTrackCanvas(stepCount: values.count, currentIndex: bestIdx, palette: palette)

        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false

        trackView.onStepSelected = { [weak self] newIdx in
            guard let self, self.values.indices.contains(newIdx) else { return }
            self.selectedIndex = newIdx
            let val = self.values[newIdx]
            self.readoutLabel.stringValue = self.formatValue(val)
            self.onChange(val)
        }

        readoutPill.wantsLayer = true
        readoutPill.layer?.cornerRadius = 12
        readoutPill.layer?.backgroundColor = palette.controlFill.cgColor
        readoutPill.layer?.borderWidth = 0.5
        readoutPill.layer?.borderColor = palette.controlBorder.cgColor
        readoutPill.translatesAutoresizingMaskIntoConstraints = false

        readoutLabel.stringValue = values.indices.contains(bestIdx) ? formatValue(values[bestIdx]) : ""
        readoutLabel.font = NSFont.monospacedDigitSystemFont(ofSize: 11.5, weight: .medium)
        readoutLabel.textColor = palette.primaryText.nsColor
        readoutLabel.alignment = .center
        readoutLabel.translatesAutoresizingMaskIntoConstraints = false
        readoutPill.addSubview(readoutLabel)

        addSubview(trackView)
        addSubview(readoutPill)

        NSLayoutConstraint.activate([
            heightAnchor.constraint(equalToConstant: 30),

            trackView.leadingAnchor.constraint(equalTo: leadingAnchor),
            trackView.centerYAnchor.constraint(equalTo: centerYAnchor),
            trackView.widthAnchor.constraint(equalToConstant: trackWidth),
            trackView.heightAnchor.constraint(equalToConstant: 24),

            readoutPill.leadingAnchor.constraint(equalTo: trackView.trailingAnchor, constant: 10),
            readoutPill.trailingAnchor.constraint(equalTo: trailingAnchor),
            readoutPill.centerYAnchor.constraint(equalTo: centerYAnchor),
            readoutPill.heightAnchor.constraint(equalToConstant: 24),
            readoutPill.widthAnchor.constraint(greaterThanOrEqualToConstant: 52),

            readoutLabel.leadingAnchor.constraint(equalTo: readoutPill.leadingAnchor, constant: 8),
            readoutLabel.trailingAnchor.constraint(equalTo: readoutPill.trailingAnchor, constant: -8),
            readoutLabel.centerYAnchor.constraint(equalTo: readoutPill.centerYAnchor),
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }
}

// MARK: - Regular macOS Switch (Full Proportions Matching Otty)

@MainActor
final class OttySwitch: NSSwitch {
    var onToggle: ((Bool) -> Void)?

    init(isOn: Bool, onToggle: @escaping (Bool) -> Void) {
        self.onToggle = onToggle
        super.init(frame: .zero)
        controlSize = .regular
        state = isOn ? .on : .off
        target = self
        action = #selector(handleChanged)
        translatesAutoresizingMaskIntoConstraints = false
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    @objc private func handleChanged() {
        onToggle?(state == .on)
    }
}

// MARK: - Refined Recessed Text Input with Focus Ring

@MainActor
final class OttyTextInputView: NSView, NSTextFieldDelegate {
    private let textField = NSTextField()
    private let palette: SettingsPalette
    private let onCommit: (String) -> Void
    private var isFocused = false

    init(
        value: String,
        placeholder: String,
        width: CGFloat = 200,
        palette: SettingsPalette,
        monospaced: Bool = true,
        onCommit: @escaping (String) -> Void
    ) {
        self.palette = palette
        self.onCommit = onCommit
        super.init(frame: .zero)

        wantsLayer = true
        layer?.cornerRadius = 8
        layer?.borderWidth = 0.75
        layer?.backgroundColor = palette.inputFill.cgColor
        layer?.borderColor = palette.inputBorder.cgColor
        translatesAutoresizingMaskIntoConstraints = false

        textField.stringValue = value
        textField.isBordered = false
        textField.drawsBackground = false
        textField.focusRingType = .none
        textField.font = monospaced
            ? NSFont.monospacedSystemFont(ofSize: 12, weight: .regular)
            : NSFont.systemFont(ofSize: 12.5, weight: .regular)
        textField.textColor = palette.primaryText.nsColor
        textField.placeholderAttributedString = NSAttributedString(
            string: placeholder,
            attributes: [
                .font: NSFont.systemFont(ofSize: 12),
                .foregroundColor: palette.tertiaryText.nsColor,
            ]
        )
        textField.delegate = self
        textField.translatesAutoresizingMaskIntoConstraints = false
        addSubview(textField)

        NSLayoutConstraint.activate([
            widthAnchor.constraint(equalToConstant: width),
            heightAnchor.constraint(equalToConstant: 30),
            textField.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 10),
            textField.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -10),
            textField.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func controlTextDidBeginEditing(_: Notification) {
        isFocused = true
        layer?.borderWidth = 1.25
        layer?.borderColor = palette.sidebarSearchFocusBorder.cgColor
    }

    func controlTextDidEndEditing(_: Notification) {
        isFocused = false
        layer?.borderWidth = 0.75
        layer?.borderColor = palette.inputBorder.cgColor
        onCommit(textField.stringValue)
    }

    func control(_: NSControl, textView _: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
        if commandSelector == #selector(NSResponder.insertNewline(_:)) {
            window?.makeFirstResponder(nil)
            return true
        }
        return false
    }
}

// MARK: - Interactive `?` Help Popover Badge

@MainActor
final class OttyHelpBadgeButton: NSView {
    private let helpText: String
    private let palette: SettingsPalette
    private let iconView = NSImageView()
    private var isHovered = false
    private var trackingArea: NSTrackingArea?
    private var popover: NSPopover?

    init(helpText: String, palette: SettingsPalette) {
        self.helpText = helpText
        self.palette = palette
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        toolTip = helpText

        let cfg = NSImage.SymbolConfiguration(pointSize: 12.5, weight: .regular)
        iconView.image = NSImage(systemSymbolName: "questionmark.circle", accessibilityDescription: "More info")?
            .withSymbolConfiguration(cfg)
        iconView.contentTintColor = palette.tertiaryText.nsColor
        iconView.translatesAutoresizingMaskIntoConstraints = false
        addSubview(iconView)

        NSLayoutConstraint.activate([
            widthAnchor.constraint(equalToConstant: 16),
            heightAnchor.constraint(equalToConstant: 16),
            iconView.centerXAnchor.constraint(equalTo: centerXAnchor),
            iconView.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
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
        iconView.contentTintColor = palette.primaryText.withAlpha(0.75).nsColor
    }

    override func mouseExited(with _: NSEvent) {
        isHovered = false
        iconView.contentTintColor = palette.tertiaryText.nsColor
    }

    override func mouseDown(with _: NSEvent) {
        if let existing = popover, existing.isShown {
            existing.close()
            popover = nil
            return
        }

        let pop = NSPopover()
        pop.behavior = .transient
        pop.animates = true

        let vc = NSViewController()
        let container = NSView(frame: NSRect(x: 0, y: 0, width: 256, height: 10))
        container.translatesAutoresizingMaskIntoConstraints = false

        let text = NSTextField(wrappingLabelWithString: helpText)
        text.font = NSFont.systemFont(ofSize: 12, weight: .regular)
        text.textColor = palette.primaryText.nsColor
        text.preferredMaxLayoutWidth = 232
        text.translatesAutoresizingMaskIntoConstraints = false
        container.addSubview(text)

        NSLayoutConstraint.activate([
            text.topAnchor.constraint(equalTo: container.topAnchor, constant: 12),
            text.bottomAnchor.constraint(equalTo: container.bottomAnchor, constant: -12),
            text.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 14),
            text.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -14),
            container.widthAnchor.constraint(lessThanOrEqualToConstant: 264),
        ])

        vc.view = container
        pop.contentViewController = vc
        pop.show(relativeTo: bounds, of: self, preferredEdge: .maxY)
        popover = pop
    }
}

// MARK: - Sculpted Individual Keycaps (`⌘` `⇧` `[`)

@MainActor
final class OttyKeycapGroupView: NSView {
    init(shortcut: String, palette: SettingsPalette) {
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false

        let stack = NSStackView()
        stack.orientation = .horizontal
        stack.alignment = .centerY
        stack.spacing = 4
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)

        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: topAnchor),
            stack.bottomAnchor.constraint(equalTo: bottomAnchor),
            stack.leadingAnchor.constraint(equalTo: leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor),
        ])

        let groups = shortcut.components(separatedBy: " / ")
        for (groupIdx, group) in groups.enumerated() {
            if groupIdx > 0 {
                let slash = NSTextField(labelWithString: "/")
                slash.font = NSFont.systemFont(ofSize: 11, weight: .regular)
                slash.textColor = palette.tertiaryText.nsColor
                stack.addArrangedSubview(slash)
            }

            let tokens = Self.tokenizeKeycaps(group)
            for token in tokens {
                if token == "–" {
                    let dash = NSTextField(labelWithString: "–")
                    dash.font = NSFont.systemFont(ofSize: 11, weight: .regular)
                    dash.textColor = palette.tertiaryText.nsColor
                    stack.addArrangedSubview(dash)
                } else {
                    stack.addArrangedSubview(Self.makeKeycap(token: token, palette: palette))
                }
            }
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    private static func tokenizeKeycaps(_ expr: String) -> [String] {
        let trimmed = expr.trimmingCharacters(in: .whitespaces)
        // Multi-word named keys like "Escape Key", "Right Arrow", "Tab or Right Arrow"
        if trimmed.contains(" ") && !trimmed.contains("–") {
            return [trimmed]
        }
        if trimmed.contains(" – ") {
            let parts = trimmed.components(separatedBy: " – ")
            var result: [String] = []
            for (i, p) in parts.enumerated() {
                if i > 0 { result.append("–") }
                result.append(contentsOf: tokenizeSingleCombo(p))
            }
            return result
        }
        return tokenizeSingleCombo(trimmed)
    }

    private static func tokenizeSingleCombo(_ combo: String) -> [String] {
        let modifiers: Set<Character> = ["⌘", "⇧", "⌥", "⌃"]
        var tokens: [String] = []
        var remainder = ""
        for ch in combo {
            if modifiers.contains(ch) {
                if !remainder.isEmpty {
                    tokens.append(remainder)
                    remainder = ""
                }
                tokens.append(String(ch))
            } else {
                remainder.append(ch)
            }
        }
        if !remainder.isEmpty {
            tokens.append(remainder)
        }
        return tokens
    }

    private static func makeKeycap(token: String, palette: SettingsPalette) -> NSView {
        let cap = NSView()
        cap.wantsLayer = true
        cap.layer?.cornerRadius = 6
        cap.layer?.backgroundColor = palette.controlFill.cgColor
        cap.layer?.borderWidth = 0.75
        cap.layer?.borderColor = palette.controlBorder.cgColor
        cap.layer?.shadowColor = NSColor.black.cgColor
        cap.layer?.shadowOpacity = palette.isDark ? 0.35 : 0.10
        cap.layer?.shadowRadius = 0.5
        cap.layer?.shadowOffset = CGSize(width: 0, height: -1)
        cap.translatesAutoresizingMaskIntoConstraints = false

        let label = NSTextField(labelWithString: token)
        label.font = NSFont.systemFont(ofSize: 11.5, weight: .medium)
        label.textColor = palette.primaryText.withAlpha(0.88).nsColor
        label.alignment = .center
        label.translatesAutoresizingMaskIntoConstraints = false
        cap.addSubview(label)

        let minW: CGFloat = token.count == 1 ? 24 : 34
        NSLayoutConstraint.activate([
            cap.heightAnchor.constraint(equalToConstant: 24),
            cap.widthAnchor.constraint(greaterThanOrEqualToConstant: minW),
            label.leadingAnchor.constraint(equalTo: cap.leadingAnchor, constant: 7),
            label.trailingAnchor.constraint(equalTo: cap.trailingAnchor, constant: -7),
            label.centerYAnchor.constraint(equalTo: cap.centerYAnchor),
        ])
        return cap
    }
}

// MARK: - Live Terminal Typography & Cursor Preview Banner (Appearance)

@MainActor
final class OttyTypographyPreviewView: NSView {
    private var theme: WispTheme
    private var settingsValues: WispSettingsValues
    private var palette: SettingsPalette

    init(theme: WispTheme, settingsValues: WispSettingsValues, palette: SettingsPalette) {
        self.theme = theme
        self.settingsValues = settingsValues
        self.palette = palette
        super.init(frame: .zero)
        wantsLayer = true
        layer?.cornerRadius = 11
        layer?.masksToBounds = true
        layer?.borderWidth = 0.75
        layer?.borderColor = palette.cardBorder.cgColor
        translatesAutoresizingMaskIntoConstraints = false

        NSLayoutConstraint.activate([
            heightAnchor.constraint(equalToConstant: 116),
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func update(theme: WispTheme, settingsValues: WispSettingsValues, palette: SettingsPalette) {
        self.theme = theme
        self.settingsValues = settingsValues
        self.palette = palette
        layer?.borderColor = palette.cardBorder.cgColor
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }

        let opacity = theme.terminalBackgroundIsTransparent
            ? 0.72
            : CGFloat(max(50, min(100, settingsValues.backgroundOpacityPercent))) / 100.0

        // Subtle wallpaper gradient behind canvas when opacity < 100% or transparent theme
        if opacity < 0.99 || theme.windowMaterial.isTranslucent {
            let c1 = theme.isDark
                ? WispColor(r8: 0x3A, g8: 0x45, b8: 0x60).nsColor
                : WispColor(r8: 0xD9, g8: 0xE5, b8: 0xF5).nsColor
            let c2 = theme.isDark
                ? WispColor(r8: 0x22, g8: 0x26, b8: 0x36).nsColor
                : WispColor(r8: 0xF0, g8: 0xEC, b8: 0xF5).nsColor
            if let gradient = NSGradient(starting: c1, ending: c2) {
                gradient.draw(in: bounds, angle: -25)
            }
        }

        let termBg = theme.terminalBackground.withAlpha(opacity)
        ctx.setFillColor(termBg.cgColor)
        ctx.fill(bounds)

        // Subtle padding guide box so Horizontal/Vertical padding changes are immediately visible!
        let padX = CGFloat(min(max(settingsValues.windowPaddingX, 0), 28)) + 10
        let padY = CGFloat(min(max(settingsValues.windowPaddingY, 0), 22)) + 8

        let fontSize = CGFloat(min(max(settingsValues.fontSize, 10), 20))
        let weight: NSFont.Weight = settingsValues.fontThicken ? .medium : .regular
        let customName = settingsValues.fontFamily.trimmingCharacters(in: .whitespacesAndNewlines)
        let font: NSFont = {
            if !customName.isEmpty, let custom = NSFont(name: customName, size: fontSize) {
                return custom
            }
            return NSFont.monospacedSystemFont(ofSize: fontSize, weight: weight)
        }()

        let paletteColors = theme.terminalPalette
        let cGreen = (paletteColors.count > 2 ? paletteColors[2] : theme.success).nsColor
        let cBlue = (paletteColors.count > 4 ? paletteColors[4] : theme.accent).nsColor
        let cCyan = (paletteColors.count > 6 ? paletteColors[6] : theme.accent).nsColor
        let cFg = theme.terminalForeground.nsColor
        let cMuted = theme.secondary.nsColor

        let line1 = NSMutableAttributedString()
        line1.append(NSAttributedString(string: "~/Wisp ", attributes: [.font: font, .foregroundColor: cCyan]))
        line1.append(NSAttributedString(string: "main ", attributes: [.font: font, .foregroundColor: cBlue]))
        line1.append(NSAttributedString(string: "❯ ", attributes: [.font: font, .foregroundColor: cGreen]))
        line1.append(NSAttributedString(string: "claude \"refactor settings ui\"", attributes: [.font: font, .foregroundColor: cFg]))

        let line2 = NSMutableAttributedString()
        line2.append(NSAttributedString(string: "● ", attributes: [.font: font, .foregroundColor: cGreen]))
        line2.append(NSAttributedString(string: "Ready · ", attributes: [.font: font, .foregroundColor: cMuted]))
        let promptPrefix = NSAttributedString(string: "swift test", attributes: [.font: font, .foregroundColor: cFg])
        line2.append(promptPrefix)

        let lineHeight = ceil(font.ascender - font.descender + font.leading) + 4
        let y1 = bounds.height - padY - lineHeight
        let y2 = y1 - lineHeight - 2

        line1.draw(at: NSPoint(x: padX, y: y1))
        line2.draw(at: NSPoint(x: padX, y: y2))

        // Draw cursor accurately matching `Block` / `Bar` / `Underline`
        let line2Width = line2.size().width
        let cursorX = padX + line2Width + 1.5
        let cursorColor = (theme.cursorColor ?? theme.terminalForeground).nsColor
        ctx.setFillColor(cursorColor.cgColor)

        switch settingsValues.cursorStyle {
        case .block:
            let charW = max(7, ceil(fontSize * 0.6))
            let rect = CGRect(x: cursorX, y: y2 + 2, width: charW, height: lineHeight - 3)
            let path = CGPath(roundedRect: rect, cornerWidth: 1.5, cornerHeight: 1.5, transform: nil)
            ctx.addPath(path)
            ctx.fillPath()
        case .bar:
            let rect = CGRect(x: cursorX, y: y2 + 2, width: 2.0, height: lineHeight - 3)
            ctx.fill(rect)
        case .underline:
            let charW = max(7, ceil(fontSize * 0.6))
            let rect = CGRect(x: cursorX, y: y2 + 2, width: charW, height: 2.2)
            ctx.fill(rect)
        }

        // Subtle corner pill indicating current font + opacity
        let fontLabel = customName.isEmpty ? "System Mono" : customName
        let metaText = "\(fontLabel) · \(Int(settingsValues.fontSize))pt · \(settingsValues.cursorStyle.displayTitle)"
        let metaAttr = NSAttributedString(
            string: metaText,
            attributes: [
                .font: NSFont.systemFont(ofSize: 10, weight: .medium),
                .foregroundColor: (theme.isDark ? WispColor.white : WispColor.black).withAlpha(0.42).nsColor,
            ]
        )
        let metaSize = metaAttr.size()
        metaAttr.draw(at: NSPoint(x: bounds.width - metaSize.width - 12, y: 8))
    }
}

// MARK: - Interactive Row Wrapper (Subtle Hover & Search Match Accent)

@MainActor
final class SettingsRowContainerView: NSView {
    private let palette: SettingsPalette
    private let isSearchMatch: Bool
    private var isHovered = false
    private var trackingArea: NSTrackingArea?
    private let accentBar = NSView()

    init(palette: SettingsPalette, isSearchMatch: Bool = false) {
        self.palette = palette
        self.isSearchMatch = isSearchMatch
        super.init(frame: .zero)
        wantsLayer = true
        translatesAutoresizingMaskIntoConstraints = false

        if isSearchMatch {
            accentBar.wantsLayer = true
            accentBar.layer?.cornerRadius = 1.5
            accentBar.layer?.backgroundColor = palette.accent.cgColor
            accentBar.translatesAutoresizingMaskIntoConstraints = false
            addSubview(accentBar)
            NSLayoutConstraint.activate([
                accentBar.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 5),
                accentBar.topAnchor.constraint(equalTo: topAnchor, constant: 12),
                accentBar.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -12),
                accentBar.widthAnchor.constraint(equalToConstant: 3),
            ])
        }
        applyBackground()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    private func applyBackground() {
        if isSearchMatch {
            layer?.backgroundColor = palette.searchMatchTint.cgColor
        } else if isHovered {
            layer?.backgroundColor = palette.rowHoverFill.cgColor
        } else {
            layer?.backgroundColor = NSColor.clear.cgColor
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
        applyBackground()
    }

    override func mouseExited(with _: NSEvent) {
        isHovered = false
        applyBackground()
    }
}
