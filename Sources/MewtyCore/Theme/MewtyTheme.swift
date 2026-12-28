import AppKit
import Foundation
import GhosttyTerminal

/// Lightweight sRGB color value usable across Sendable models, Ghostty config generation,
/// and AppKit layer/view rendering without holding NSColor across actor boundaries.
public struct MewtyColor: Hashable, Sendable {
    public let red: Double
    public let green: Double
    public let blue: Double
    public let alpha: Double

    public init(red: Double, green: Double, blue: Double, alpha: Double = 1.0) {
        self.red = min(max(red, 0), 1)
        self.green = min(max(green, 0), 1)
        self.blue = min(max(blue, 0), 1)
        self.alpha = min(max(alpha, 0), 1)
    }

    public init(r8: UInt8, g8: UInt8, b8: UInt8, a8: UInt8 = 255) {
        self.init(
            red: Double(r8) / 255.0,
            green: Double(g8) / 255.0,
            blue: Double(b8) / 255.0,
            alpha: Double(a8) / 255.0
        )
    }

    public static let black = MewtyColor(red: 0, green: 0, blue: 0, alpha: 1)
    public static let white = MewtyColor(red: 1, green: 1, blue: 1, alpha: 1)
    public static let clear = MewtyColor(red: 0, green: 0, blue: 0, alpha: 0)

    /// Parses `#RGB`, `#RRGGBB`, `#RRGGBBAA`, `rgb(r,g,b)`, `rgba(r,g,b,a)`, or `transparent`.
    /// Returns `nil` for `"none"`, `"auto"`, or unrecognized strings.
    public init?(parsing raw: String) {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let lower = trimmed.lowercased()
        if lower == "transparent" {
            self = .clear
            return
        }
        if lower == "none" || lower == "auto" {
            return nil
        }

        if lower.hasPrefix("#") {
            let hex = String(lower.dropFirst())
            switch hex.count {
            case 3:
                guard let value = UInt32(hex, radix: 16) else { return nil }
                let r = UInt8(((value >> 8) & 0xF) * 17)
                let g = UInt8(((value >> 4) & 0xF) * 17)
                let b = UInt8((value & 0xF) * 17)
                self.init(r8: r, g8: g, b8: b)
                return
            case 6:
                guard let value = UInt32(hex, radix: 16) else { return nil }
                let r = UInt8((value >> 16) & 0xFF)
                let g = UInt8((value >> 8) & 0xFF)
                let b = UInt8(value & 0xFF)
                self.init(r8: r, g8: g, b8: b)
                return
            case 8:
                guard let value = UInt32(hex, radix: 16) else { return nil }
                let r = UInt8((value >> 24) & 0xFF)
                let g = UInt8((value >> 16) & 0xFF)
                let b = UInt8((value >> 8) & 0xFF)
                let a = UInt8(value & 0xFF)
                self.init(r8: r, g8: g, b8: b, a8: a)
                return
            default:
                return nil
            }
        }

        if lower.hasPrefix("rgba(") || lower.hasPrefix("rgb("), lower.hasSuffix(")") {
            guard let openParen = lower.firstIndex(of: "("),
                  let closeParen = lower.lastIndex(of: ")")
            else { return nil }
            let body = lower[lower.index(after: openParen) ..< closeParen]
            let parts = body
                .split(separator: ",")
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            guard parts.count == 3 || parts.count == 4,
                  let r = Double(parts[0]),
                  let g = Double(parts[1]),
                  let b = Double(parts[2])
            else { return nil }
            let a = parts.count == 4 ? (Double(parts[3]) ?? 1.0) : 1.0
            self.init(red: r / 255.0, green: g / 255.0, blue: b / 255.0, alpha: a)
            return
        }

        return nil
    }

    public var nsColor: NSColor {
        NSColor(srgbRed: red, green: green, blue: blue, alpha: alpha)
    }

    public var cgColor: CGColor {
        nsColor.cgColor
    }

    public var hexRGB: String {
        let r = Int(round(red * 255.0))
        let g = Int(round(green * 255.0))
        let b = Int(round(blue * 255.0))
        return String(format: "#%02x%02x%02x", r, g, b)
    }

