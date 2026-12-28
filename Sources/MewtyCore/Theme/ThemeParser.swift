import CoreGraphics
import Foundation
import OSLog

/// Canonical fallback ANSI palettes shared by `ThemeParser` and `ThemeManager`.
public enum ThemeDefaults {
    public static let darkANSIPalette: [MewtyColor] = [
        MewtyColor(r8: 0x1E, g8: 0x21, b8: 0x27),
        MewtyColor(r8: 0xE0, g8: 0x6C, b8: 0x75),
        MewtyColor(r8: 0x98, g8: 0xC3, b8: 0x79),
        MewtyColor(r8: 0xD1, g8: 0x9A, b8: 0x66),
        MewtyColor(r8: 0x61, g8: 0xAF, b8: 0xEF),
        MewtyColor(r8: 0xC6, g8: 0x78, b8: 0xDD),
        MewtyColor(r8: 0x56, g8: 0xB6, b8: 0xC2),
        MewtyColor(r8: 0xAB, g8: 0xB2, b8: 0xBF),
        MewtyColor(r8: 0x5C, g8: 0x63, b8: 0x70),
        MewtyColor(r8: 0xE0, g8: 0x6C, b8: 0x75),
        MewtyColor(r8: 0x98, g8: 0xC3, b8: 0x79),
        MewtyColor(r8: 0xD1, g8: 0x9A, b8: 0x66),
        MewtyColor(r8: 0x61, g8: 0xAF, b8: 0xEF),
        MewtyColor(r8: 0xC6, g8: 0x78, b8: 0xDD),
        MewtyColor(r8: 0x56, g8: 0xB6, b8: 0xC2),
        MewtyColor(r8: 0xFF, g8: 0xFF, b8: 0xFF),
    ]

    public static let lightANSIPalette: [MewtyColor] = [
        MewtyColor(r8: 0x1A, g8: 0x1A, b8: 0x1A),
        MewtyColor(r8: 0xA3, g8: 0x3A, b8: 0x3A),
        MewtyColor(r8: 0x2B, g8: 0x5A, b8: 0x38),
        MewtyColor(r8: 0xA8, g8: 0x5A, b8: 0x20),
        MewtyColor(r8: 0x4A, g8: 0x7A, b8: 0x8A),
        MewtyColor(r8: 0x4A, g8: 0x3A, b8: 0x6A),
        MewtyColor(r8: 0x3A, g8: 0x7A, b8: 0x6A),
        MewtyColor(r8: 0x47, g8: 0x46, b8: 0x46),
        MewtyColor(r8: 0x8C, g8: 0x8A, b8: 0x80),
        MewtyColor(r8: 0xC3, g8: 0x6A, b8: 0x6A),
        MewtyColor(r8: 0x6B, g8: 0x9A, b8: 0x78),
        MewtyColor(r8: 0xC8, g8: 0x8A, b8: 0x50),
        MewtyColor(r8: 0x7A, g8: 0x9A, b8: 0xAA),
        MewtyColor(r8: 0x8A, g8: 0x7A, b8: 0x9A),
        MewtyColor(r8: 0x6A, g8: 0xBA, b8: 0xAA),
        MewtyColor(r8: 0x2F, g8: 0x2E, b8: 0x2E),
    ]
}

/// Structured error returned by `ThemeParser.parseResult(_:fallbackID:sourcePath:)`.
public enum ThemeParseError: Error, Equatable, Sendable, LocalizedError {
    case fileUnreadable(path: String, reason: String)
    case missingTerminalSection

    public var errorDescription: String? {
        switch self {
        case let .fileUnreadable(path, reason):
            return "Unable to read theme file at \(path): \(reason)"
        case .missingTerminalSection:
            return "Theme definition is missing required [terminal] section"
        }
    }
}

/// Zero-dependency parser for `.mewtytheme` and `.ottytheme` TOML theme files.
public enum ThemeParser {
    private static let logger = Logger(subsystem: "dev.mewty.terminal", category: "ThemeParser")

    /// WCAG 2.x perceptual contrast midpoint (`sqrt(1.05 * 0.05) - 0.05 ≈ 0.1791`).
    private static let darkModeLuminanceThreshold: Double = 0.179

    /// Near-black WCAG linear luminance threshold (equivalent to ~sRGB 0.05).
    private static let nearBlackLuminanceThreshold: Double = 0.005

    private enum BorderSpec {
        case unspecified
        case hidden
        case auto
        case color(MewtyColor, CGFloat)
    }

