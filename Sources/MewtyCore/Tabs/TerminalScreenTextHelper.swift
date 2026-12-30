import Foundation

/// Pure screen-text utilities for extracting submitted agent TUI prompt lines before Enter
/// and computing locale-independent Unicode/Emoji/CJK terminal display column widths.
public enum TerminalScreenTextHelper {
    /// Direct line-start prompt markers used by coding agent TUIs (Claude `❯`, Pi `>`).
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

    /// Roughly how many columns some text takes up: two for CJK and emoji, one for the rest.
    public static func displayColumnWidth<S: StringProtocol>(of text: S) -> Int {
        var total = 0
        for ch in text {
            total += graphemeDisplayWidth(ch)
        }
        return total
    }

    public static func graphemeDisplayWidth(_ ch: Character) -> Int {
        let isWide = ch.unicodeScalars.contains { scalar in
            scalar.properties.isEmojiPresentation
                || scalar.value == 0xFE0F // Asks for the emoji form of the character before it.
                || wideRanges.contains { $0.contains(scalar.value) }
        }
        return isWide ? 2 : 1
    }

    /// CJK, kana, Hangul, and full-width forms.
    private static let wideRanges: [ClosedRange<UInt32>] = [
        0x2E80 ... 0xA4CF, 0xAC00 ... 0xD7A3, 0xF900 ... 0xFAFF,
        0xFE30 ... 0xFE6F, 0xFF00 ... 0xFF60, 0x20000 ... 0x3FFFD,
    ]

    private static func isLikelyDecoratorOrStatusBar(_ line: String) -> Bool {
        let stripped = line.trimmingCharacters(in: StringSanitizers.boxDrawingAndWhitespace)
        if stripped.isEmpty { return true }
        let lower = line.lowercased()
        return lower.contains("bypass permissions")
            || lower.contains("shift+tab")
            || lower.contains("esc to interrupt")
    }
}
