import Foundation

/// Parsed Otty config theme slot preferences from `~/.config/otty/config.toml`.
public struct OttyThemePreferences: Equatable, Sendable {
    public let lightThemeName: String?
    public let darkThemeName: String?

    public init(lightThemeName: String?, darkThemeName: String?) {
        self.lightThemeName = lightThemeName
        self.darkThemeName = darkThemeName
    }
}

/// Zero-dependency parser for Otty's `.ottytheme` TOML theme files and `config.toml` theme slots.
public enum OttyThemeParser {
    private enum BorderSpec {
        case unspecified
        case hidden
        case auto
        case color(MewtyColor, CGFloat)
    }

    private enum TOMLValue {
        case string(String)
        case number(Double)
        case bool(Bool)
        case stringArray([String])
        case numberArray([Double])

        var stringValue: String? {
            if case let .string(v) = self { return v }
            return nil
        }

        var numberValue: Double? {
            if case let .number(v) = self { return v }
            return nil
        }

        var stringArrayValue: [String]? {
            if case let .stringArray(v) = self { return v }
            return nil
        }

        var numberArrayValue: [Double]? {
            if case let .numberArray(v) = self { return v }
            return nil
        }
    }

    /// Parses an `.ottytheme` file at the given URL.
    public static func parseFile(at url: URL) -> MewtyTheme? {
        guard let raw = try? String(contentsOf: url, encoding: .utf8) else { return nil }
        let stem = url.deletingPathExtension().lastPathComponent
        return parse(raw, fallbackID: stem, sourcePath: url.path)
    }

    /// Parses `theme = "..."` and `theme-dark = "..."` from `~/.config/otty/config.toml`.
    public static func parseConfigPreferences(_ contents: String) -> OttyThemePreferences {
        let sections = parseTOMLSections(contents)
        let root = sections[""] ?? [:]
        return OttyThemePreferences(
            lightThemeName: root["theme"]?.stringValue,
            darkThemeName: root["theme-dark"]?.stringValue
        )
    }