    public var relativeLuminance: Double {
        0.2126 * red + 0.7152 * green + 0.0722 * blue
    }

    public func withAlpha(_ newAlpha: Double) -> MewtyColor {
        MewtyColor(red: red, green: green, blue: blue, alpha: newAlpha)
    }

    public func blended(withFraction fraction: Double, of other: MewtyColor) -> MewtyColor {
        let t = min(max(fraction, 0), 1)
        return MewtyColor(
            red: red + (other.red - red) * t,
            green: green + (other.green - green) * t,
            blue: blue + (other.blue - blue) * t,
            alpha: alpha + (other.alpha - alpha) * t
        )
    }
}

/// Native backdrop material matching Otty's `[window]` / `[sidebar]` / `[mac]` material tokens.
public enum MewtyMaterial: String, Hashable, Sendable {
    case none
    case vibrancyThin = "vibrancy-thin"
    case vibrancyRegular = "vibrancy-regular"
    case vibrancyThick = "vibrancy-thick"
    case glass

    public init(parsing raw: String?) {
        guard let raw else {
            self = .none
            return
        }
        let normalized = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        switch normalized {
        case "vibrancy-thin", "thin":
            self = .vibrancyThin
        case "vibrancy-regular", "regular":
            self = .vibrancyRegular
        case "vibrancy-thick", "thick":
            self = .vibrancyThick
        case "glass", "acrylic", "mica":
            self = .glass
        default:
            self = .none
        }
    }

    public var isTranslucent: Bool {
        self != .none
    }

    public var windowVisualEffectMaterial: NSVisualEffectView.Material? {
        switch self {
        case .none: nil
        case .vibrancyThin: .hudWindow
        case .vibrancyRegular: .underWindowBackground
        case .vibrancyThick: .popover
        case .glass: .underWindowBackground
        }
    }

    public var sidebarVisualEffectMaterial: NSVisualEffectView.Material? {
        switch self {
        case .none: nil
        case .vibrancyThin: .hudWindow
        case .vibrancyRegular: .sidebar
        case .vibrancyThick: .headerView
        case .glass: .sidebar
        }
    }
}

public enum MewtyTabIndicator: String, Hashable, Sendable {
    case none
    case bar
}

public struct MewtyEdgeInsets: Hashable, Sendable {
    public let top: CGFloat
    public let right: CGFloat
    public let bottom: CGFloat
    public let left: CGFloat

    public static let zero = MewtyEdgeInsets(top: 0, right: 0, bottom: 0, left: 0)

    public init(top: CGFloat, right: CGFloat, bottom: CGFloat, left: CGFloat) {
        self.top = top
        self.right = right
        self.bottom = bottom
        self.left = left
    }

    public var isZero: Bool {
        top == 0 && right == 0 && bottom == 0 && left == 0
    }
}

/// Terminal viewport card styling from Otty's `[container]` section (e.g. `Floating Card`).
public struct MewtyContainerStyle: Hashable, Sendable {
    public let background: MewtyColor?
    public let cornerRadius: CGFloat
    public let margin: MewtyEdgeInsets
    public let borderColor: MewtyColor?
    public let borderWidth: CGFloat
    public let hasShadow: Bool

    public static let flush = MewtyContainerStyle(
        background: nil,
        cornerRadius: 0,
        margin: .zero,
        borderColor: nil,
        borderWidth: 0,
        hasShadow: false
    )

    public init(
        background: MewtyColor?,
        cornerRadius: CGFloat,
        margin: MewtyEdgeInsets,
        borderColor: MewtyColor?,
        borderWidth: CGFloat,
        hasShadow: Bool
    ) {
        self.background = background
        self.cornerRadius = cornerRadius
        self.margin = margin
        self.borderColor = borderColor
        self.borderWidth = borderWidth
        self.hasShadow = hasShadow
    }

    public var isCard: Bool {
        cornerRadius > 0 || !margin.isZero || borderColor != nil || hasShadow
    }
}