    private struct TerminalResolution {
        let colors: MewtyTheme.TerminalColors
        let isDark: Bool
    }

    /// Parses a `.mewtytheme` or `.ottytheme` file at the given URL, logging failures via `OSLog`.
    public static func parseFile(at url: URL) -> MewtyTheme? {
        switch parseFileResult(at: url) {
        case let .success(theme):
            return theme
        case let .failure(error):
            logger.warning("Failed to parse theme file \(url.lastPathComponent, privacy: .public): \(error.localizedDescription, privacy: .public)")
            return nil
        }
    }

    /// Parses a theme file at the given URL and returns a structured `Result`.
    public static func parseFileResult(at url: URL) -> Result<MewtyTheme, ThemeParseError> {
        let raw: String
        do {
            raw = try String(contentsOf: url, encoding: .utf8)
        } catch {
            return .failure(.fileUnreadable(path: url.path, reason: error.localizedDescription))
        }
        let stem = url.deletingPathExtension().lastPathComponent
        return parseResult(raw, fallbackID: stem, sourcePath: url.path)
    }

    /// Parses raw TOML theme text into a `MewtyTheme`, logging parse failures via `OSLog`.
    public static func parse(
        _ contents: String,
        fallbackID: String = "custom",
        sourcePath: String? = nil
    ) -> MewtyTheme? {
        switch parseResult(contents, fallbackID: fallbackID, sourcePath: sourcePath) {
        case let .success(theme):
            return theme
        case let .failure(error):
            logger.warning("Failed to parse theme '\(fallbackID, privacy: .public)': \(error.localizedDescription, privacy: .public)")
            return nil
        }
    }

    /// Parses raw TOML theme text into a structured `Result<MewtyTheme, ThemeParseError>`.
    public static func parseResult(
        _ contents: String,
        fallbackID: String = "custom",
        sourcePath: String? = nil
    ) -> Result<MewtyTheme, ThemeParseError> {
        let sections = TOMLScanner.parseSections(contents)
        guard let terminalSec = sections["terminal"] else {
            return .failure(.missingTerminalSection)
        }

        let metaSec = sections["meta"] ?? [:]
        let cursorSec = sections["cursor"] ?? [:]
        let tokenSec = sections["token"] ?? [:]
        let panelSec = sections["panel"] ?? [:]
        let windowSec = sections["window"] ?? [:]
        let macSec = sections["mac"] ?? [:]
        let macSidebarSec = sections["mac.sidebar"] ?? [:]
        let sidebarSec = sections["sidebar"] ?? [:]
        let tabsPanelSec = sections["tabs-panel"] ?? [:]
        let detailsPanelSec = sections["details-panel"] ?? [:]
        let tabSec = sections["tab"] ?? [:]
        let tabActiveSec = sections["tab.active"] ?? [:]
        let tabHoverSec = sections["tab.hover"] ?? [:]
        let containerSec = sections["container"] ?? [:]
        let dividerSec = sections["divider"] ?? [:]

        let name = metaSec["name"]?.stringValue?.nonEmpty ?? prettifyID(fallbackID)
        let id = slugify(fallbackID.nonEmpty ?? name)
        let author = metaSec["author"]?.stringValue?.nonEmpty
        let description = metaSec["description"]?.stringValue?.nonEmpty

        let terminalResolution = resolveTerminal(
            terminal: terminalSec,
            cursor: cursorSec,
            panel: panelSec,
            meta: metaSec
        )
        let isDark = terminalResolution.isDark
        let terminalColors = terminalResolution.colors

        let semanticColors = resolveTokens(
            token: tokenSec,
            terminal: terminalColors,
            isDark: isDark
        )

        let chromeColors = resolveChrome(
            window: windowSec,
            mac: macSec,
            macSidebar: macSidebarSec,
            sidebar: sidebarSec,
            tabsPanel: tabsPanelSec,
            detailsPanel: detailsPanelSec,
            panel: panelSec,
            divider: dividerSec,
            terminal: terminalColors,
            isDark: isDark
        )

        let tabColors = resolveTabs(
            tab: tabSec,
            tabActive: tabActiveSec,
            tabHover: tabHoverSec,
            token: tokenSec,
            semantic: semanticColors,
            panelBorder: chromeColors.panelBorder,
            isDark: isDark
        )

        let containerStyle = resolveContainer(
            container: containerSec,
            panelBorder: chromeColors.panelBorder
        )

        let metadata = MewtyTheme.Metadata(
            id: id,
            name: name,
            author: author,
            description: description,
            sourcePath: sourcePath,
            isDark: isDark
        )

        return .success(
            MewtyTheme(
                metadata: metadata,
                terminal: terminalColors,
                chrome: chromeColors,
                semantic: semanticColors,
                tabs: tabColors,
                container: containerStyle
            )
        )
    }

