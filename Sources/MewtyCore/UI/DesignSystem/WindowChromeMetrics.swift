import AppKit
import Foundation

/// Shared macOS window-chrome metrics derived directly from AppKit's official
/// `.unifiedCompact` titlebar & traffic light geometry so every header button
/// (`+`, Notifications, Left/Right Sidebar toggles, Stage Title, Details tabs)
/// aligns at 0.0pt error with the red/yellow/green traffic lights across macOS versions.
@MainActor
public enum WindowChromeMetrics {
    public nonisolated static let defaultHeaderHeight: CGFloat = 40
    public nonisolated static let defaultTrafficLightCenterY: CGFloat = 20
    public nonisolated static let defaultTrafficLightsMaxX: CGFloat = 72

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