/// Complete resolved theme derived from an Otty `.ottytheme` file (or built-in fallback),
/// driving both `libghostty` terminal colors and every AppKit chrome surface.
public struct MewtyTheme: Hashable, Sendable, Identifiable {
    public let id: String
    public let name: String
    public let author: String?
    public let description: String?
    public let sourcePath: String?
    public let isDark: Bool

    // Terminal surface (fed into Ghostty)
    public let terminalBackground: MewtyColor
    public let terminalBackgroundIsTransparent: Bool
    public let terminalForeground: MewtyColor
    public let terminalPalette: [MewtyColor]
    public let cursorColor: MewtyColor?
    public let cursorTextColor: MewtyColor?
    public let selectionBackground: MewtyColor?
    public let selectionForeground: MewtyColor?

    // Window & sidebar surfaces / vibrancy
    public let windowBackground: MewtyColor
    public let windowMaterial: MewtyMaterial
    public let sidebarBackground: MewtyColor
    public let sidebarMaterial: MewtyMaterial
    public let detailsBackground: MewtyColor
    public let detailsMaterial: MewtyMaterial
    public let sidebarDividerColor: MewtyColor?
    public let detailsDividerColor: MewtyColor?

    // Semantic UI tokens
    public let foreground: MewtyColor
    public let secondary: MewtyColor
    public let tertiary: MewtyColor
    public let accent: MewtyColor
    public let success: MewtyColor
    public let warning: MewtyColor
    public let danger: MewtyColor
    public let panelBackground: MewtyColor
    public let panelSurface: MewtyColor
    public let panelBorder: MewtyColor

    // Tab list styling
    public let tabForeground: MewtyColor
    public let tabActiveBackground: MewtyColor
    public let tabActiveForeground: MewtyColor
    public let tabActiveBorder: MewtyColor?
    public let tabHoverBackground: MewtyColor
    public let tabCornerRadius: CGFloat
    public let tabIndicator: MewtyTabIndicator
    public let tabIndicatorColor: MewtyColor
    public let tabIndicatorSize: CGFloat
    public let tabActiveWeight: Int

    // Terminal container card
    public let container: MewtyContainerStyle

    public init(
        id: String,
        name: String,
        author: String? = nil,
        description: String? = nil,
        sourcePath: String? = nil,
        isDark: Bool,
        terminalBackground: MewtyColor,
        terminalBackgroundIsTransparent: Bool = false,
        terminalForeground: MewtyColor,
        terminalPalette: [MewtyColor],
        cursorColor: MewtyColor? = nil,
        cursorTextColor: MewtyColor? = nil,
        selectionBackground: MewtyColor? = nil,
        selectionForeground: MewtyColor? = nil,
        windowBackground: MewtyColor,
        windowMaterial: MewtyMaterial = .none,
        sidebarBackground: MewtyColor,
        sidebarMaterial: MewtyMaterial = .none,
        detailsBackground: MewtyColor,
        detailsMaterial: MewtyMaterial = .none,
        sidebarDividerColor: MewtyColor?,
        detailsDividerColor: MewtyColor?,
        foreground: MewtyColor,
        secondary: MewtyColor,
        tertiary: MewtyColor,
        accent: MewtyColor,
        success: MewtyColor,
        warning: MewtyColor,
        danger: MewtyColor,
        panelBackground: MewtyColor,
        panelSurface: MewtyColor,
        panelBorder: MewtyColor,
        tabForeground: MewtyColor,
        tabActiveBackground: MewtyColor,
        tabActiveForeground: MewtyColor,
        tabActiveBorder: MewtyColor? = nil,
        tabHoverBackground: MewtyColor,
        tabCornerRadius: CGFloat = 6,
        tabIndicator: MewtyTabIndicator = .none,
        tabIndicatorColor: MewtyColor,
        tabIndicatorSize: CGFloat = 3,
        tabActiveWeight: Int = 500,
        container: MewtyContainerStyle = .flush
    ) {
        self.id = id
        self.name = name
        self.author = author
        self.description = description
        self.sourcePath = sourcePath
        self.isDark = isDark
        self.terminalBackground = terminalBackground
        self.terminalBackgroundIsTransparent = terminalBackgroundIsTransparent
        self.terminalForeground = terminalForeground
        self.terminalPalette = terminalPalette
        self.cursorColor = cursorColor
        self.cursorTextColor = cursorTextColor
        self.selectionBackground = selectionBackground
        self.selectionForeground = selectionForeground
        self.windowBackground = windowBackground
        self.windowMaterial = windowMaterial
        self.sidebarBackground = sidebarBackground
        self.sidebarMaterial = sidebarMaterial
        self.detailsBackground = detailsBackground
        self.detailsMaterial = detailsMaterial
        self.sidebarDividerColor = sidebarDividerColor
        self.detailsDividerColor = detailsDividerColor
        self.foreground = foreground
        self.secondary = secondary
        self.tertiary = tertiary
        self.accent = accent
        self.success = success
        self.warning = warning
        self.danger = danger
        self.panelBackground = panelBackground
        self.panelSurface = panelSurface
        self.panelBorder = panelBorder
        self.tabForeground = tabForeground
        self.tabActiveBackground = tabActiveBackground
        self.tabActiveForeground = tabActiveForeground
        self.tabActiveBorder = tabActiveBorder
        self.tabHoverBackground = tabHoverBackground
        self.tabCornerRadius = tabCornerRadius
        self.tabIndicator = tabIndicator
        self.tabIndicatorColor = tabIndicatorColor
        self.tabIndicatorSize = tabIndicatorSize
        self.tabActiveWeight = tabActiveWeight
        self.container = container
    }

