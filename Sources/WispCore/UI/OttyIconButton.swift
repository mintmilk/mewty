import AppKit
import Foundation

/// Minimal borderless SF Symbol icon button matching Otty's quiet chrome:
/// subtle rounded hover pill, optional active tint, optional unread badge dot,
/// and optional right-click menu.
@MainActor
final class OttyIconButton: NSView {
    var onClick: (() -> Void)?
    var rightClickMenuProvider: (() -> NSMenu)?

    var isActiveHighlight: Bool = false {
        didSet { applyStyle() }
    }

    var showsBadgeDot: Bool = false {
        didSet { badgeDot.isHidden = !showsBadgeDot }
    }

    private var theme: WispTheme
    private let symbolView = NSImageView()
    private let badgeDot = NSView()
    private var symbolName: String
    private let symbolPointSize: CGFloat
    private let pillSize: CGFloat
    private var isHovered = false
    private var isPressed = false
    private var trackingArea: NSTrackingArea?

    init(
        symbolName: String,
        accessibilityDescription: String,
        theme: WispTheme,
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

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    private func setup(accessibilityDescription: String) {
        wantsLayer = true
        layer?.cornerRadius = 5
        translatesAutoresizingMaskIntoConstraints = false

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

        applyStyle()
    }

    func applyTheme(_ theme: WispTheme) {
        self.theme = theme
        applyStyle()
    }

    func setSymbol(_ name: String, accessibilityDescription: String? = nil) {
        guard symbolName != name else { return }
        symbolName = name
        updateSymbolImage(accessibilityDescription: accessibilityDescription ?? toolTip ?? name)
    }

    private func updateSymbolImage(accessibilityDescription: String) {
        let config = NSImage.SymbolConfiguration(pointSize: symbolPointSize, weight: .medium)
        symbolView.image = NSImage(
            systemSymbolName: symbolName,
            accessibilityDescription: accessibilityDescription
        )?.withSymbolConfiguration(config)
    }

    private func applyStyle() {
        badgeDot.layer?.backgroundColor = theme.warning.withAlpha(0.98).cgColor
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
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let trackingArea {
            removeTrackingArea(trackingArea)
        }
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

    override func mouseDown(with event: NSEvent) {
        if event.modifierFlags.contains(.option), let menu = rightClickMenuProvider?() {
            NSMenu.popUpContextMenu(menu, with: event, for: self)
            return
        }
        isPressed = true
        applyStyle()
    }

    override func mouseUp(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        let inside = bounds.contains(point)
        isPressed = false
        applyStyle()
        if inside {
            onClick?()
        }
    }

    override func rightMouseDown(with event: NSEvent) {
        if let menu = rightClickMenuProvider?() {
            NSMenu.popUpContextMenu(menu, with: event, for: self)
        } else {
            super.rightMouseDown(with: event)
        }
    }
}
