import AppKit
import Foundation

// MARK: - Semantic Typography Scale

/// Canonical AppKit typography tokens unifying font sizes and weights across
/// chrome sidebars, details panels, overlays, and the Command Palette.
@MainActor
public enum UITypography {
    public static var pageTitle: NSFont { .systemFont(ofSize: 26, weight: .bold) }
    public static var sectionTitle: NSFont { .systemFont(ofSize: 14, weight: .semibold) }
    public static var panelHeader: NSFont { .systemFont(ofSize: 12.5, weight: .medium) }

    public static var rowTitle: NSFont { .systemFont(ofSize: 13.5, weight: .regular) }
    public static func rowTitle(weight: NSFont.Weight) -> NSFont {
        .systemFont(ofSize: 13.5, weight: weight)
    }

    public static var rowSubtitle: NSFont { .systemFont(ofSize: 12, weight: .regular) }

    public static var compactRowTitle: NSFont { .systemFont(ofSize: 12.5, weight: .regular) }
    public static func compactRowTitle(weight: NSFont.Weight) -> NSFont {
        .systemFont(ofSize: 12.5, weight: weight)
    }

    public static var compactRowSubtitle: NSFont { .systemFont(ofSize: 11, weight: .regular) }
    public static var caption: NSFont { .systemFont(ofSize: 11.5, weight: .regular) }
    public static func caption(weight: NSFont.Weight) -> NSFont {
        .systemFont(ofSize: 11.5, weight: weight)
    }

    public static var microLabel: NSFont { .systemFont(ofSize: 10, weight: .semibold) }
    public static var badge: NSFont { .systemFont(ofSize: 11, weight: .medium) }
    public static func badge(weight: NSFont.Weight) -> NSFont {
        .systemFont(ofSize: 11, weight: weight)
    }

    public static var controlLabel: NSFont { .systemFont(ofSize: 12.5, weight: .medium) }
    public static func controlLabel(weight: NSFont.Weight) -> NSFont {
        .systemFont(ofSize: 12.5, weight: weight)
    }

    public static var segmentLabel: NSFont { .systemFont(ofSize: 12, weight: .medium) }
    public static func segmentLabel(weight: NSFont.Weight) -> NSFont {
        .systemFont(ofSize: 12, weight: weight)
    }

    public static var groupHeader: NSFont { .systemFont(ofSize: 12.5, weight: .medium) }

    public static var monoCaption: NSFont { .monospacedDigitSystemFont(ofSize: 10, weight: .medium) }
    public static func monoCaption(weight: NSFont.Weight) -> NSFont {
        .monospacedDigitSystemFont(ofSize: 10, weight: weight)
    }

    public static var monoDigitBadge: NSFont { .monospacedDigitSystemFont(ofSize: 11.5, weight: .medium) }
    public static var monoRow: NSFont { .monospacedSystemFont(ofSize: 12, weight: .regular) }

    public static var searchInput: NSFont { .systemFont(ofSize: 13, weight: .regular) }
    public static var compactSearchInput: NSFont { .systemFont(ofSize: 12, weight: .regular) }
}

// MARK: - Corner Radius, Spacing & Motion Scales

public enum UIRadius: Sendable {
    public static let xs: CGFloat = 4
    public static let sm: CGFloat = 6
    public static let md: CGFloat = 8
    public static let lg: CGFloat = 10
    public static let xl: CGFloat = 12
    public static let card: CGFloat = 14

    /// Exact pill radius for a fixed-height capsule (`height / 2`).
    public static func pill(forHeight height: CGFloat) -> CGFloat {
        height / 2
    }
}

public enum UISpacing: Sendable {
    public static let xxs: CGFloat = 2
    public static let xs: CGFloat = 4
    public static let sm: CGFloat = 6
    public static let md: CGFloat = 10
    public static let lg: CGFloat = 14
    public static let xl: CGFloat = 20
}

public enum MotionTokens: Sendable {
    public static let hoverRevealDuration: TimeInterval = 0.14
}
