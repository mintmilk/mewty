import CoreGraphics
import Foundation

/// Lightweight sRGB color value usable across `Sendable` models, terminal configuration
/// generation, and platform rendering without holding AppKit objects across actor boundaries.
public struct MewtyColor: Hashable, Sendable {
    public let red: Double
    public let green: Double
    public let blue: Double
    public let alpha: Double

    public init(red: Double, green: Double, blue: Double, alpha: Double = 1.0) {
        self.red = Self.clampUnit(red)
        self.green = Self.clampUnit(green)
        self.blue = Self.clampUnit(blue)
        self.alpha = Self.clampUnit(alpha)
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

    /// Parses `#RGB`, `#RGBA`, `#RRGGBB`, `#RRGGBBAA`, `rgb(...)`, `rgba(...)`
    /// (both comma-separated and CSS Color 4 space-separated `rgb(r g b / a)`),
    /// or `transparent`.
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
            guard let parsed = Self.parseHex(String(lower.dropFirst())) else { return nil }
            self = parsed
            return
        }

        if (lower.hasPrefix("rgba(") || lower.hasPrefix("rgb(")), lower.hasSuffix(")") {
            guard let parsed = Self.parseRGBFunction(lower) else { return nil }
            self = parsed
            return
        }

        return nil
    }

    public var hexRGB: String {
        let r = Int(round(red * 255.0))
        let g = Int(round(green * 255.0))
        let b = Int(round(blue * 255.0))
        return String(format: "#%02x%02x%02x", r, g, b)
    }

    /// Relative luminance computed via the WCAG 2.x / IEC 61966-2-1 sRGB-to-linear transfer
    /// function and ITU-R BT.709 coefficients (`0.0` black .. `1.0` white).
    public var relativeLuminance: Double {
        0.2126 * Self.sRGBToLinear(red)
            + 0.7152 * Self.sRGBToLinear(green)
            + 0.0722 * Self.sRGBToLinear(blue)
    }

    /// WCAG 2.x contrast ratio between this color and `other` (`1.0 ... 21.0`).
    public func contrastRatio(with other: MewtyColor) -> Double {
        let l1 = max(relativeLuminance, other.relativeLuminance)
        let l2 = min(relativeLuminance, other.relativeLuminance)
        return (l1 + 0.05) / (l2 + 0.05)
    }

    /// Returns `.white` or `.black`, whichever achieves higher WCAG contrast against `self`.
    public var contrastingLabelColor: MewtyColor {
        contrastRatio(with: .white) >= contrastRatio(with: .black) ? .white : .black
    }

    public func withAlpha(_ newAlpha: Double) -> MewtyColor {
        MewtyColor(red: red, green: green, blue: blue, alpha: newAlpha)
    }

    public func blended(withFraction fraction: Double, of other: MewtyColor) -> MewtyColor {
        let t = Self.clampUnit(fraction)
        return MewtyColor(
            red: red + (other.red - red) * t,
            green: green + (other.green - green) * t,
            blue: blue + (other.blue - blue) * t,
            alpha: alpha + (other.alpha - alpha) * t
        )
    }

    /// Alpha-composites `self` over an opaque `backdrop` color (sRGB source-over).
    public func composited(over backdrop: MewtyColor) -> MewtyColor {
        let a = alpha
        return MewtyColor(
            red: red * a + backdrop.red * (1.0 - a),
            green: green * a + backdrop.green * (1.0 - a),
            blue: blue * a + backdrop.blue * (1.0 - a),
            alpha: 1.0
        )
    }

    // MARK: - Private Parsing & Math Helpers

    private static func clampUnit(_ value: Double) -> Double {
        guard value.isFinite else { return 0 }
        return min(max(value, 0), 1)
    }

    private static func sRGBToLinear(_ channel: Double) -> Double {
        channel <= 0.04045
            ? (channel / 12.92)
            : pow((channel + 0.055) / 1.055, 2.4)
    }

    private static func parseHex(_ hex: String) -> MewtyColor? {
        guard !hex.isEmpty, hex.allSatisfy({ $0.isASCII && $0.isHexDigit }) else {
            return nil
        }
        guard let value = UInt32(hex, radix: 16) else { return nil }

        switch hex.count {
        case 3:
            let r = UInt8(((value >> 8) & 0xF) * 17)
            let g = UInt8(((value >> 4) & 0xF) * 17)
            let b = UInt8((value & 0xF) * 17)
            return MewtyColor(r8: r, g8: g, b8: b)
        case 4:
            let r = UInt8(((value >> 12) & 0xF) * 17)
            let g = UInt8(((value >> 8) & 0xF) * 17)
            let b = UInt8(((value >> 4) & 0xF) * 17)
            let a = UInt8((value & 0xF) * 17)
            return MewtyColor(r8: r, g8: g, b8: b, a8: a)
        case 6:
            let r = UInt8((value >> 16) & 0xFF)
            let g = UInt8((value >> 8) & 0xFF)
            let b = UInt8(value & 0xFF)
            return MewtyColor(r8: r, g8: g, b8: b)
        case 8:
            let r = UInt8((value >> 24) & 0xFF)
            let g = UInt8((value >> 16) & 0xFF)
            let b = UInt8((value >> 8) & 0xFF)
            let a = UInt8(value & 0xFF)
            return MewtyColor(r8: r, g8: g, b8: b, a8: a)
        default:
            return nil
        }
    }

    private static func parseRGBFunction(_ lower: String) -> MewtyColor? {
        guard let openParen = lower.firstIndex(of: "("),
              let closeParen = lower.lastIndex(of: ")")
        else { return nil }

        let body = String(lower[lower.index(after: openParen) ..< closeParen])
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !body.isEmpty, !body.contains("("), !body.contains(")") else {
            return nil
        }

        let rgbTokens: [String]
        let alphaToken: String?

        if body.contains(",") {
            guard !body.contains("/") else { return nil }
            let parts = body
                .split(separator: ",", omittingEmptySubsequences: false)
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            guard parts.count == 3 || parts.count == 4,
                  parts.allSatisfy({ !$0.isEmpty })
            else { return nil }
            rgbTokens = Array(parts.prefix(3))
            alphaToken = parts.count == 4 ? parts[3] : nil
        } else if body.contains("/") {
            let halves = body.split(separator: "/", omittingEmptySubsequences: false)
            guard halves.count == 2 else { return nil }
            let leftTokens = halves[0].split(whereSeparator: \.isWhitespace).map(String.init)
            let rightTokens = halves[1].split(whereSeparator: \.isWhitespace).map(String.init)
            guard leftTokens.count == 3, rightTokens.count == 1 else { return nil }
            rgbTokens = leftTokens
            alphaToken = rightTokens[0]
        } else {
            let tokens = body.split(whereSeparator: \.isWhitespace).map(String.init)
            guard tokens.count == 3 else { return nil }
            rgbTokens = tokens
            alphaToken = nil
        }

        guard let r = parseRGBChannel(rgbTokens[0]),
              let g = parseRGBChannel(rgbTokens[1]),
              let b = parseRGBChannel(rgbTokens[2])
        else { return nil }

        let alpha: Double
        if let alphaToken {
            guard let parsedAlpha = parseAlphaChannel(alphaToken) else { return nil }
            alpha = parsedAlpha
        } else {
            alpha = 1.0
        }

        return MewtyColor(red: r, green: g, blue: b, alpha: alpha)
    }

    private static func parseRGBChannel(_ token: String) -> Double? {
        if token.hasSuffix("%") {
            let numStr = String(token.dropLast())
            guard !numStr.isEmpty, let pct = Double(numStr), pct.isFinite else { return nil }
            return pct / 100.0
        }
        guard let value = Double(token), value.isFinite else { return nil }
        return value / 255.0
    }

    private static func parseAlphaChannel(_ token: String) -> Double? {
        if token.hasSuffix("%") {
            let numStr = String(token.dropLast())
            guard !numStr.isEmpty, let pct = Double(numStr), pct.isFinite else { return nil }
            return pct / 100.0
        }
        guard let value = Double(token), value.isFinite else { return nil }
        return value
    }
}

