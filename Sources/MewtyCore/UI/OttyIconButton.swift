import AppKit
import Foundation

/// Shared macOS window-chrome metrics derived directly from AppKit's official
/// `.unifiedCompact` titlebar & traffic light geometry so every header button
/// (`+`, Notifications, Left/Right Sidebar toggles, Stage Title, Details tabs)
/// aligns at 0.0pt error with the red/yellow/green traffic lights across macOS versions.
@MainActor
public enum WindowChromeMetrics {
    nonisolated public static let defaultHeaderHeight: CGFloat = 40
    nonisolated public static let defaultTrafficLightCenterY: CGFloat = 20
    nonisolated public static let defaultTrafficLightsMaxX: CGFloat = 72

    public struct Layout: Equatable, Sendable {
        public let headerHeight: CGFloat
        public let trafficLightCenterY: CGFloat
        public let trafficLightsMaxX: CGFloat

        public init(
            headerHeight: CGFloat = WindowChromeMetrics.defaultHeaderHeight,
            trafficLightCenterY: CGFloat = WindowChromeMetrics.defaultTrafficLightCenterY,
            trafficLightsMaxX: CGFloat = WindowChromeMetrics.defaultTrafficLightsMaxX
        ) {
            self.headerHeight = headerHeight
            self.trafficLightCenterY = trafficLightCenterY
            self.trafficLightsMaxX = trafficLightsMaxX
        }
    }

    /// Configures an `NSWindow` to use Apple's official compact unified titlebar and
    /// standard traffic-light insets with zero unwanted separator line.
    public static func applyAppleCompactTitlebar(to window: NSWindow, toolbarIdentifier: String) {
        window.titleVisibility = .hidden
        window.titlebarAppearsTransparent = true
        window.titlebarSeparatorStyle = .none

        let toolbar = NSToolbar(identifier: toolbarIdentifier)
        toolbar.allowsUserCustomization = false
        toolbar.displayMode = .iconOnly
        window.toolbar = toolbar
        window.toolbarStyle = .unifiedCompact
    }

    /// Reads the live OS titlebar height, traffic-light vertical center (from window top),
    /// and trailing X edge of the green zoom button directly from `window`.
    public static func measure(in window: NSWindow) -> Layout {
        window.layoutIfNeeded()
        guard let contentView = window.contentView else {
            return Layout()
        }
        let contentHeight = contentView.bounds.height
        let rawTitlebarHeight = contentHeight - window.contentLayoutRect.height
        let headerHeight = rawTitlebarHeight >= 28 ? round(rawTitlebarHeight) : defaultHeaderHeight

        var centerYFromTop = headerHeight / 2
        var trafficMaxX = defaultTrafficLightsMaxX

        if let closeButton = window.standardWindowButton(.closeButton) {
            let rect = closeButton.convert(closeButton.bounds, to: contentView)
            if rect.height > 0, contentHeight > 0 {
                centerYFromTop = contentHeight - rect.midY
            }
        }
        if let zoomButton = window.standardWindowButton(.zoomButton) {
            let rect = zoomButton.convert(zoomButton.bounds, to: contentView)
            if rect.maxX > 0 {
                trafficMaxX = rect.maxX
            }
        }

        return Layout(
            headerHeight: headerHeight,
            trafficLightCenterY: centerYFromTop,
            trafficLightsMaxX: trafficMaxX
        )
    }
}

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

    private var theme: MewtyTheme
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

    func applyTheme(_ theme: MewtyTheme) {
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
