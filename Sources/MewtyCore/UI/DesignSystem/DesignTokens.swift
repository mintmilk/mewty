import AppKit
import Foundation

// MARK: - Palette Update Protocol

/// Conforming UI components support in-place theme & surface palette updates without teardown.
@MainActor
public protocol PaletteUpdatable: AnyObject {
    func applyPalette(_ palette: SurfacePalette)
}

// MARK: - Semantic Typography Scale

/// Canonical AppKit typography tokens unifying font sizes and weights across Settings,
/// chrome sidebars, theme swatches, overlays, and the Command Palette.
@MainActor
public enum UITypography {
    public static var pageTitle: NSFont { .systemFont(ofSize: 26, weight: .bold) }
    public static var sectionTitle: NSFont { .systemFont(ofSize: 14, weight: .semibold) }
    public static var cardTitle: NSFont { .systemFont(ofSize: 13.5, weight: .semibold) }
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
    public static let pill: CGFloat = 999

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
    public static let fastFade: TimeInterval = 0.10
}

// MARK: - Shared Frosted-Glass Preview Backdrop Painter

/// Single canonical desktop wallpaper gradient used by both `ThemeMiniPreviewView`
/// and `TypographyPreviewView` to illustrate translucent / glass themes consistently.
@MainActor
public enum FrostedBackdropPainter {
    public static func gradientColors(isDark: Bool) -> (start: MewtyColor, end: MewtyColor) {
        if isDark {
            return (
                start: MewtyColor(r8: 0x3D, g8: 0x4A, b8: 0x69),
                end: MewtyColor(r8: 0x1E, g8: 0x23, b8: 0x34)
            )
        } else {
            return (
                start: MewtyColor(r8: 0xDF, g8: 0xEA, b8: 0xFA),
                end: MewtyColor(r8: 0xF5, g8: 0xF2, b8: 0xFA)
            )
        }
    }

    public static func draw(
        in ctx: CGContext,
        rect: CGRect,
        isDark: Bool,
        accent: MewtyColor? = nil,
        includeLuminousOrb: Bool = false,
        angle: CGFloat = -30
    ) {
        let colors = gradientColors(isDark: isDark)
        if let gradient = NSGradient(starting: colors.start.nsColor, ending: colors.end.nsColor) {
            gradient.draw(in: rect, angle: angle)
        }
        if includeLuminousOrb {
            let base = (isDark ? (accent ?? MewtyColor.white) : MewtyColor.white)
            let orbColor = base.withAlpha(isDark ? 0.16 : 0.35)
            ctx.setFillColor(orbColor.cgColor)
            ctx.fillEllipse(in: CGRect(
                x: rect.width * 0.45,
                y: rect.height * 0.25,
                width: rect.width * 0.65,
                height: rect.height * 0.90
            ))
        }
    }
}

// MARK: - Unified Surface & Elevation Palette

/// Calm, native macOS elevation palette derived from the active `MewtyTheme`.
/// Used across Settings, Theme Swatch cards, and floating overlays (such as
/// `AutocompleteCandidatePanel`), blending a subtle ~5% ambient tint from the active
/// terminal background so surfaces always feel cohesive yet crisp.
public struct SurfacePalette: Equatable, Sendable {
    public let isDark: Bool
    public let accent: MewtyColor
    public let success: MewtyColor
    public let warning: MewtyColor
    public let danger: MewtyColor

    public let canvas: MewtyColor
    public let cardSurface: MewtyColor
    public let cardBorder: MewtyColor
    public let cardInnerTopHighlight: MewtyColor
    public let divider: MewtyColor
    public let verticalDivider: MewtyColor

    public let overlaySurface: MewtyColor
    public let overlayBorder: MewtyColor

    public let sidebarTint: MewtyColor
    public let sidebarSelectionFill: MewtyColor
    public let sidebarSelectionBorder: MewtyColor
    public let sidebarHoverFill: MewtyColor
    public let sidebarSearchFill: MewtyColor
    public let sidebarSearchFocusBorder: MewtyColor

    public let controlFill: MewtyColor
    public let controlHoverFill: MewtyColor
    public let controlPressedFill: MewtyColor
    public let controlBorder: MewtyColor
    public let controlHighlightBorder: MewtyColor

    public let accentButtonFill: MewtyColor
    public let accentButtonHoverFill: MewtyColor
    public let accentButtonPressedFill: MewtyColor
    public let accentButtonBorder: MewtyColor
    public let accentButtonHoverBorder: MewtyColor
    public let accentButtonText: MewtyColor