public enum MewtyTabIndicator: String, Hashable, Sendable {
    case none
    case bar
}

// MARK: - Theme-Driven Surface Material System

/// Declares whether a theme's auxiliary chrome surfaces render solid or behind-window frosted glass.
/// Material is strictly a property of the theme — views never compare theme names.
public enum ThemeSurfaceMaterial: Hashable, Sendable {
    case solid
    case frostedGlass(tint: MewtyColor, sidebarOpacity: Double, popoverOpacity: Double)
}

/// Auxiliary chrome regions eligible for theme-driven material rendering.
/// Center terminal header and Metal surface are always solid and never appear here.
public enum ChromeMaterialRegion: Hashable, Sendable {
    case sidebar
    case details
    case settingsSidebar
    case commandPalette
}

/// Snapshot of relevant macOS accessibility display settings.
public struct AccessibilityDisplayOptions: Equatable, Sendable {
    public let reduceTransparency: Bool
    public let increaseContrast: Bool
    public let reduceMotion: Bool

    public static let standard = AccessibilityDisplayOptions(
        reduceTransparency: false,
        increaseContrast: false,
        reduceMotion: false
    )

    public init(
        reduceTransparency: Bool = false,
        increaseContrast: Bool = false,
        reduceMotion: Bool = false
    ) {
        self.reduceTransparency = reduceTransparency
        self.increaseContrast = increaseContrast
        self.reduceMotion = reduceMotion
    }

