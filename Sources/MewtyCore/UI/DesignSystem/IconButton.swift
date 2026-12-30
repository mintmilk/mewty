import AppKit
import Foundation
import QuartzCore

/// Minimal SF Symbol icon button supporting quiet borderless chrome (`.ghost`), optional active
/// highlight, unread badge dot, right-click / Option-click context menus, and VoiceOver support.
@MainActor
public final class IconButton: HoverTrackingView {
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

    private var theme: MewtyTheme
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
        pillSize: CGFloat = 24
    ) {
        self.symbolName = symbolName
        self.theme = theme
        self.symbolPointSize = symbolPointSize
        self.pillSize = pillSize
        super.init(frame: .zero)
        setup(accessibilityDescription: accessibilityDescription)
    }

    private func setup(accessibilityDescription: String) {
        tracksOutsideKeyWindow = true
        translatesAutoresizingMaskIntoConstraints = false
        layer?.cornerRadius = 5
        layer?.borderWidth = 0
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
        self.theme = theme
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
        badgeDot.layer?.backgroundColor = (badgeColor ?? theme.danger.withAlpha(0.98)).cgColor
        if isPressed {
            layer?.backgroundColor = theme.tabActiveBackground.cgColor
            symbolView.contentTintColor = theme.foreground.withAlpha(0.96).nsColor
        } else if isActiveHighlight {
            layer?.backgroundColor = theme.tabActiveBackground.cgColor
            symbolView.contentTintColor = theme.accent.nsColor
        } else if isHovered {
            layer?.backgroundColor = theme.tabHoverBackground.cgColor
            symbolView.contentTintColor = theme.foreground.withAlpha(0.90).nsColor
        } else {
            layer?.backgroundColor = NSColor.clear.cgColor
            symbolView.contentTintColor = theme.secondary.nsColor
        }
    }

    public override func mouseDown(with event: NSEvent) {
        if event.modifierFlags.contains(.option), let menu = rightClickMenuProvider?() {
            NSMenu.popUpContextMenu(menu, with: event, for: self)
            return
        }
        super.mouseDown(with: event)
    }

    public override func rightMouseDown(with event: NSEvent) {
        if let menu = rightClickMenuProvider?() {
            setPressedState(false)
            NSMenu.popUpContextMenu(menu, with: event, for: self)
            return
        }
        super.rightMouseDown(with: event)
    }

    public override func menu(for _: NSEvent) -> NSMenu? {
        rightClickMenuProvider?()
    }
}
