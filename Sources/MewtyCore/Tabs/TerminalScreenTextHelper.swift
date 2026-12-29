import Foundation

/// Pure screen-text utilities for extracting submitted agent TUI prompt lines before Enter
/// and computing locale-independent Unicode/Emoji/CJK terminal display column widths.
public enum TerminalScreenTextHelper {
    /// Direct line-start prompt markers used by coding agent TUIs (Claude `❯`, Codex `›`, Pi `>`).
    private static let directPromptPrefixes: [String] = [
        "❯ ", "› ", "> ", "» ",
    ]

    /// Embedded prompt markers used by rich shell prompts (e.g. Starship / Powerlevel10k: `~/proj ❯ cmd`).
    private static let embeddedPromptMarkers: [String] = [
        " ❯ ", " › ", " » ",
    ]

    /// Box-drawing vertical borders trimmed when inspecting boxed TUI prompt inputs (`│ ❯ text │`).
    private static let boxBorderTrimSet = CharacterSet(charactersIn: "│┃▏▕ \t")

    /// Extracts a submitted user prompt line from an active coding agent TUI's screen tail.
    public static func extractSubmittedPromptLine(
        fromScreenTail screenTail: String,
        maxLinesFromBottom: Int = 8,
        minimumDisplayColumns: Int = 2
    ) -> String? {
        let lines = screenTail
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\u{00A0}", with: " ")
            .split(whereSeparator: \.isNewline)
            .map { String($0).trimmingCharacters(in: boxBorderTrimSet) }
            .filter { !$0.isEmpty }

        guard !lines.isEmpty else { return nil }

        for line in lines.reversed().prefix(maxLinesFromBottom) {
            if isLikelyDecoratorOrStatusBar(line) {
                continue
            }
            if let extracted = stripPromptPrefix(from: line) {
                let cleaned = extracted.trimmingCharacters(in: .whitespacesAndNewlines)
                // Display column width >= 2 allows valid 1-char CJK prompts (e.g. "好", "做")
                // while still rejecting stray 1-char ASCII noise (e.g. "y" / "n").
                guard displayColumnWidth(of: cleaned) >= minimumDisplayColumns else { return nil }
                return cleaned
            }
        }
        return nil
    }

    /// Strips a leading TUI prompt marker (`❯ `, `› `, `> `, `» `) or embedded shell prompt
    /// marker (`~/proj ❯ cmd`) from `line`.
    public static func stripPromptPrefix(from line: String) -> String? {
        for prefix in directPromptPrefixes where line.hasPrefix(prefix) {
            return String(line.dropFirst(prefix.count))
        }
        var bestUpperBound: String.Index?
        for marker in embeddedPromptMarkers {
            if let range = line.range(of: marker, options: .backwards) {
                if bestUpperBound == nil || range.upperBound > bestUpperBound! {
                    bestUpperBound = range.upperBound
                }
            }
        }
        if let upper = bestUpperBound {
            return String(line[upper...])
        }
        return nil
    }

    /// Locale-independent terminal display column width for `text`, properly accounting for:
    /// - Emoji (`0x1F300...0x1FAFF`, ZWJ sequences, flags, keycaps) -> width 2
    /// - Combining marks, ZWJ, variation selectors, and format/control scalars -> width 0
    /// - East Asian Wide / Fullwidth CJK characters -> width 2
    public static func displayColumnWidth<S: StringProtocol>(of text: S) -> Int {
        var total = 0
        for ch in text {
            total += graphemeDisplayWidth(ch)
        }
        return total
    }

    public static func graphemeDisplayWidth(_ ch: Character) -> Int {
        let scalars = ch.unicodeScalars
        guard let first = scalars.first else { return 0 }

        if scalars.count == 1 {
            let v = first.value
            if v >= 0x20 && v < 0x7F {
                return 1
            }
            return scalarDisplayWidth(first)
        }

        var hasVS15 = false
        var hasVS16 = false
        var hasZWJ = false
        var hasKeycap = false
        var hasEmoji = false
        var regionalIndicatorCount = 0

        for scalar in scalars {
            let v = scalar.value
            if v == 0xFE0E { hasVS15 = true }
            else if v == 0xFE0F { hasVS16 = true }
            else if v == 0x200D { hasZWJ = true }
            else if v == 0x20E3 { hasKeycap = true }
            if (0x1F1E6 ... 0x1F1FF).contains(v) {
                regionalIndicatorCount += 1
            }
            if scalar.properties.isEmoji {
                hasEmoji = true
            }
        }

        if regionalIndicatorCount >= 2 || hasKeycap {
            return 2
        }
        if hasZWJ && hasEmoji {
            return 2
        }
        if hasVS16 && hasEmoji {
            return 2
        }
        if hasVS15 {
            return isEastAsianWide(first.value) ? 2 : 1
        }

        var width = 0
        for scalar in scalars {
            width += scalarDisplayWidth(scalar)
        }
        return min(2, width)
    }