    /// Forwarding helper preserved for legacy callers migrating to `OttyThemeMigrator`.
    public static func parseConfigPreferences(_ contents: String) -> OttyThemePreferences {
        OttyThemeMigrator.parseConfigPreferences(contents)
    }

    // MARK: - Section Resolvers

    private static func resolveTerminal(
        terminal: [String: TOMLValue],
        cursor: [String: TOMLValue],
        panel: [String: TOMLValue],
        meta: [String: TOMLValue]
    ) -> TerminalResolution {
        let rawPalette = (terminal["palette"]?.stringArrayValue ?? [])
            .compactMap { MewtyColor(parsing: $0) }

        let rawBgString = terminal["background"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines)
        let rawBgLower = rawBgString?.lowercased()
        let isTransparentBg = rawBgLower == "none" || rawBgLower == "transparent"
        let explicitTermBg = rawBgString.flatMap { MewtyColor(parsing: $0) }
        let explicitTermFg = terminal["foreground"]?.stringValue.flatMap { MewtyColor(parsing: $0) }

        let modeString = meta["mode"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let isDark: Bool
        if modeString == "dark" {
            isDark = true
        } else if modeString == "light" {
            isDark = false
        } else if let bg = explicitTermBg {
            isDark = bg.relativeLuminance < darkModeLuminanceThreshold
        } else if let fg = explicitTermFg {
            isDark = fg.relativeLuminance >= darkModeLuminanceThreshold
        } else {
            isDark = true
        }

        let fallbackBg = isDark
            ? MewtyColor(r8: 0x20, g8: 0x24, b8: 0x2C)
            : MewtyColor(r8: 0xF8, g8: 0xF8, b8: 0xFA)
        let fallbackFg = isDark
            ? MewtyColor(r8: 0xE5, g8: 0xE9, b8: 0xF0)
            : MewtyColor(r8: 0x1E, g8: 0x22, b8: 0x29)

        let terminalBackground = explicitTermBg
            ?? (panel["background"]?.stringValue.flatMap(MewtyColor.init(parsing:)) ?? fallbackBg)
        let terminalForeground = explicitTermFg ?? fallbackFg

        let palette = normalizedPalette(rawPalette, isDark: isDark)

        let cursorColor = parseColor(terminal["cursor"]) ?? parseColor(cursor["color"])
        let cursorTextColor = parseColor(terminal["cursor-text"]) ?? parseColor(cursor["text"])
        let selectionBackground = parseColor(terminal["selection-background"])
        let selectionForeground = parseColor(terminal["selection-foreground"])

        return TerminalResolution(
            colors: MewtyTheme.TerminalColors(
                background: terminalBackground,
                backgroundIsTransparent: isTransparentBg,
                foreground: terminalForeground,
                palette: palette,
                cursor: cursorColor,
                cursorText: cursorTextColor,
                selectionBackground: selectionBackground,
                selectionForeground: selectionForeground
            ),
            isDark: isDark
        )
    }

    private static func resolveTokens(
        token: [String: TOMLValue],
        terminal: MewtyTheme.TerminalColors,
        isDark: Bool
    ) -> MewtyTheme.SemanticColors {
        let foreground =
            parseColor(token["foreground"])
                ?? parseColor(token["primary"])
                ?? terminal.foreground

        let secondary =
            parseColor(token["secondary"])
                ?? foreground.blended(withFraction: isDark ? 0.36 : 0.44, of: terminal.background)

        let tertiary =
            parseColor(token["tertiary"])
                ?? foreground.blended(withFraction: isDark ? 0.58 : 0.64, of: terminal.background)

        let accent = parseColor(token["accent"]) ?? terminal.palette[4]
        let success = parseColor(token["success"]) ?? terminal.palette[2]
        let warning = parseColor(token["warning"]) ?? terminal.palette[3]
        let danger = parseColor(token["danger"]) ?? terminal.palette[1]

        return MewtyTheme.SemanticColors(
            foreground: foreground,
            secondary: secondary,
            tertiary: tertiary,
            accent: accent,
            success: success,
            warning: warning,
            danger: danger
        )
    }

    private static func resolveChrome(
        window: [String: TOMLValue],
        mac: [String: TOMLValue],
        macSidebar: [String: TOMLValue],
        sidebar: [String: TOMLValue],
        tabsPanel: [String: TOMLValue],
        detailsPanel: [String: TOMLValue],
        panel: [String: TOMLValue],
        divider: [String: TOMLValue],
        terminal: MewtyTheme.TerminalColors,
        isDark: Bool
    ) -> MewtyTheme.ChromeColors {
        // Window material & background (`[mac]` overrides `[window]` on macOS)
        let windowMaterial: MewtyMaterial = if let macMatRaw = mac["material"]?.stringValue {
            MewtyMaterial(parsing: macMatRaw)
        } else {
            MewtyMaterial(parsing: window["material"]?.stringValue)
        }

        let windowBackground =
            parseColor(mac["color"])
                ?? parseColor(window["background"])
                ?? terminal.background

        let defaultSidebarBg: MewtyColor = {
            if isDark {
                if terminal.background.relativeLuminance < nearBlackLuminanceThreshold {
                    return terminal.background.blended(withFraction: 0.04, of: .white)
                }
                return terminal.background.blended(withFraction: 0.14, of: .black)
            } else {
                return terminal.background.blended(withFraction: 0.035, of: .black)
            }
        }()

        let panelBackground = parseColor(panel["background"]) ?? defaultSidebarBg
        let panelSurface = parseColor(panel["surface"]) ?? (
            isDark
                ? panelBackground.blended(withFraction: 0.07, of: .white)
                : MewtyColor.white
        )
        let defaultBorder = (isDark ? MewtyColor.white : MewtyColor.black)
            .withAlpha(isDark ? 0.09 : 0.10)
        let panelBorder = parseColor(panel["border"]) ?? defaultBorder

        let sidebarMaterial: MewtyMaterial = {
            if let v = macSidebar["material"]?.stringValue { return MewtyMaterial(parsing: v) }
            if let v = tabsPanel["material"]?.stringValue { return MewtyMaterial(parsing: v) }
            if let v = sidebar["material"]?.stringValue { return MewtyMaterial(parsing: v) }
            return .none
        }()

        let resolvedSidebarBg: MewtyColor = {
            if let c = parseColor(macSidebar["color"]) { return c }
            if isNoneKeyword(tabsPanel["background"]) { return .clear }
            if let c = resolveSurfaceColor(tabsPanel["background"], panelSurface: panelSurface, panelBg: panelBackground) {
                return c
            }
            if isNoneKeyword(sidebar["background"]) { return .clear }
            if let c = resolveSurfaceColor(sidebar["background"], panelSurface: panelSurface, panelBg: panelBackground) {
                return c
            }
            if windowMaterial.isTranslucent {
                return .clear
            }
            if sidebarMaterial.isTranslucent {
                return isDark ? terminal.background.withAlpha(0.28) : MewtyColor.white.withAlpha(0.20)
            }
            return parseColor(panel["background"]) ?? defaultSidebarBg
        }()

        let detailsMaterial: MewtyMaterial = {
            if let v = detailsPanel["material"]?.stringValue { return MewtyMaterial(parsing: v) }
            return sidebarMaterial
        }()

        let resolvedDetailsBg: MewtyColor = {
            if isNoneKeyword(detailsPanel["background"]) { return .clear }
            if let c = resolveSurfaceColor(detailsPanel["background"], panelSurface: panelSurface, panelBg: panelBackground) {
                return c
            }
            return resolvedSidebarBg
        }()

        let dividerColorFallback = parseColor(divider["color"]) ?? panelBorder
        let sidebarBorderSpec = parseBorder(tabsPanel["border-right"] ?? sidebar["border-right"])
        let sidebarDivider: MewtyColor? = switch sidebarBorderSpec {
        case .hidden: nil
        case .auto, .unspecified: dividerColorFallback
        case let .color(c, _): c
        }

        let detailsBorderSpec = parseBorder(detailsPanel["border-left"] ?? detailsPanel["border-right"])
        let detailsDivider: MewtyColor? = switch detailsBorderSpec {
        case .hidden: nil
        case .auto: dividerColorFallback
        case .unspecified: sidebarDivider
        case let .color(c, _): c
        }

        return MewtyTheme.ChromeColors(
            windowBackground: windowBackground,
            windowMaterial: windowMaterial,
            sidebarBackground: resolvedSidebarBg,
            sidebarMaterial: sidebarMaterial,
            detailsBackground: resolvedDetailsBg,
            detailsMaterial: detailsMaterial,
            sidebarDivider: sidebarDivider,
            detailsDivider: detailsDivider,
            panelBackground: panelBackground,
            panelSurface: panelSurface,
            panelBorder: panelBorder
        )
    }

    private static func resolveTabs(
        tab: [String: TOMLValue],
        tabActive: [String: TOMLValue],
        tabHover: [String: TOMLValue],
        token: [String: TOMLValue],
        semantic: MewtyTheme.SemanticColors,
        panelBorder: MewtyColor,
        isDark: Bool
    ) -> MewtyTheme.TabStyleColors {
        let foreground = parseColor(tab["foreground"]) ?? semantic.secondary
        let activeBackground =
            parseColor(tabActive["background"])
                ?? parseColor(token["active-bg"])
                ?? (isDark ? MewtyColor.white.withAlpha(0.11) : MewtyColor.black.withAlpha(0.08))
        let activeForeground = parseColor(tabActive["foreground"]) ?? semantic.foreground
        let hoverBackground =
            parseColor(tabHover["background"])
                ?? parseColor(token["hover-bg"])
                ?? (isDark ? MewtyColor.white.withAlpha(0.055) : MewtyColor.black.withAlpha(0.045))

        let activeBorder: MewtyColor? = switch parseBorder(tabActive["border"]) {
        case let .color(c, _): c
        case .auto: panelBorder
        case .hidden, .unspecified: nil
        }

        let rawRadius = tab["radius"]?.numberValue ?? token["radius"]?.numberValue ?? 6.0
        let cornerRadius = CGFloat(min(max(rawRadius, 0), 14))

        let indicator: MewtyTabIndicator = (tab["indicator"]?.stringValue?.lowercased() == "bar") ? .bar : .none
        let indicatorColor = parseColor(tabActive["indicator-color"])
            ?? parseColor(tab["indicator-color"])
            ?? semantic.accent
        let indicatorSize = CGFloat(max(1.0, tab["indicator-size"]?.numberValue ?? 3.0))
        let activeWeight = Int(tabActive["font-weight"]?.numberValue ?? 500)

        return MewtyTheme.TabStyleColors(
            foreground: foreground,
            activeBackground: activeBackground,
            activeForeground: activeForeground,
            activeBorder: activeBorder,
            hoverBackground: hoverBackground,
            cornerRadius: cornerRadius,
            indicator: indicator,
            indicatorColor: indicatorColor,
            indicatorSize: indicatorSize,
            activeWeight: activeWeight
        )
    }

    private static func resolveContainer(
        container: [String: TOMLValue],
        panelBorder: MewtyColor
    ) -> MewtyContainerStyle {
        let background = parseColor(container["background"])
        let cornerRadius = CGFloat(max(0, container["radius"]?.numberValue ?? 0))
        let margin = parseEdgeInsets(container["margin"])
        let (borderColor, borderWidth): (MewtyColor?, CGFloat) = switch parseBorder(container["border"]) {
        case let .color(c, w): (c, w)
        case .auto: (panelBorder, 1)
        case .hidden, .unspecified: (nil, 0)
        }
        let shadowRaw = container["shadow"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let hasShadow = shadowRaw != nil && shadowRaw != "none" && !(shadowRaw?.isEmpty ?? true)

        return MewtyContainerStyle(
            background: background,
            cornerRadius: cornerRadius,
            margin: margin,
            borderColor: borderColor,
            borderWidth: borderWidth,
            hasShadow: hasShadow
        )
    }

    // MARK: - Field Helpers

    private static func isNoneKeyword(_ value: TOMLValue?) -> Bool {
        value?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == "none"
    }

    private static func parseColor(_ value: TOMLValue?) -> MewtyColor? {
        guard let str = value?.stringValue else { return nil }
        return MewtyColor(parsing: str)
    }

    private static func resolveSurfaceColor(
        _ value: TOMLValue?,
        panelSurface: MewtyColor,
        panelBg: MewtyColor
    ) -> MewtyColor? {
        guard let raw = value?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines) else {
            return nil
        }
        switch raw.lowercased() {
        case "surface": return panelSurface
        case "background": return panelBg
        default: return MewtyColor(parsing: raw)
        }
    }

    private static func parseBorder(_ value: TOMLValue?) -> BorderSpec {
        guard let raw = value?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines),
              !raw.isEmpty
        else {
            return .unspecified
        }
        let lower = raw.lowercased()
        if lower == "none" || lower == "0" || lower == "0px" {
            return .hidden
        }
        if lower == "auto" {
            return .auto
        }
        if let direct = MewtyColor(parsing: raw) {
            return .color(direct, 1)
        }

        // Extract functional `rgb(...)`/`rgba(...)` color first so internal spaces don't split across tokens.
        var working = raw
        var extractedColor: MewtyColor?
        if let fnRange = working.range(of: "rgba(", options: .caseInsensitive)
            ?? working.range(of: "rgb(", options: .caseInsensitive),
           let closeIdx = working[fnRange.lowerBound...].firstIndex(of: ")")
        {
            let fullRange = fnRange.lowerBound ... closeIdx
            let slice = String(working[fullRange])
            guard let parsedColor = MewtyColor(parsing: slice) else {
                return .unspecified
            }
            extractedColor = parsedColor
            working.removeSubrange(fullRange)
        }

        let knownStyles: Set<String> = ["solid", "dashed", "dotted", "double", "groove", "ridge", "inset", "outset"]
        var width: CGFloat?
        var sawAuto = false
        var sawNone = false

        for token in working.split(whereSeparator: \.isWhitespace).map(String.init) {
            let tokenLower = token.lowercased()
            if tokenLower == "none" {
                sawNone = true
            } else if tokenLower == "auto" {
                sawAuto = true
            } else if knownStyles.contains(tokenLower) {
                continue
            } else if extractedColor == nil, let color = MewtyColor(parsing: token) {
                extractedColor = color
            } else if width == nil, let parsedWidth = parsePixelWidth(tokenLower) {
                width = parsedWidth
            } else {
                // Unrecognized garbage token -> `.unspecified`, never `.auto`.
                return .unspecified
            }
        }

        if sawNone {
            return .hidden
        }
        if let width, width == 0 {
            return .hidden
        }
        let resolvedWidth = width ?? 1
        if let extractedColor {
            return .color(extractedColor, resolvedWidth)
        }
        if sawAuto {
            return .auto
        }
        return .unspecified
    }