    /// Parses raw `.ottytheme` TOML text into a fully resolved `MewtyTheme`.
    public static func parse(
        _ contents: String,
        fallbackID: String = "custom",
        sourcePath: String? = nil
    ) -> MewtyTheme? {
        let sections = parseTOMLSections(contents)
        guard let terminal = sections["terminal"] else { return nil }

        let meta = sections["meta"] ?? [:]
        let cursorSec = sections["cursor"] ?? [:]
        let token = sections["token"] ?? [:]
        let panel = sections["panel"] ?? [:]
        let windowSec = sections["window"] ?? [:]
        let macSec = sections["mac"] ?? [:]
        let macSidebarSec = sections["mac.sidebar"] ?? [:]
        let sidebar = sections["sidebar"] ?? [:]
        let tabsPanel = sections["tabs-panel"] ?? [:]
        let detailsPanel = sections["details-panel"] ?? [:]
        let tab = sections["tab"] ?? [:]
        let tabActive = sections["tab.active"] ?? [:]
        let tabHover = sections["tab.hover"] ?? [:]
        let container = sections["container"] ?? [:]
        let divider = sections["divider"] ?? [:]

        let name = meta["name"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines)
            .nonEmpty ?? prettifyID(fallbackID)
        let id = slugify(fallbackID.nonEmpty ?? name)
        let author = meta["author"]?.stringValue?.nonEmpty
        let description = meta["description"]?.stringValue?.nonEmpty

        // Parse 16-color ANSI palette
        let rawPalette = (terminal["palette"]?.stringArrayValue ?? [])
            .compactMap { MewtyColor(parsing: $0) }

        // Parse terminal foreground & background (handling `background = "none"` for glass themes)
        let rawBgString = terminal["background"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines)
        let isTransparentBg = rawBgString?.lowercased() == "none" || rawBgString?.lowercased() == "transparent"
        let explicitTermBg = rawBgString.flatMap { MewtyColor(parsing: $0) }
        let explicitTermFg = terminal["foreground"]?.stringValue.flatMap { MewtyColor(parsing: $0) }

        // Determine polarity (`mode = "light" | "dark"`, else luminance of background)
        let modeString = meta["mode"]?.stringValue?.lowercased()
        let isDark: Bool
        if modeString == "dark" {
            isDark = true
        } else if modeString == "light" {
            isDark = false
        } else if let bg = explicitTermBg {
            isDark = bg.relativeLuminance < 0.5
        } else if let fg = explicitTermFg {
            isDark = fg.relativeLuminance >= 0.5
        } else {
            isDark = true
        }

        let fallbackBg = isDark
            ? MewtyColor(r8: 0x20, g8: 0x24, b8: 0x2C)
            : MewtyColor(r8: 0xF8, g8: 0xF8, b8: 0xFA)
        let fallbackFg = isDark
            ? MewtyColor(r8: 0xE5, g8: 0xE9, b8: 0xF0)
            : MewtyColor(r8: 0x1E, g8: 0x22, b8: 0x29)

        let terminalBackground = explicitTermBg ?? (panel["background"]?.stringValue.flatMap(MewtyColor.init(parsing:)) ?? fallbackBg)
        let terminalForeground = explicitTermFg ?? fallbackFg

        let palette = normalizedPalette(rawPalette, background: terminalBackground, foreground: terminalForeground, isDark: isDark)

        // Cursor & selection
        let cursorColor = parseColor(terminal["cursor"]) ?? parseColor(cursorSec["color"])
        let cursorTextColor = parseColor(terminal["cursor-text"]) ?? parseColor(cursorSec["text"])
        let selectionBackground = parseColor(terminal["selection-background"])
        let selectionForeground = parseColor(terminal["selection-foreground"])

        // Window material & background (`[mac]` overrides `[window]` on macOS)
        let windowMaterial: MewtyMaterial
        if let macMatRaw = macSec["material"]?.stringValue {
            windowMaterial = MewtyMaterial(parsing: macMatRaw)
        } else {
            windowMaterial = MewtyMaterial(parsing: windowSec["material"]?.stringValue)
        }

        let windowBackground: MewtyColor =
            parseColor(macSec["color"])
                ?? parseColor(windowSec["background"])
                ?? terminalBackground

        // Semantic tokens
        let tokenForeground =
            parseColor(token["foreground"])
                ?? parseColor(token["primary"])
                ?? terminalForeground

        let tokenSecondary =
            parseColor(token["secondary"])
                ?? tokenForeground.blended(withFraction: isDark ? 0.36 : 0.44, of: terminalBackground)

        let tokenTertiary =
            parseColor(token["tertiary"])
                ?? tokenForeground.blended(withFraction: isDark ? 0.58 : 0.64, of: terminalBackground)

        let tokenAccent =
            parseColor(token["accent"])
                ?? palette[4]

        let tokenSuccess =
            parseColor(token["success"])
                ?? palette[2]

        let tokenWarning =
            parseColor(token["warning"])
                ?? palette[3]

        let tokenDanger =
            parseColor(token["danger"])
                ?? palette[1]

        // Panel surfaces (for Theme Picker, popovers, etc.)
        let defaultSidebarBg: MewtyColor = {
            if isDark {
                if terminalBackground.relativeLuminance < 0.04 {
                    return terminalBackground.blended(withFraction: 0.04, of: .white)
                }
                return terminalBackground.blended(withFraction: 0.14, of: .black)
            } else {
                return terminalBackground.blended(withFraction: 0.035, of: .black)
            }
        }()

        let panelBackground = parseColor(panel["background"]) ?? defaultSidebarBg
        let panelSurface = parseColor(panel["surface"]) ?? (
            isDark
                ? panelBackground.blended(withFraction: 0.07, of: .white)
                : MewtyColor.white
        )
        let defaultBorder = (isDark ? MewtyColor.white : MewtyColor.black).withAlpha(isDark ? 0.09 : 0.10)
        let panelBorder = parseColor(panel["border"]) ?? defaultBorder

        // Sidebar & Details panel material + background
        let sidebarMaterial: MewtyMaterial = {
            if let v = macSidebarSec["material"]?.stringValue { return MewtyMaterial(parsing: v) }
            if let v = tabsPanel["material"]?.stringValue { return MewtyMaterial(parsing: v) }
            if let v = sidebar["material"]?.stringValue { return MewtyMaterial(parsing: v) }
            return .none
        }()

        let resolvedSidebarBg: MewtyColor = {
            if let c = parseColor(macSidebarSec["color"]) { return c }
            if let c = resolveSurfaceColor(tabsPanel["background"], panelSurface: panelSurface, panelBg: panelBackground) { return c }
            if let raw = sidebar["background"]?.stringValue?.lowercased(), raw == "none" {
                return .clear
            }
            if let c = resolveSurfaceColor(sidebar["background"], panelSurface: panelSurface, panelBg: panelBackground) { return c }
            if windowMaterial.isTranslucent {
                return .clear
            }
            if sidebarMaterial.isTranslucent {
                return isDark ? terminalBackground.withAlpha(0.28) : MewtyColor.white.withAlpha(0.20)
            }
            return parseColor(panel["background"]) ?? defaultSidebarBg
        }()

        let detailsMaterial: MewtyMaterial = {
            if let v = detailsPanel["material"]?.stringValue { return MewtyMaterial(parsing: v) }
            return sidebarMaterial
        }()

        let resolvedDetailsBg: MewtyColor = {
            if let raw = detailsPanel["background"]?.stringValue?.lowercased(), raw == "none" {
                return .clear
            }
            if let c = resolveSurfaceColor(detailsPanel["background"], panelSurface: panelSurface, panelBg: panelBackground) {
                return c
            }
            return resolvedSidebarBg
        }()

        // Dividers (respect explicit `border-right = "none"`!)
        let dividerColorFallback = parseColor(divider["color"]) ?? panelBorder
        let sidebarBorderSpec = parseBorder(tabsPanel["border-right"] ?? sidebar["border-right"])
        let sidebarDividerColor: MewtyColor? = switch sidebarBorderSpec {
        case .hidden: nil
        case .auto, .unspecified: dividerColorFallback
        case let .color(c, _): c
        }

        let detailsBorderSpec = parseBorder(detailsPanel["border-left"] ?? detailsPanel["border-right"])
        let detailsDividerColor: MewtyColor? = switch detailsBorderSpec {
        case .hidden: nil
        case .auto: dividerColorFallback
        case .unspecified: sidebarDividerColor
        case let .color(c, _): c
        }

        // Tab styling
        let tabForeground = parseColor(tab["foreground"]) ?? tokenSecondary
        let tabActiveBackground =
            parseColor(tabActive["background"])
                ?? parseColor(token["active-bg"])
                ?? (isDark ? MewtyColor.white.withAlpha(0.11) : MewtyColor.black.withAlpha(0.08))
        let tabActiveForeground = parseColor(tabActive["foreground"]) ?? tokenForeground
        let tabHoverBackground =
            parseColor(tabHover["background"])
                ?? parseColor(token["hover-bg"])
                ?? (isDark ? MewtyColor.white.withAlpha(0.055) : MewtyColor.black.withAlpha(0.045))

        let tabActiveBorder: MewtyColor? = switch parseBorder(tabActive["border"]) {
        case let .color(c, _): c
        case .auto: panelBorder
        case .hidden, .unspecified: nil
        }

        let rawRadius = tab["radius"]?.numberValue ?? token["radius"]?.numberValue ?? 6.0
        let tabCornerRadius = CGFloat(min(max(rawRadius, 0), 14))

        let tabIndicator: MewtyTabIndicator = (tab["indicator"]?.stringValue?.lowercased() == "bar") ? .bar : .none
        let tabIndicatorColor = parseColor(tabActive["indicator-color"])
            ?? parseColor(tab["indicator-color"])
            ?? tokenAccent
        let tabIndicatorSize = CGFloat(tab["indicator-size"]?.numberValue ?? 3.0)
        let tabActiveWeight = Int(tabActive["font-weight"]?.numberValue ?? 500)

        // Container card (`Floating Card`, etc.)
        let containerBg = parseColor(container["background"])
        let containerRadius = CGFloat(max(0, container["radius"]?.numberValue ?? 0))
        let containerMargin = parseEdgeInsets(container["margin"])
        let containerBorderSpec = parseBorder(container["border"])
        let (containerBorderColor, containerBorderWidth): (MewtyColor?, CGFloat) = switch containerBorderSpec {
        case let .color(c, w): (c, w)
        case .auto: (panelBorder, 1)
        case .hidden, .unspecified: (nil, 0)
        }
        let containerShadowRaw = container["shadow"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let containerHasShadow = containerShadowRaw != nil && containerShadowRaw != "none" && !(containerShadowRaw?.isEmpty ?? true)

        let containerStyle = MewtyContainerStyle(
            background: containerBg,
            cornerRadius: containerRadius,
            margin: containerMargin,
            borderColor: containerBorderColor,
            borderWidth: containerBorderWidth,
            hasShadow: containerHasShadow
        )

        return MewtyTheme(
            id: id,
            name: name,
            author: author,
            description: description,
            sourcePath: sourcePath,
            isDark: isDark,
            terminalBackground: terminalBackground,
            terminalBackgroundIsTransparent: isTransparentBg,
            terminalForeground: terminalForeground,
            terminalPalette: palette,
            cursorColor: cursorColor,
            cursorTextColor: cursorTextColor,
            selectionBackground: selectionBackground,
            selectionForeground: selectionForeground,
            windowBackground: windowBackground,
            windowMaterial: windowMaterial,
            sidebarBackground: resolvedSidebarBg,
            sidebarMaterial: sidebarMaterial,
            detailsBackground: resolvedDetailsBg,
            detailsMaterial: detailsMaterial,
            sidebarDividerColor: sidebarDividerColor,
            detailsDividerColor: detailsDividerColor,
            foreground: tokenForeground,
            secondary: tokenSecondary,
            tertiary: tokenTertiary,
            accent: tokenAccent,
            success: tokenSuccess,
            warning: tokenWarning,
            danger: tokenDanger,
            panelBackground: panelBackground,
            panelSurface: panelSurface,
            panelBorder: panelBorder,
            tabForeground: tabForeground,
            tabActiveBackground: tabActiveBackground,
            tabActiveForeground: tabActiveForeground,
            tabActiveBorder: tabActiveBorder,
            tabHoverBackground: tabHoverBackground,
            tabCornerRadius: tabCornerRadius,
            tabIndicator: tabIndicator,
            tabIndicatorColor: tabIndicatorColor,
            tabIndicatorSize: tabIndicatorSize,
            tabActiveWeight: tabActiveWeight,
            container: containerStyle
        )
    }

    // MARK: - TOML Subset Lexer / Parser

    private static func parseTOMLSections(_ contents: String) -> [String: [String: TOMLValue]] {
        var result: [String: [String: TOMLValue]] = [:]
        var currentSection = ""

        let lines = contents
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
            .split(separator: "\n", omittingEmptySubsequences: false)
            .map(String.init)

        var index = 0
        while index < lines.count {
            let stripped = stripInlineComment(lines[index]).trimmingCharacters(in: .whitespacesAndNewlines)
            index += 1
            guard !stripped.isEmpty else { continue }

            // Section header `[section.sub]`
            if stripped.hasPrefix("["), stripped.hasSuffix("]"), !stripped.hasPrefix("[[") {
                let name = String(stripped.dropFirst().dropLast())
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                currentSection = name
                if result[currentSection] == nil {
                    result[currentSection] = [:]
                }
                continue
            }

            guard let eqIndex = stripped.firstIndex(of: "=") else { continue }
            let key = stripped[..<eqIndex].trimmingCharacters(in: .whitespacesAndNewlines)
            guard !key.isEmpty else { continue }

            var rawValue = stripped[stripped.index(after: eqIndex)...]
                .trimmingCharacters(in: .whitespacesAndNewlines)

            // Accumulate multi-line arrays `[ ... ]`
            if rawValue.hasPrefix("[") && !hasMatchingCloseBracket(rawValue) {
                var buffer = rawValue
                while index < lines.count {
                    let next = stripInlineComment(lines[index]).trimmingCharacters(in: .whitespacesAndNewlines)
                    index += 1
                    buffer.append(" ")
                    buffer.append(next)
                    if hasMatchingCloseBracket(buffer) {
                        break
                    }
                }
                rawValue = buffer
            }

            if let parsed = parseTOMLValue(rawValue) {
                result[currentSection, default: [:]][key] = parsed
            }
        }

        return result
    }

    private static func stripInlineComment(_ line: String) -> String {
        var inDouble = false
        var inSingle = false
        var escaped = false
        var output = ""
        for ch in line {
            if escaped {
                output.append(ch)
                escaped = false
                continue
            }
            if inDouble && ch == "\\" {
                output.append(ch)
                escaped = true
                continue
            }
            if !inSingle && ch == "\"" {
                inDouble.toggle()
                output.append(ch)
                continue
            }
            if !inDouble && ch == "'" {
                inSingle.toggle()
                output.append(ch)
                continue
            }
            if !inDouble && !inSingle && ch == "#" {
                break
            }
            output.append(ch)
        }
        return output
    }

    private static func hasMatchingCloseBracket(_ text: String) -> Bool {
        var inDouble = false
        var inSingle = false
        var escaped = false
        var depth = 0
        for ch in text {
            if escaped {
                escaped = false
                continue
            }
            if inDouble && ch == "\\" {
                escaped = true
                continue
            }
            if !inSingle && ch == "\"" {
                inDouble.toggle()
                continue
            }
            if !inDouble && ch == "'" {
                inSingle.toggle()
                continue
            }
            if !inDouble && !inSingle {
                if ch == "[" { depth += 1 }
                else if ch == "]" {
                    depth -= 1
                    if depth == 0 { return true }
                }
            }
        }
        return false
    }

    private static func parseTOMLValue(_ raw: String) -> TOMLValue? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        if trimmed.hasPrefix("\""), trimmed.hasSuffix("\""), trimmed.count >= 2 {
            return .string(unescapeDoubleQuoted(String(trimmed.dropFirst().dropLast())))
        }
        if trimmed.hasPrefix("'"), trimmed.hasSuffix("'"), trimmed.count >= 2 {
            return .string(String(trimmed.dropFirst().dropLast()))
        }
        if trimmed == "true" { return .bool(true) }
        if trimmed == "false" { return .bool(false) }
        if let number = Double(trimmed) { return .number(number) }

        if trimmed.hasPrefix("["), trimmed.hasSuffix("]") {
            let inner = String(trimmed.dropFirst().dropLast())
            let items = splitArrayElements(inner)
            var strings: [String] = []
            var numbers: [Double] = []
            for item in items {
                guard let val = parseTOMLValue(item) else { continue }
                switch val {
                case let .string(s): strings.append(s)
                case let .number(n): numbers.append(n)
                default: break
                }
            }
            if !strings.isEmpty { return .stringArray(strings) }
            if !numbers.isEmpty { return .numberArray(numbers) }
            return .stringArray([])
        }

        return nil
    }

