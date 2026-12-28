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
    /// Returns `nil` for `"none"`, `"auto"`, non-finite values, invalid alpha strings,
    /// or unrecognized inputs.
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
        // Reject leading signs (`+`/`-`), underscores, or non-ASCII digits.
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
            // Legacy comma-separated syntax cannot be mixed with `/`.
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
            // CSS Color 4 space-separated syntax: `rgb(r g b / a)`
            let halves = body.split(separator: "/", omittingEmptySubsequences: false)
            guard halves.count == 2 else { return nil }
            let leftTokens = halves[0].split(whereSeparator: \.isWhitespace).map(String.init)
            let rightTokens = halves[1].split(whereSeparator: \.isWhitespace).map(String.init)
            guard leftTokens.count == 3, rightTokens.count == 1 else { return nil }
            rgbTokens = leftTokens
            alphaToken = rightTokens[0]
        } else {
            // CSS Color 4 space-separated opaque syntax: `rgb(r g b)`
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

/// Native backdrop material token parsed from `[window]`, `[sidebar]`, or `[mac]` theme sections.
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

/// Terminal viewport card styling parsed from the theme `[container]` section (e.g. `Floating Card`).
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

/// Complete resolved theme derived from a `.mewtytheme` or `.ottytheme` file (or built-in fallback),
/// driving both terminal color configuration and every chrome surface.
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
        public let backgroundIsTransparent: Bool
        public let foreground: MewtyColor
        public let palette: [MewtyColor]
        public let cursor: MewtyColor?
        public let cursorText: MewtyColor?
        public let selectionBackground: MewtyColor?
        public let selectionForeground: MewtyColor?

        public init(
            background: MewtyColor,
            backgroundIsTransparent: Bool = false,
            foreground: MewtyColor,
            palette: [MewtyColor],
            cursor: MewtyColor? = nil,
            cursorText: MewtyColor? = nil,
            selectionBackground: MewtyColor? = nil,
            selectionForeground: MewtyColor? = nil
        ) {
            self.background = background
            self.backgroundIsTransparent = backgroundIsTransparent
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
        public let windowMaterial: MewtyMaterial
        public let sidebarBackground: MewtyColor
        public let sidebarMaterial: MewtyMaterial
        public let detailsBackground: MewtyColor
        public let detailsMaterial: MewtyMaterial
        public let sidebarDivider: MewtyColor?
        public let detailsDivider: MewtyColor?
        public let panelBackground: MewtyColor
        public let panelSurface: MewtyColor
        public let panelBorder: MewtyColor

        public init(
            windowBackground: MewtyColor,
            windowMaterial: MewtyMaterial = .none,
            sidebarBackground: MewtyColor,
            sidebarMaterial: MewtyMaterial = .none,
            detailsBackground: MewtyColor,
            detailsMaterial: MewtyMaterial = .none,
            sidebarDivider: MewtyColor?,
            detailsDivider: MewtyColor?,
            panelBackground: MewtyColor,
            panelSurface: MewtyColor,
            panelBorder: MewtyColor
        ) {
            self.windowBackground = windowBackground
            self.windowMaterial = windowMaterial
            self.sidebarBackground = sidebarBackground
            self.sidebarMaterial = sidebarMaterial
            self.detailsBackground = detailsBackground
            self.detailsMaterial = detailsMaterial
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
        public let accent: MewtyColor
        public let success: MewtyColor
        public let warning: MewtyColor
        public let danger: MewtyColor

        public init(
            foreground: MewtyColor,
            secondary: MewtyColor,
            tertiary: MewtyColor,
            accent: MewtyColor,
            success: MewtyColor,
            warning: MewtyColor,
            danger: MewtyColor
        ) {
            self.foreground = foreground
            self.secondary = secondary
            self.tertiary = tertiary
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
    public let terminal: TerminalColors
    public let chrome: ChromeColors
    public let semantic: SemanticColors
    public let tabs: TabStyleColors
    public let container: MewtyContainerStyle

    public init(
        metadata: Metadata,
        terminal: TerminalColors,
        chrome: ChromeColors,
        semantic: SemanticColors,
        tabs: TabStyleColors,
        container: MewtyContainerStyle = .flush
    ) {
        self.metadata = metadata
        self.terminal = terminal
        self.chrome = chrome
        self.semantic = semantic
        self.tabs = tabs
        self.container = container
    }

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
        self.init(
            metadata: Metadata(
                id: id,
                name: name,
                author: author,
                description: description,
                sourcePath: sourcePath,
                isDark: isDark
            ),
            terminal: TerminalColors(
                background: terminalBackground,
                backgroundIsTransparent: terminalBackgroundIsTransparent,
                foreground: terminalForeground,
                palette: terminalPalette,
                cursor: cursorColor,
                cursorText: cursorTextColor,
                selectionBackground: selectionBackground,
                selectionForeground: selectionForeground
            ),
            chrome: ChromeColors(
                windowBackground: windowBackground,
                windowMaterial: windowMaterial,
                sidebarBackground: sidebarBackground,
                sidebarMaterial: sidebarMaterial,
                detailsBackground: detailsBackground,
                detailsMaterial: detailsMaterial,
                sidebarDivider: sidebarDividerColor,
                detailsDivider: detailsDividerColor,
                panelBackground: panelBackground,
                panelSurface: panelSurface,
                panelBorder: panelBorder
            ),
            semantic: SemanticColors(
                foreground: foreground,
                secondary: secondary,
                tertiary: tertiary,
                accent: accent,
                success: success,
                warning: warning,
                danger: danger
            ),
            tabs: TabStyleColors(
                foreground: tabForeground,
                activeBackground: tabActiveBackground,
                activeForeground: tabActiveForeground,
                activeBorder: tabActiveBorder,
                hoverBackground: tabHoverBackground,
                cornerRadius: tabCornerRadius,
                indicator: tabIndicator,
                indicatorColor: tabIndicatorColor,
                indicatorSize: tabIndicatorSize,
                activeWeight: tabActiveWeight
            ),
            container: container
        )
    }

    // MARK: - Ergonomic Forwarding Properties

    public var id: String { metadata.id }
    public var name: String { metadata.name }
    public var author: String? { metadata.author }
    public var description: String? { metadata.description }
    public var sourcePath: String? { metadata.sourcePath }
    public var isDark: Bool { metadata.isDark }

    public var terminalBackground: MewtyColor { terminal.background }
    public var terminalBackgroundIsTransparent: Bool { terminal.backgroundIsTransparent }
    public var terminalForeground: MewtyColor { terminal.foreground }
    public var terminalPalette: [MewtyColor] { terminal.palette }
    public var cursorColor: MewtyColor? { terminal.cursor }
    public var cursorTextColor: MewtyColor? { terminal.cursorText }
    public var selectionBackground: MewtyColor? { terminal.selectionBackground }
    public var selectionForeground: MewtyColor? { terminal.selectionForeground }

    public var windowBackground: MewtyColor { chrome.windowBackground }
    public var windowMaterial: MewtyMaterial { chrome.windowMaterial }
    public var sidebarBackground: MewtyColor { chrome.sidebarBackground }
    public var sidebarMaterial: MewtyMaterial { chrome.sidebarMaterial }
    public var detailsBackground: MewtyColor { chrome.detailsBackground }
    public var detailsMaterial: MewtyMaterial { chrome.detailsMaterial }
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

    public var usesAnyTranslucency: Bool {
        windowMaterial.isTranslucent
            || sidebarMaterial.isTranslucent
            || detailsMaterial.isTranslucent
            || terminalBackgroundIsTransparent
    }

    /// Five compact preview swatch colors summarizing the theme palette.
    public var swatchColors: [MewtyColor] {
        let red = terminalPalette.count > 1 ? terminalPalette[1] : danger
        let green = terminalPalette.count > 2 ? terminalPalette[2] : success
        let blue = terminalPalette.count > 4 ? terminalPalette[4] : accent
        return [terminalBackground, accent, green, red, blue]
    }

    /// Returns a copy of this theme with a reassigned unique identifier.
    public func withID(_ newID: String) -> MewtyTheme {
        MewtyTheme(
            metadata: Metadata(
                id: newID,
                name: metadata.name,
                author: metadata.author,
                description: metadata.description,
                sourcePath: metadata.sourcePath,
                isDark: metadata.isDark
            ),
            terminal: terminal,
            chrome: chrome,
            semantic: semantic,
            tabs: tabs,
            container: container
        )
    }

    // MARK: - Semantic Status Dot Colors

    /// Platform-independent status dot color derived from the theme's semantic tokens:
    /// - `.running`: warm yellow (`warning`) — actively working
    /// - `.idle`: calm green (`success`) — completed / ready
    /// - `.waitingInput`: crisp red (`danger`) — needs user intervention
    public func dotColor(for status: AgentStatus) -> MewtyColor {
        switch status {
        case .running:
            return warning.withAlpha(0.96)
        case .idle:
            return success.withAlpha(isDark ? 0.90 : 0.92)
        case .waitingInput:
            return danger.withAlpha(0.98)
        }
    }

    /// Tab-aware status dot color: plain idle `.shell` tabs stay quiet neutral gray while
    /// coding agent tabs use the full 3-state semaphore (yellow working, green completed,
    /// red needs intervention).
    public func dotColor(for status: AgentStatus, agentKind: AgentKind) -> MewtyColor {
        if agentKind == .shell && status == .idle {
            return tertiary.withAlpha(isDark ? 0.48 : 0.55)
        }
        return dotColor(for: status)
    }

    /// Unified subagent status dot color shared across the left rail, details inspector,
    /// and command palette:
    /// - error or `.waitingInput`: red (`danger`)
    /// - `.running`: yellow (`warning`)
    /// - finished or `.idle`: green (`success`)
    public func subagentDotColor(
        isFinished: Bool,
        isError: Bool,
        status: AgentStatus
    ) -> MewtyColor {
        if isError {
            return danger.withAlpha(0.96)
        }
        if isFinished {
            return success.withAlpha(isDark ? 0.88 : 0.90)
        }
        return dotColor(for: status)
    }

    /// Convenience overload computing the subagent dot color directly from a `SubagentNode`.
    public func subagentDotColor(for node: SubagentNode) -> MewtyColor {
        subagentDotColor(isFinished: node.isFinished, isError: node.isError, status: node.status)
    }
}