    public let destructiveButtonFill: MewtyColor
    public let destructiveButtonHoverFill: MewtyColor
    public let destructiveButtonPressedFill: MewtyColor
    public let destructiveButtonBorder: MewtyColor
    public let destructiveButtonHoverBorder: MewtyColor

    public let segmentedTrackFill: MewtyColor
    public let segmentedSelectedFill: MewtyColor
    public let segmentedSelectedBorder: MewtyColor

    public let swatchCardFill: MewtyColor
    public let swatchCardHoverFill: MewtyColor
    public let swatchCardPressedFill: MewtyColor
    public let swatchCardSelectedFill: MewtyColor

    public let inputFill: MewtyColor
    public let inputBorder: MewtyColor
    public let rowHoverFill: MewtyColor
    public let searchMatchTint: MewtyColor

    public let primaryText: MewtyColor
    public let secondaryText: MewtyColor
    public let tertiaryText: MewtyColor
    public let groupHeaderText: MewtyColor

    public init(theme: MewtyTheme) {
        self.isDark = theme.isDark
        self.accent = theme.accent
        self.success = theme.success
        self.warning = theme.warning
        self.danger = theme.danger

        let ambientBase = theme.terminalBackground.withAlpha(1.0)

        if theme.isDark {
            let pureCanvas = MewtyColor(r8: 0x15, g8: 0x15, b8: 0x17)
            let pureCard = MewtyColor(r8: 0x1D, g8: 0x1E, b8: 0x21)
            self.canvas = pureCanvas.blended(withFraction: 0.06, of: ambientBase)
            self.cardSurface = pureCard.blended(withFraction: 0.05, of: ambientBase)
            self.cardBorder = MewtyColor.white.withAlpha(0.075)
            self.cardInnerTopHighlight = MewtyColor.white.withAlpha(0.05)
            self.divider = MewtyColor.white.withAlpha(0.055)
            self.verticalDivider = MewtyColor.white.withAlpha(0.07)

            self.overlaySurface = self.cardSurface.withAlpha(0.97)
            self.overlayBorder = self.cardBorder

            self.sidebarTint = MewtyColor(r8: 0x14, g8: 0x14, b8: 0x18).withAlpha(0.16)
            self.sidebarSelectionFill = MewtyColor.white.withAlpha(0.105)
            self.sidebarSelectionBorder = MewtyColor.white.withAlpha(0.085)
            self.sidebarHoverFill = MewtyColor.white.withAlpha(0.055)
            self.sidebarSearchFill = MewtyColor.white.withAlpha(0.085)
            self.sidebarSearchFocusBorder = theme.accent.withAlpha(0.65)

            self.controlFill = MewtyColor.white.withAlpha(0.08)
            self.controlHoverFill = MewtyColor.white.withAlpha(0.125)
            self.controlPressedFill = MewtyColor.white.withAlpha(0.165)
            self.controlBorder = MewtyColor.white.withAlpha(0.10)
            self.controlHighlightBorder = MewtyColor.white.withAlpha(0.18)

            self.accentButtonFill = theme.accent.withAlpha(0.22)
            self.accentButtonHoverFill = theme.accent.withAlpha(0.30)
            self.accentButtonPressedFill = theme.accent.withAlpha(0.36)
            self.accentButtonBorder = theme.accent.withAlpha(0.35)
            self.accentButtonHoverBorder = theme.accent.withAlpha(0.55)
            self.accentButtonText = theme.accent.blended(withFraction: 0.28, of: .white)

            self.destructiveButtonFill = theme.danger.withAlpha(0.14)
            self.destructiveButtonHoverFill = theme.danger.withAlpha(0.22)
            self.destructiveButtonPressedFill = theme.danger.withAlpha(0.28)
            self.destructiveButtonBorder = theme.danger.withAlpha(0.30)
            self.destructiveButtonHoverBorder = theme.danger.withAlpha(0.50)

            self.segmentedTrackFill = MewtyColor.black.withAlpha(0.28)
            self.segmentedSelectedFill = MewtyColor.white.withAlpha(0.13)
            self.segmentedSelectedBorder = MewtyColor.white.withAlpha(0.11)

            self.swatchCardFill = MewtyColor.white.withAlpha(0.024)
            self.swatchCardHoverFill = MewtyColor.white.withAlpha(0.05)
            self.swatchCardPressedFill = MewtyColor.white.withAlpha(0.085)
            self.swatchCardSelectedFill = MewtyColor.white.withAlpha(0.065)

            self.inputFill = MewtyColor.black.withAlpha(0.26)
            self.inputBorder = MewtyColor.white.withAlpha(0.10)
            self.rowHoverFill = MewtyColor.white.withAlpha(0.022)
            self.searchMatchTint = theme.accent.withAlpha(0.09)

            self.primaryText = MewtyColor.white.withAlpha(0.92)
            self.secondaryText = MewtyColor.white.withAlpha(0.50)
            self.tertiaryText = MewtyColor.white.withAlpha(0.36)
            self.groupHeaderText = MewtyColor.white.withAlpha(0.45)
        } else {
            let pureCanvas = MewtyColor(r8: 0xF4, g8: 0xF5, b8: 0xF7)
            let pureCard = MewtyColor(r8: 0xFF, g8: 0xFF, b8: 0xFF)
            self.canvas = pureCanvas.blended(withFraction: 0.04, of: ambientBase)
            self.cardSurface = pureCard
            self.cardBorder = MewtyColor.black.withAlpha(0.075)
            self.cardInnerTopHighlight = MewtyColor.white.withAlpha(0.90)
            self.divider = MewtyColor.black.withAlpha(0.06)
            self.verticalDivider = MewtyColor.black.withAlpha(0.08)

            self.overlaySurface = self.cardSurface.withAlpha(0.97)
            self.overlayBorder = self.cardBorder

            self.sidebarTint = MewtyColor(r8: 0xF4, g8: 0xF5, b8: 0xF8).withAlpha(0.12)
            self.sidebarSelectionFill = MewtyColor.black.withAlpha(0.075)
            self.sidebarSelectionBorder = MewtyColor.black.withAlpha(0.06)
            self.sidebarHoverFill = MewtyColor.black.withAlpha(0.04)
            self.sidebarSearchFill = MewtyColor.black.withAlpha(0.055)
            self.sidebarSearchFocusBorder = theme.accent.withAlpha(0.65)

            self.controlFill = MewtyColor.black.withAlpha(0.048)
            self.controlHoverFill = MewtyColor.black.withAlpha(0.082)
            self.controlPressedFill = MewtyColor.black.withAlpha(0.115)
            self.controlBorder = MewtyColor.black.withAlpha(0.09)
            self.controlHighlightBorder = MewtyColor.black.withAlpha(0.15)

            self.accentButtonFill = theme.accent.withAlpha(0.14)
            self.accentButtonHoverFill = theme.accent.withAlpha(0.22)
            self.accentButtonPressedFill = theme.accent.withAlpha(0.28)
            self.accentButtonBorder = theme.accent.withAlpha(0.35)
            self.accentButtonHoverBorder = theme.accent.withAlpha(0.55)
            self.accentButtonText = theme.accent

            self.destructiveButtonFill = theme.danger.withAlpha(0.09)
            self.destructiveButtonHoverFill = theme.danger.withAlpha(0.17)
            self.destructiveButtonPressedFill = theme.danger.withAlpha(0.23)
            self.destructiveButtonBorder = theme.danger.withAlpha(0.30)
            self.destructiveButtonHoverBorder = theme.danger.withAlpha(0.50)

            self.segmentedTrackFill = MewtyColor.black.withAlpha(0.055)
            self.segmentedSelectedFill = MewtyColor.white
            self.segmentedSelectedBorder = MewtyColor.black.withAlpha(0.08)

            self.swatchCardFill = MewtyColor.black.withAlpha(0.014)
            self.swatchCardHoverFill = MewtyColor.black.withAlpha(0.025)
            self.swatchCardPressedFill = MewtyColor.black.withAlpha(0.045)
            self.swatchCardSelectedFill = theme.accent.withAlpha(0.05)

            self.inputFill = MewtyColor.black.withAlpha(0.032)
            self.inputBorder = MewtyColor.black.withAlpha(0.10)
            self.rowHoverFill = MewtyColor.black.withAlpha(0.018)
            self.searchMatchTint = theme.accent.withAlpha(0.07)

            self.primaryText = MewtyColor.black.withAlpha(0.88)
            self.secondaryText = MewtyColor.black.withAlpha(0.52)
            self.tertiaryText = MewtyColor.black.withAlpha(0.36)
            self.groupHeaderText = MewtyColor.black.withAlpha(0.46)
        }
    }
}