    private static func splitArrayElements(_ inner: String) -> [String] {
        var parts: [String] = []
        var current = ""
        var inDouble = false
        var inSingle = false
        var escaped = false

        for ch in inner {
            if escaped {
                current.append(ch)
                escaped = false
                continue
            }
            if inDouble && ch == "\\" {
                current.append(ch)
                escaped = true
                continue
            }
            if !inSingle && ch == "\"" {
                inDouble.toggle()
                current.append(ch)
                continue
            }
            if !inDouble && ch == "'" {
                inSingle.toggle()
                current.append(ch)
                continue
            }
            if !inDouble && !inSingle && ch == "," {
                let item = current.trimmingCharacters(in: .whitespacesAndNewlines)
                if !item.isEmpty { parts.append(item) }
                current = ""
                continue
            }
            current.append(ch)
        }
        let tail = current.trimmingCharacters(in: .whitespacesAndNewlines)
        if !tail.isEmpty { parts.append(tail) }
        return parts
    }

    private static func unescapeDoubleQuoted(_ s: String) -> String {
        s.replacingOccurrences(of: "\\\"", with: "\"")
            .replacingOccurrences(of: "\\\\", with: "\\")
    }

    // MARK: - Field Helpers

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
        guard let raw = value?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else {
            return .unspecified
        }
        let lower = raw.lowercased()
        if lower == "none" || lower == "0" {
            return .hidden
        }
        if let direct = MewtyColor(parsing: raw) {
            return .color(direct, 1)
        }
        // Parse CSS shorthand like `1px solid #E0DFD5` or `1px solid rgba(255,255,255,0.06)` or `1px solid auto`
        var width: CGFloat = 1
        if let firstToken = raw.split(separator: " ").first {
            let cleaned = firstToken.replacingOccurrences(of: "px", with: "")
            if let parsedWidth = Double(cleaned), parsedWidth >= 0 {
                width = CGFloat(parsedWidth)
            }
        }
        if width == 0 { return .hidden }
        if lower.hasSuffix("auto") { return .auto }