    public var activeTabNSFontWeight: NSFont.Weight {
        switch tabActiveWeight {
        case ..<450: .regular
        case 450 ..< 550: .medium
        case 550 ..< 650: .semibold
        default: .bold
        }
    }

    public var usesAnyTranslucency: Bool {
        windowMaterial.isTranslucent
            || sidebarMaterial.isTranslucent
            || detailsMaterial.isTranslucent
            || terminalBackgroundIsTransparent
    }

    /// 5 compact preview swatch colors (similar to Otty's color swatches).
    public var swatchColors: [MewtyColor] {
        let red = terminalPalette.count > 1 ? terminalPalette[1] : danger
        let green = terminalPalette.count > 2 ? terminalPalette[2] : success
        let blue = terminalPalette.count > 4 ? terminalPalette[4] : accent
        return [terminalBackground, accent, green, red, blue]
    }

    /// Builds a Ghostty `TerminalConfiguration` applying this theme's terminal colors,
    /// 16-color ANSI palette, cursor, selection, and background opacity.
    public func makeGhosttyConfiguration(opacityOverridePercent: Int = 100) -> TerminalConfiguration {
        TerminalConfiguration { builder in
            builder.withBackground(terminalBackground.hexRGB)
            builder.withForeground(terminalForeground.hexRGB)
            let resolvedOpacity: Double = terminalBackgroundIsTransparent
                ? 0.0
                : Double(min(max(opacityOverridePercent, 60), 100)) / 100.0
            builder.withBackgroundOpacity(resolvedOpacity)
            if let cursorColor {
                builder.withCursorColor(cursorColor.hexRGB)
            }
            if let cursorTextColor {
                builder.withCursorText(cursorTextColor.hexRGB)
            }
            if let selectionBackground {
                builder.withSelectionBackground(selectionBackground.hexRGB)
            }
            if let selectionForeground {
                builder.withSelectionForeground(selectionForeground.hexRGB)
            }
            for (index, color) in terminalPalette.prefix(16).enumerated() {
                builder.withPalette(index, color: color.hexRGB)
            }
        }
    }

    /// Status dot color using the theme's own semantic tokens (`success`, `warning`, `tertiary`).
    public func statusColor(for status: AgentStatus) -> NSColor {
        switch status {
        case .idle:
            return tertiary.withAlpha(isDark ? 0.48 : 0.55).nsColor
        case .running:
            return success.withAlpha(0.95).nsColor
        case .waitingInput:
            return warning.withAlpha(0.98).nsColor
        }
    }
}