    private static func isLikelyDecoratorOrStatusBar(_ line: String) -> Bool {
        let stripped = line.trimmingCharacters(in: StringSanitizers.boxDrawingAndWhitespace)
        if stripped.isEmpty { return true }
        let lower = line.lowercased()
        return lower.contains("bypass permissions")
            || lower.contains("shift+tab")
            || lower.contains("esc to interrupt")
    }

    private static func scalarDisplayWidth(_ scalar: Unicode.Scalar) -> Int {
        let v = scalar.value

        if v < 0x20 || (0x7F ... 0x9F).contains(v) || v == 0x00AD {
            return 0
        }
        if (0x0300 ... 0x036F).contains(v)
            || (0x1AB0 ... 0x1AFF).contains(v)
            || (0x1DC0 ... 0x1DFF).contains(v)
            || (0x20D0 ... 0x20FF).contains(v)
            || (0xFE00 ... 0xFE0F).contains(v)
            || (0xFE20 ... 0xFE2F).contains(v)
            || (0x200B ... 0x200F).contains(v)
            || (0x202A ... 0x202E).contains(v)
            || (0x2060 ... 0x206F).contains(v)
            || v == 0xFEFF
            || (0x1160 ... 0x11FF).contains(v)
            || (0xD7B0 ... 0xD7FF).contains(v)
            || (0x1F3FB ... 0x1F3FF).contains(v)
            || (0xE0100 ... 0xE01EF).contains(v)
        {
            return 0
        }

        switch scalar.properties.generalCategory {
        case .nonspacingMark, .enclosingMark, .format, .control:
            return 0
        default:
            break
        }

        if scalar.properties.isEmojiPresentation || isWideEmojiBlock(v) || isEastAsianWide(v) {
            return 2
        }

        return 1
    }

    private static func isWideEmojiBlock(_ v: UInt32) -> Bool {
        (0x1F300 ... 0x1F64F).contains(v)
            || (0x1F680 ... 0x1F6FF).contains(v)
            || (0x1F7E0 ... 0x1F7EB).contains(v)
            || (0x1F900 ... 0x1F9FF).contains(v)
            || (0x1FA00 ... 0x1FAFF).contains(v)
            || (0x1F1E6 ... 0x1F1FF).contains(v)
    }

    private static func isEastAsianWide(_ v: UInt32) -> Bool {
        (0x1100 ... 0x115F).contains(v)
            || v == 0x2329 || v == 0x232A
            || (0x2E80 ... 0x303E).contains(v)
            || (0x3040 ... 0x4DBF).contains(v) // excludes Yijing Hexagram Symbols 0x4DC0...0x4DFF
            || (0x4E00 ... 0xA4CF).contains(v)
            || (0xA960 ... 0xA97C).contains(v)
            || (0xAC00 ... 0xD7A3).contains(v)
            || (0xF900 ... 0xFAFF).contains(v)
            || (0xFE10 ... 0xFE19).contains(v)
            || (0xFE30 ... 0xFE6F).contains(v)
            || (0xFF00 ... 0xFF60).contains(v)
            || (0xFFE0 ... 0xFFE6).contains(v)
            || (0x16FE0 ... 0x16FE4).contains(v)
            || (0x17000 ... 0x187F7).contains(v)
            || (0x18800 ... 0x18CD5).contains(v)
            || (0x18D00 ... 0x18D08).contains(v)
            || (0x1AFF0 ... 0x1B2FB).contains(v)
            || (0x20000 ... 0x2FFFD).contains(v)
            || (0x30000 ... 0x3FFFD).contains(v)
    }
}
