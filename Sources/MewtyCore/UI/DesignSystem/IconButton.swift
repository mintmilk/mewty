import AppKit
import Foundation
import QuartzCore

/// Minimal SF Symbol icon button supporting quiet borderless chrome (`.ghost`)
/// as well as circular bordered toolbar pills (`.capsule`), optional active highlight,
/// unread badge dot, right-click / Option-click context menus, and VoiceOver support.
@MainActor
public final class IconButton: HoverTrackingView, PaletteUpdatable {
    public enum Style: Sendable {
        /// Quiet borderless rounded hover pill used in window headers and sidebars.
        case ghost
        /// Circular bordered pill button used alongside Settings controls (e.g. Reload Themes).
        case capsule
    }

    public var onClick: (() -> Void)? {
        get { onAction }
        set { onAction = newValue }
    }

    public var rightClickMenuProvider: (() -> NSMenu)?

    public var isActiveHighlight: Bool = false {
        didSet {
            guard isActiveHighlight != oldValue else { return }
            performAppearanceUpdate()
        }
    }

    public var showsBadgeDot: Bool = false {
        didSet { badgeDot.isHidden = !showsBadgeDot }
    }

    /// Optional semantic override for the badge dot color (defaults to `danger` when `nil`).
    public var badgeColor: MewtyColor? {
        didSet {
            guard badgeColor != oldValue else { return }
            performAppearanceUpdate()
        }
    }

    private enum ColorSource {
        case theme(MewtyTheme)
        case palette(SurfacePalette)
    }

    private var colorSource: ColorSource
    private let style: Style
    private let symbolView = NSImageView()
    private let badgeDot = NSView()
    private var symbolName: String
    private let symbolPointSize: CGFloat
    private let pillSize: CGFloat

    public init(
        symbolName: String,
        accessibilityDescription: String,
        theme: MewtyTheme,
        symbolPointSize: CGFloat = 12,
        pillSize: CGFloat = 24,
        style: Style = .ghost
    ) {
        self.symbolName = symbolName
        self.colorSource = .theme(theme)
        self.style = style
        self.symbolPointSize = symbolPointSize
        self.pillSize = pillSize
        super.init(frame: .zero)
        setup(accessibilityDescription: accessibilityDescription)
    }

    public init(
        symbolName: String,
        accessibilityDescription: String,
        palette: SurfacePalette,
        symbolPointSize: CGFloat = 11.5,
        pillSize: CGFloat = 28,
        style: Style = .capsule
    ) {
        self.symbolName = symbolName
        self.colorSource = .palette(palette)
        self.style = style
        self.symbolPointSize = symbolPointSize
        self.pillSize = pillSize
        super.init(frame: .zero)
        setup(accessibilityDescription: accessibilityDescription)
    }

    private func setup(accessibilityDescription: String) {
        tracksOutsideKeyWindow = (style == .ghost)
        translatesAutoresizingMaskIntoConstraints = false
        layer?.cornerRadius = (style == .capsule) ? UIRadius.pill(forHeight: pillSize) : 5
        layer?.borderWidth = (style == .capsule) ? 0.5 : 0
        setAccessibilityLabel(accessibilityDescription)

        symbolView.imageScaling = .scaleProportionallyDown
        symbolView.translatesAutoresizingMaskIntoConstraints = false
        updateSymbolImage(accessibilityDescription: accessibilityDescription)

        badgeDot.wantsLayer = true
        badgeDot.layer?.cornerRadius = 2.5
        badgeDot.isHidden = true
        badgeDot.translatesAutoresizingMaskIntoConstraints = false

        addSubview(symbolView)
        addSubview(badgeDot)

        NSLayoutConstraint.activate([
            widthAnchor.constraint(equalToConstant: pillSize),
            heightAnchor.constraint(equalToConstant: pillSize),

            symbolView.centerXAnchor.constraint(equalTo: centerXAnchor),
            symbolView.centerYAnchor.constraint(equalTo: centerYAnchor),

            badgeDot.widthAnchor.constraint(equalToConstant: 5),
            badgeDot.heightAnchor.constraint(equalToConstant: 5),
            badgeDot.topAnchor.constraint(equalTo: topAnchor, constant: 3),
            badgeDot.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -3),
        ])