        if let rgbaRange = raw.range(of: "rgba(", options: .caseInsensitive)
            ?? raw.range(of: "rgb(", options: .caseInsensitive)
        {
            let slice = String(raw[rgbaRange.lowerBound...])
            if let c = MewtyColor(parsing: slice) {
                return .color(c, width)
            }
        }
        if let hashIndex = raw.firstIndex(of: "#") {
            let token = String(raw[hashIndex...]).split(whereSeparator: \.isWhitespace).first.map(String.init) ?? ""
            if let c = MewtyColor(parsing: token) {
                return .color(c, width)
            }
        }
        return .auto
    }

    private static func parseEdgeInsets(_ value: TOMLValue?) -> MewtyEdgeInsets {
        guard let value else { return .zero }
        if let single = value.numberValue {
            let v = CGFloat(max(0, single))
            return MewtyEdgeInsets(top: v, right: v, bottom: v, left: v)
        }
        if let arr = value.numberArrayValue {
            switch arr.count {
            case 1:
                let v = CGFloat(max(0, arr[0]))
                return MewtyEdgeInsets(top: v, right: v, bottom: v, left: v)
            case 2:
                let v = CGFloat(max(0, arr[0]))
                let h = CGFloat(max(0, arr[1]))
                return MewtyEdgeInsets(top: v, right: h, bottom: v, left: h)
            case 4:
                return MewtyEdgeInsets(
                    top: CGFloat(max(0, arr[0])),
                    right: CGFloat(max(0, arr[1])),
                    bottom: CGFloat(max(0, arr[2])),
                    left: CGFloat(max(0, arr[3]))
                )
            default:
                return .zero
            }
        }
        return .zero
    }

    private static func normalizedPalette(
        _ parsed: [MewtyColor],
        background: MewtyColor,
        foreground: MewtyColor,
        isDark: Bool
    ) -> [MewtyColor] {
        let fallbackHexes = isDark
            ? [
                "#1e2127", "#e06c75", "#98c379", "#d19a66",
                "#61afef", "#c678dd", "#56b6c2", "#abb2bf",
                "#5c6370", "#e06c75", "#98c379", "#d19a66",
                "#61afef", "#c678dd", "#56b6c2", "#ffffff",
            ]
            : [
                "#1a1a1a", "#a33a3a", "#2b5a38", "#a85a20",
                "#4a7a8a", "#4a3a6a", "#3a7a6a", "#474646",
                "#8c8a80", "#c36a6a", "#6b9a78", "#c88a50",
                "#7a9aaa", "#8a7a9a", "#6abaaa", "#2f2e2e",
            ]
        var result = Array(parsed.prefix(16))
        while result.count < 16 {
            let idx = result.count
            let fallback = MewtyColor(parsing: fallbackHexes[idx]) ?? (idx == 0 ? background : foreground)
            result.append(fallback)
        }
        return result
    }

    private static func slugify(_ text: String) -> String {
        let allowed = text.lowercased().map { ch -> Character in
            ch.isLetter || ch.isNumber ? ch : "-"
        }
        return String(allowed)
            .split(separator: "-", omittingEmptySubsequences: true)
            .joined(separator: "-")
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