    public var forcesOpaqueSurfaces: Bool {
        reduceTransparency || increaseContrast
    }
}

/// Resolved concrete surface material for a single chrome region after applying accessibility rules.
public enum ResolvedSurfaceMaterial: Equatable, Sendable {
    case solid(background: MewtyColor)
    case frostedGlass(region: ChromeMaterialRegion, tint: MewtyColor)

    public var isFrostedGlass: Bool {
        if case .frostedGlass = self { true } else { false }
    }
}

/// Complete resolved theme driving Ghostty terminal colors, AppKit chrome surfaces,
/// and theme-driven auxiliary material.
public struct MewtyTheme: Hashable, Sendable, Identifiable {
    public struct Metadata: Hashable, Sendable {
        public let id: String
        public let name: String
        public let author: String?
        public let description: String?
        public let sourcePath: String?
        public let isDark: Bool

        public init(
            id: String,
            name: String,
            author: String? = nil,
            description: String? = nil,
            sourcePath: String? = nil,
            isDark: Bool
        ) {
            self.id = id
            self.name = name
            self.author = author
            self.description = description
            self.sourcePath = sourcePath
            self.isDark = isDark
        }
    }

    public struct TerminalColors: Hashable, Sendable {
        public let background: MewtyColor
        public let foreground: MewtyColor
        public let palette: [MewtyColor]
        public let cursor: MewtyColor?
        public let cursorText: MewtyColor?
        public let selectionBackground: MewtyColor?
        public let selectionForeground: MewtyColor?

        public init(
            background: MewtyColor,
            foreground: MewtyColor,
            palette: [MewtyColor],
            cursor: MewtyColor? = nil,
            cursorText: MewtyColor? = nil,
            selectionBackground: MewtyColor? = nil,
            selectionForeground: MewtyColor? = nil
        ) {
            self.background = background
            self.foreground = foreground
            self.palette = palette
            self.cursor = cursor
            self.cursorText = cursorText
            self.selectionBackground = selectionBackground
            self.selectionForeground = selectionForeground
        }
    }

    public struct ChromeColors: Hashable, Sendable {
        public let windowBackground: MewtyColor
        public let sidebarBackground: MewtyColor
        public let detailsBackground: MewtyColor
        public let sidebarDivider: MewtyColor?
        public let detailsDivider: MewtyColor?
        public let panelBackground: MewtyColor
        public let panelSurface: MewtyColor
        public let panelBorder: MewtyColor

        public init(
            windowBackground: MewtyColor,
            sidebarBackground: MewtyColor,
            detailsBackground: MewtyColor,
            sidebarDivider: MewtyColor?,
            detailsDivider: MewtyColor?,
            panelBackground: MewtyColor,
            panelSurface: MewtyColor,
            panelBorder: MewtyColor
        ) {
            self.windowBackground = windowBackground
            self.sidebarBackground = sidebarBackground
            self.detailsBackground = detailsBackground
            self.sidebarDivider = sidebarDivider
            self.detailsDivider = detailsDivider
            self.panelBackground = panelBackground
            self.panelSurface = panelSurface
            self.panelBorder = panelBorder
        }
    }