        performAppearanceUpdate()
    }

    public func applyTheme(_ theme: MewtyTheme) {
        colorSource = .theme(theme)
        performAppearanceUpdate()
    }

    public func applyPalette(_ palette: SurfacePalette) {
        colorSource = .palette(palette)
        performAppearanceUpdate()
    }

    public func setSymbol(_ name: String, accessibilityDescription: String? = nil) {
        guard symbolName != name else { return }
        symbolName = name
        let desc = accessibilityDescription ?? accessibilityLabel() ?? toolTip ?? name
        setAccessibilityLabel(desc)
        updateSymbolImage(accessibilityDescription: desc)
    }

    private func updateSymbolImage(accessibilityDescription: String) {
        let config = NSImage.SymbolConfiguration(pointSize: symbolPointSize, weight: .medium)
        symbolView.image = NSImage(
            systemSymbolName: symbolName,
            accessibilityDescription: accessibilityDescription
        )?.withSymbolConfiguration(config)
    }

    public override func updateAppearance() {
        switch colorSource {
        case let .theme(theme):
            badgeDot.layer?.backgroundColor = (badgeColor ?? theme.danger.withAlpha(0.98)).cgColor
            switch style {
            case .ghost:
                if isPressed {
                    layer?.backgroundColor = theme.tabActiveBackground.cgColor
                    symbolView.contentTintColor = theme.foreground.withAlpha(0.96).nsColor
                } else if isActiveHighlight {
                    layer?.backgroundColor = theme.tabActiveBackground.cgColor
                    symbolView.contentTintColor = theme.tabActiveForeground.nsColor
                } else if isHovered {
                    layer?.backgroundColor = theme.tabHoverBackground.cgColor
                    symbolView.contentTintColor = theme.foreground.withAlpha(0.90).nsColor
                } else {
                    layer?.backgroundColor = NSColor.clear.cgColor
                    symbolView.contentTintColor = theme.secondary.withAlpha(0.86).nsColor
                }
            case .capsule:
                layer?.borderColor = theme.panelBorder.cgColor
                if isPressed {
                    layer?.backgroundColor = theme.tabActiveBackground.cgColor
                    symbolView.contentTintColor = theme.foreground.nsColor
                } else if isHovered {
                    layer?.backgroundColor = theme.tabHoverBackground.cgColor
                    symbolView.contentTintColor = theme.foreground.withAlpha(0.90).nsColor
                } else {
                    layer?.backgroundColor = theme.panelSurface.cgColor
                    symbolView.contentTintColor = theme.secondary.nsColor
                }
            }

        case let .palette(palette):
            badgeDot.layer?.backgroundColor = (badgeColor ?? palette.danger.withAlpha(0.98)).cgColor
            switch style {
            case .ghost:
                if isPressed {
                    layer?.backgroundColor = palette.controlPressedFill.cgColor
                    symbolView.contentTintColor = palette.primaryText.nsColor
                } else if isActiveHighlight {
                    layer?.backgroundColor = palette.sidebarSelectionFill.cgColor
                    symbolView.contentTintColor = palette.primaryText.nsColor
                } else if isHovered {
                    layer?.backgroundColor = palette.sidebarHoverFill.cgColor
                    symbolView.contentTintColor = palette.primaryText.withAlpha(0.90).nsColor
                } else {
                    layer?.backgroundColor = NSColor.clear.cgColor
                    symbolView.contentTintColor = palette.secondaryText.nsColor
                }
            case .capsule:
                if isPressed {
                    layer?.backgroundColor = palette.controlPressedFill.cgColor
                    layer?.borderColor = palette.controlHighlightBorder.cgColor
                    symbolView.contentTintColor = palette.primaryText.nsColor
                } else if isHovered {
                    layer?.backgroundColor = palette.controlHoverFill.cgColor
                    layer?.borderColor = palette.controlHighlightBorder.cgColor
                    symbolView.contentTintColor = palette.primaryText.nsColor
                } else {
                    layer?.backgroundColor = palette.controlFill.cgColor
                    layer?.borderColor = palette.controlBorder.cgColor
                    symbolView.contentTintColor = palette.secondaryText.nsColor
                }
            }
        }
    }

    public override func mouseDown(with event: NSEvent) {
        if event.modifierFlags.contains(.option), let menu = rightClickMenuProvider?() {
            setPressedState(false)
            NSMenu.popUpContextMenu(menu, with: event, for: self)
            return
        }
        super.mouseDown(with: event)
    }

    public override func rightMouseDown(with event: NSEvent) {
        setPressedState(false)
        if let menu = rightClickMenuProvider?() {
            NSMenu.popUpContextMenu(menu, with: event, for: self)
        } else {
            super.rightMouseDown(with: event)
        }
    }
}