    private static func parsePixelWidth(_ lowerToken: String) -> CGFloat? {
        let stripped = lowerToken.hasSuffix("px")
            ? String(lowerToken.dropLast(2))
            : lowerToken
        guard !stripped.isEmpty,
              let parsed = Double(stripped),
              parsed.isFinite,
              parsed >= 0
        else { return nil }
        return CGFloat(parsed)
    }

    private static func parseEdgeInsets(_ value: TOMLValue?) -> MewtyEdgeInsets {
        guard let value else { return .zero }
        if let single = value.numberValue, single.isFinite {
            let v = CGFloat(max(0, single))
            return MewtyEdgeInsets(top: v, right: v, bottom: v, left: v)
        }
        if let arr = value.numberArrayValue {
            let clamped = arr.map { $0.isFinite ? CGFloat(max(0, $0)) : 0 }
            switch clamped.count {
            case 1:
                return MewtyEdgeInsets(top: clamped[0], right: clamped[0], bottom: clamped[0], left: clamped[0])
            case 2:
                return MewtyEdgeInsets(top: clamped[0], right: clamped[1], bottom: clamped[0], left: clamped[1])
            case 3:
                return MewtyEdgeInsets(top: clamped[0], right: clamped[1], bottom: clamped[2], left: clamped[1])
            case 4:
                return MewtyEdgeInsets(top: clamped[0], right: clamped[1], bottom: clamped[2], left: clamped[3])
            default:
                return .zero
            }
        }
        return .zero
    }

    private static func normalizedPalette(
        _ parsed: [MewtyColor],
        isDark: Bool
    ) -> [MewtyColor] {
        let defaults = isDark ? ThemeDefaults.darkANSIPalette : ThemeDefaults.lightANSIPalette
        var result = Array(parsed.prefix(16))
        while result.count < 16 {
            result.append(defaults[result.count])
        }
        return result
    }

    static func slugify(_ text: String) -> String {
        let allowed = text.lowercased().map { ch -> Character in
            ch.isLetter || ch.isNumber ? ch : "-"
        }
        let slug = String(allowed)
            .split(separator: "-", omittingEmptySubsequences: true)
            .joined(separator: "-")
        return slug.isEmpty ? "theme" : slug
    }

    private static func prettifyID(_ id: String) -> String {
        id.split(whereSeparator: { $0 == "-" || $0 == "_" })
            .map { $0.prefix(1).uppercased() + $0.dropFirst() }
            .joined(separator: " ")
    }
}

private extension String {
    var nonEmpty: String? {
        let trimmed = trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }
}