    public struct SemanticColors: Hashable, Sendable {
        public let foreground: MewtyColor
        public let secondary: MewtyColor
        public let tertiary: MewtyColor
        public let neutralDot: MewtyColor
        public let accent: MewtyColor
        public let success: MewtyColor
        public let warning: MewtyColor
        public let danger: MewtyColor

        public init(
            foreground: MewtyColor,
            secondary: MewtyColor,
            tertiary: MewtyColor,
            neutralDot: MewtyColor? = nil,
            accent: MewtyColor,
            success: MewtyColor,
            warning: MewtyColor,
            danger: MewtyColor
        ) {
            self.foreground = foreground
            self.secondary = secondary
            self.tertiary = tertiary
            self.neutralDot = neutralDot ?? tertiary.withAlpha(0.55)
            self.accent = accent
            self.success = success
            self.warning = warning
            self.danger = danger
        }
    }

    public struct TabStyleColors: Hashable, Sendable {
        public let foreground: MewtyColor
        public let activeBackground: MewtyColor
        public let activeForeground: MewtyColor
        public let activeBorder: MewtyColor?
        public let hoverBackground: MewtyColor
        public let cornerRadius: CGFloat
        public let indicator: MewtyTabIndicator
        public let indicatorColor: MewtyColor
        public let indicatorSize: CGFloat
        public let activeWeight: Int

        public init(
            foreground: MewtyColor,
            activeBackground: MewtyColor,
            activeForeground: MewtyColor,
            activeBorder: MewtyColor? = nil,
            hoverBackground: MewtyColor,
            cornerRadius: CGFloat = 6,
            indicator: MewtyTabIndicator = .none,
            indicatorColor: MewtyColor,
            indicatorSize: CGFloat = 3,
            activeWeight: Int = 500
        ) {
            self.foreground = foreground
            self.activeBackground = activeBackground
            self.activeForeground = activeForeground
            self.activeBorder = activeBorder
            self.hoverBackground = hoverBackground
            self.cornerRadius = cornerRadius
            self.indicator = indicator
            self.indicatorColor = indicatorColor
            self.indicatorSize = indicatorSize
            self.activeWeight = activeWeight
        }
    }

    public let metadata: Metadata
    public let material: ThemeSurfaceMaterial
    public let terminal: TerminalColors
    public let chrome: ChromeColors
    public let semantic: SemanticColors
    public let tabs: TabStyleColors

    public init(
        metadata: Metadata,
        material: ThemeSurfaceMaterial = .solid,
        terminal: TerminalColors,
        chrome: ChromeColors,
        semantic: SemanticColors,
        tabs: TabStyleColors
    ) {
        self.metadata = metadata
        self.material = material
        self.terminal = terminal
        self.chrome = chrome
        self.semantic = semantic
        self.tabs = tabs
    }

    // MARK: - Material Resolution (Single Source of Truth)

    /// Returns whether this theme renders behind-window frosted glass under `accessibility`.
    public func usesFrostedGlass(accessibility: AccessibilityDisplayOptions) -> Bool {
        guard !accessibility.forcesOpaqueSurfaces else { return false }
        if case .frostedGlass = material {
            return true
        }
        return false
    }

    /// Resolves the concrete surface style (solid fallback or frosted glass + tint) for `region`
    /// under `accessibility`. Views call this centrally instead of checking theme names.
    public func resolvedSurfaceMaterial(
        for region: ChromeMaterialRegion,
        accessibility: AccessibilityDisplayOptions
    ) -> ResolvedSurfaceMaterial {
        let solidFallback: MewtyColor = switch region {
        case .sidebar, .settingsSidebar: chrome.sidebarBackground
        case .details: chrome.detailsBackground
        case .commandPalette: chrome.panelBackground
        }

        guard !accessibility.forcesOpaqueSurfaces,
              case let .frostedGlass(tint, sidebarOpacity, popoverOpacity) = material
        else {
            return .solid(background: solidFallback)
        }

        let opacity: Double = switch region {
        case .sidebar, .details, .settingsSidebar: sidebarOpacity
        case .commandPalette: popoverOpacity
        }
        return .frostedGlass(region: region, tint: tint.withAlpha(opacity))
    }

    // MARK: - Ergonomic Forwarding Properties

    public var id: String { metadata.id }
    public var name: String { metadata.name }
    public var author: String? { metadata.author }
    public var description: String? { metadata.description }
    public var sourcePath: String? { metadata.sourcePath }
    public var isDark: Bool { metadata.isDark }

    public var terminalBackground: MewtyColor { terminal.background }
    public var terminalForeground: MewtyColor { terminal.foreground }
    public var terminalPalette: [MewtyColor] { terminal.palette }
    public var cursorColor: MewtyColor? { terminal.cursor }
    public var cursorTextColor: MewtyColor? { terminal.cursorText }
    public var selectionBackground: MewtyColor? { terminal.selectionBackground }
    public var selectionForeground: MewtyColor? { terminal.selectionForeground }

    public var windowBackground: MewtyColor { chrome.windowBackground }
    public var sidebarBackground: MewtyColor { chrome.sidebarBackground }
    public var detailsBackground: MewtyColor { chrome.detailsBackground }
    public var sidebarDividerColor: MewtyColor? { chrome.sidebarDivider }
    public var detailsDividerColor: MewtyColor? { chrome.detailsDivider }
    public var panelBackground: MewtyColor { chrome.panelBackground }
    public var panelSurface: MewtyColor { chrome.panelSurface }
    public var panelBorder: MewtyColor { chrome.panelBorder }
    public var border: MewtyColor { chrome.panelBorder }
    public var divider: MewtyColor { chrome.sidebarDivider ?? chrome.panelBorder }

    public var foreground: MewtyColor { semantic.foreground }
    public var secondary: MewtyColor { semantic.secondary }
    public var tertiary: MewtyColor { semantic.tertiary }
    public var neutralDot: MewtyColor { semantic.neutralDot }
    public var primaryText: MewtyColor { semantic.foreground }
    public var secondaryText: MewtyColor { semantic.secondary }
    public var tertiaryText: MewtyColor { semantic.tertiary }
    public var accent: MewtyColor { semantic.accent }
    public var success: MewtyColor { semantic.success }
    public var warning: MewtyColor { semantic.warning }
    public var danger: MewtyColor { semantic.danger }
    public var statusRunning: MewtyColor { semantic.warning }
    public var statusWaiting: MewtyColor { semantic.danger }
    public var statusIdle: MewtyColor { semantic.success }

    public var tabForeground: MewtyColor { tabs.foreground }
    public var tabActiveBackground: MewtyColor { tabs.activeBackground }
    public var tabActiveForeground: MewtyColor { tabs.activeForeground }
    public var tabActiveText: MewtyColor { tabs.activeForeground }
    public var tabInactiveText: MewtyColor { tabs.foreground }
    public var tabActiveBorder: MewtyColor? { tabs.activeBorder }
    public var tabHoverBackground: MewtyColor { tabs.hoverBackground }
    public var tabCornerRadius: CGFloat { tabs.cornerRadius }
    public var tabIndicator: MewtyTabIndicator { tabs.indicator }
    public var tabIndicatorColor: MewtyColor { tabs.indicatorColor }
    public var tabIndicatorSize: CGFloat { tabs.indicatorSize }
    public var tabActiveWeight: Int { tabs.activeWeight }

    // MARK: - Semantic Status Dot Colors

    /// Single source of truth mapping `StatusDotTone` to the theme's semantic color.
    public func dotColor(for tone: StatusDotTone) -> MewtyColor {
        switch tone {
        case .running: warning
        case .attention: danger
        case .completed: success
        case .neutral: neutralDot
        }
    }

    /// Platform-independent status dot color derived from the theme's semantic tokens.
    public func dotColor(for status: AgentStatus) -> MewtyColor {
        switch status {
        case .running: warning
        case .idle: success
        case .waitingInput: danger
        }
    }

    /// Tab-aware status dot color respecting `hasCompletedTurn` (plain `.idle` without completed
    /// turn or shell uses neutral dot; only confirmed completion uses green).
    public func dotColor(
        for status: AgentStatus,
        agentKind: AgentKind,
        hasCompletedTurn: Bool = false
    ) -> MewtyColor {
        dotColor(for: StatusDotPresentation.forTab(
            status: status,
            agentKind: agentKind,
            hasCompletedTurn: hasCompletedTurn
        ))
    }

    /// Unified subagent status dot color shared across the left rail, details inspector,
    /// and command palette.
    public func subagentDotColor(for state: SubagentState) -> MewtyColor {
        dotColor(for: StatusDotPresentation.forSubagent(state))
    }
}
