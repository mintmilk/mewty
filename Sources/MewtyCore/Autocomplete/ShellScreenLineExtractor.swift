import Darwin
import Foundation

/// Extracts active shell input and submitted prompt lines from terminal screen text,
/// with Unicode/Emoji/combining-mark display column width calculation and tiered
/// prompt-boundary detection (Starship, Powerlevel10k, Oh My Zsh, bash/zsh, and AI TUIs).
public enum ShellScreenLineExtractor {
    /// Tier 1: Dedicated prompt glyphs that rarely occur inside command text.
    private static let dedicatedPromptMarkers: [String] = [
        "❯ ", "➜ ", "λ ", "▶ ",
    ]

    /// Tier 2: Secondary Unicode prompt glyphs used when no Tier 1 marker is present.
    private static let secondaryUnicodeMarkers: [String] = [
        "› ", "» ", "→ ",
    ]

    /// Tier 3: Classic POSIX shell prompt endings.
    private static let classicShellMarkers: [String] = [
        "% ", "$ ", "# ",
    ]

    /// Direct line-start prompt markers used by TUI agents (Claude, Codex, Pi) and bare prompts.
    private static let directPromptPrefixes: [String] = [
        "❯ ", "› ", "> ", "» ", "$ ", "% ",
    ]

    /// Extracts the currently typed shell command text from the last non-empty screen line
    /// right after a recognizable shell prompt boundary, while:
    /// - prioritizing dedicated prompt glyphs (`❯`, `➜`, `λ`, `▶`) and selecting the rightmost
    ///   valid prompt boundary so decorated prompts (`~/proj → main ❯ git st`) parse cleanly,
    /// - stripping right-aligned `RPROMPT` only across substantial unquoted whitespace gaps,
    /// - restoring a trailing space (e.g. `git `, `cd `) when Ghostty trims trailing blank cells
    ///   using accurate Emoji/CJK/combining-mark `cursorColumn` display widths, and
    /// - returning `nil` when `cursorColumn` is before the end of the line (mid-line edit).
    public static func extractShellInputLine(
        fromScreenText text: String,
        cursorColumn: Int? = nil
    ) -> String? {
        let normalized = text
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\u{00A0}", with: " ")
        let lines = normalized
            .split(separator: "\n", omittingEmptySubsequences: false)
            .map(String.init)

        guard let lastNonEmpty = lines.last(where: { !$0.trimmingCharacters(in: .whitespaces).isEmpty }) else {
            return nil
        }
        var line = lastNonEmpty.replacingOccurrences(of: "\r", with: "")

        guard let markerRange = findShellPromptMarkerRange(in: line) else {
            return nil
        }

        // Strip right-aligned RPROMPT separated by a substantial unquoted whitespace gap (>= 4 spaces).
        var input = String(line[markerRange.upperBound...])
        if let gapRange = findUnquotedRPromptGap(in: input, minimumSpaces: 4) {
            let afterGap = input[gapRange.upperBound...].trimmingCharacters(in: .whitespaces)
            if !afterGap.isEmpty {
                input = String(input[..<gapRange.lowerBound])
                line = String(line[..<markerRange.upperBound]) + input
            } else {
                let beforeGap = String(input[..<gapRange.lowerBound])
                input = beforeGap.isEmpty ? "" : (beforeGap + " ")
                line = String(line[..<markerRange.upperBound]) + input
            }
        }
        while input.hasSuffix("  ") {
            input.removeLast()
        }

        if let cursorColumn {
            let trimmedLine = trimmingTrailingWhitespace(line)
            let visibleLineColumns = displayColumnWidth(of: trimmedLine)

            // Cursor moved left into existing text (mid-line editing) -> suppress ghost text
            if cursorColumn < visibleLineColumns {
                return nil
            }
            // Ghostty trims trailing blank cells from readScreenText; if cursor sits strictly
            // past the last visible character, the user typed a trailing space (e.g. `git `, `cd `).
            if cursorColumn > visibleLineColumns && (cursorColumn - visibleLineColumns) <= 4 {
                if !input.hasSuffix(" ") {
                    input += " "
                }
            }
        }

        return input.trimmingCharacters(in: .whitespaces).isEmpty ? nil : input
    }

    /// Shared helper for extracting a submitted user prompt line from screen text (for both
    /// shell sessions and AI TUI prompts such as Claude `❯`, Codex `›`, and Pi `>`).
    /// Reusable by `PromptHistoryController` without duplicating prompt-stripping logic.
    public static func extractSubmittedPromptLine(
        fromScreenTail screenTail: String,
        isShellPrompt: Bool,
        maxLinesFromBottom: Int = 8,
        minimumLength: Int = 2
    ) -> String? {
        let lines = screenTail
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\u{00A0}", with: " ")
            .split(whereSeparator: \.isNewline)
            .map { String($0).trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }

        guard !lines.isEmpty else { return nil }

        for line in lines.reversed().prefix(maxLinesFromBottom) {
            if isLikelyDecoratorOrStatusBar(line) {
                continue
            }
            if let extracted = stripPromptPrefix(from: line, allowEmbeddedShellPrompt: isShellPrompt) {
                let cleaned = extracted.trimmingCharacters(in: .whitespacesAndNewlines)
                guard cleaned.count >= minimumLength else { return nil }
                return cleaned
            }
        }
        return nil
    }

    /// Strips a leading TUI prompt prefix (or embedded shell prompt prefix when
    /// `allowEmbeddedShellPrompt` is true) and any trailing unquoted RPROMPT.
    public static func stripPromptPrefix(
        from line: String,
        allowEmbeddedShellPrompt: Bool
    ) -> String? {
        for prefix in directPromptPrefixes where line.hasPrefix(prefix) {
            var body = String(line.dropFirst(prefix.count))
            if allowEmbeddedShellPrompt, let gap = findUnquotedRPromptGap(in: body, minimumSpaces: 4) {
                let afterGap = body[gap.upperBound...].trimmingCharacters(in: .whitespaces)
                if !afterGap.isEmpty {
                    body = String(body[..<gap.lowerBound])
                }
            }
            return body
        }

        guard allowEmbeddedShellPrompt,
              let markerRange = findShellPromptMarkerRange(in: line)
        else { return nil }

        var body = String(line[markerRange.upperBound...])
        if let gap = findUnquotedRPromptGap(in: body, minimumSpaces: 4) {
            let afterGap = body[gap.upperBound...].trimmingCharacters(in: .whitespaces)
            if !afterGap.isEmpty {
                body = String(body[..<gap.lowerBound])
            }
        }
        return body
    }

    /// Computes terminal display column width for `text`, properly accounting for:
    /// - Emoji (`0x1F300...0x1FAFF`, `0x2600...0x27BF` emoji presentations, ZWJ sequences, flags, keycaps) -> width 2
    /// - Combining marks, ZWJ, variation selectors, and format/control scalars -> width 0
    /// - East Asian Wide / Fullwidth CJK characters -> width 2
    /// - POSIX `wcwidth` fallback for remaining scalars.
    public static func displayColumnWidth<S: StringProtocol>(of text: S) -> Int {
        var total = 0
        for ch in text {
            total += graphemeDisplayWidth(ch)
        }
        return total
    }

    // MARK: - Prompt Boundary Detection

    private static func findShellPromptMarkerRange(in line: String) -> Range<String.Index>? {
        // Tier 1: Dedicated prompt glyphs (`❯ `, `➜ `, `λ `, `▶ `), rightmost outside quotes.
        if let range = findRightmostMarker(
            in: line,
            markers: dedicatedPromptMarkers,
            requireLeadingBoundary: true
        ) {
            return range
        }

        // Tier 2: Secondary Unicode prompt glyphs (`› `, `» `, `→ `), rightmost outside quotes.
        if let range = findRightmostMarker(
            in: line,
            markers: secondaryUnicodeMarkers,
            requireLeadingBoundary: true
        ) {
            return range
        }

        // Tier 3: Classic POSIX shell markers (`% `, `$ `, `# `), leftmost valid outside quotes
        // so command arguments like `echo 50% done` or `echo a # comment` never hijack the prompt.
        if let range = findLeftmostClassicShellMarker(in: line) {
            return range
        }

        // Tier 4: Bare continuation / simple prompt `> ` strictly at line start.
        if line.hasPrefix("> ") {
            return line.startIndex ..< line.index(line.startIndex, offsetBy: 2)
        }

        return nil
    }

    private static func findRightmostMarker(
        in line: String,
        markers: [String],
        requireLeadingBoundary: Bool
    ) -> Range<String.Index>? {
        var best: Range<String.Index>?
        for marker in markers {
            var searchEnd = line.endIndex
            while let range = line.range(of: marker, options: .backwards, range: line.startIndex ..< searchEnd) {
                searchEnd = range.lowerBound
                if requireLeadingBoundary && !hasValidLeadingPromptBoundary(in: line, at: range.lowerBound) {
                    continue
                }
                if isInsideQuotes(in: line, at: range.lowerBound) {
                    continue
                }
                if best == nil || range.lowerBound > best!.lowerBound {
                    best = range
                }
                break
            }
        }
        return best
    }

    private static func findLeftmostClassicShellMarker(in line: String) -> Range<String.Index>? {
        var best: Range<String.Index>?
        for marker in classicShellMarkers {
            var searchStart = line.startIndex
            while let range = line.range(of: marker, range: searchStart ..< line.endIndex) {
                searchStart = range.upperBound

                // `% ` and `# ` must sit at line start or after whitespace (avoid `100% ` or `foo# `).
                // `$ ` also permits classic bash PS1 endings such as `user@host:~/dev$ `.
                if marker == "$ " {
                    if range.lowerBound > line.startIndex {
                        let prev = line[line.index(before: range.lowerBound)]
                        let validBashPrev = prev.isWhitespace || prev == "~" || prev == "/"
                            || prev == ")" || prev == "]" || prev == ":" || prev.isLetter || prev.isNumber
                        if !validBashPrev { continue }
                    }
                } else if !hasValidLeadingPromptBoundary(in: line, at: range.lowerBound) {
                    continue
                }

                if isInsideQuotes(in: line, at: range.lowerBound) {
                    continue
                }

                if best == nil || range.lowerBound < best!.lowerBound {
                    best = range
                }
                break
            }
        }
        return best
    }

    private static func hasValidLeadingPromptBoundary(in line: String, at index: String.Index) -> Bool {
        guard index > line.startIndex else { return true }
        let prev = line[line.index(before: index)]
        return prev.isWhitespace
    }

    /// Checks whether `targetIndex` lies inside an open single- or double-quoted span.
    /// Single quotes only open at token boundaries so apostrophes in hostnames (`user's-mac`)
    /// do not corrupt quote parity.
    private static func isInsideQuotes(in line: String, at targetIndex: String.Index) -> Bool {
        var inSingle = false
        var inDouble = false
        var escaped = false
        var prevChar: Character?

        var idx = line.startIndex
        while idx < targetIndex {
            let ch = line[idx]
            if escaped {
                escaped = false
            } else if ch == "\\" && !inSingle {
                escaped = true
            } else if ch == "'" && !inDouble {
                if inSingle {
                    inSingle = false
                } else if prevChar == nil || prevChar!.isWhitespace || prevChar == "=" || prevChar == "(" || prevChar == ":" {
                    inSingle = true
                }
            } else if ch == "\"" && !inSingle {
                inDouble.toggle()
            }
            prevChar = ch
            idx = line.index(after: idx)
        }
        return inSingle || inDouble
    }

    /// Finds the first run of at least `minimumSpaces` consecutive ASCII space characters
    /// outside single/double quotes (used to strip right-aligned `RPROMPT` without truncating
    /// quoted string literals containing spaces).
    private static func findUnquotedRPromptGap(
        in text: String,
        minimumSpaces: Int
    ) -> Range<String.Index>? {
        var inSingle = false
        var inDouble = false
        var escaped = false
        var runStart: String.Index?
        var runLength = 0

        var idx = text.startIndex
        while idx < text.endIndex {
            let ch = text[idx]
            if escaped {
                escaped = false
                runStart = nil
                runLength = 0
                idx = text.index(after: idx)
                continue
            }
            if ch == "\\" && !inSingle {
                escaped = true
                runStart = nil
                runLength = 0
                idx = text.index(after: idx)
                continue
            }
            if ch == "'" && !inDouble {
                inSingle.toggle()
                runStart = nil
                runLength = 0
                idx = text.index(after: idx)
                continue
            }
            if ch == "\"" && !inSingle {
                inDouble.toggle()
                runStart = nil
                runLength = 0
                idx = text.index(after: idx)
                continue
            }

            if !inSingle && !inDouble && ch == " " {
                if runStart == nil {
                    runStart = idx
                    runLength = 1
                } else {
                    runLength += 1
                }
                if runLength >= minimumSpaces, let start = runStart {
                    var end = text.index(after: idx)
                    while end < text.endIndex, text[end] == " " {
                        end = text.index(after: end)
                    }
                    return start ..< end
                }
            } else {
                runStart = nil
                runLength = 0
            }

            idx = text.index(after: idx)
        }
        return nil
    }

    private static func trimmingTrailingWhitespace(_ s: String) -> Substring {
        var end = s.endIndex
        while end > s.startIndex {
            let prev = s.index(before: end)
            if s[prev].isWhitespace {
                end = prev
            } else {
                break
            }
        }
        return s[..<end]
    }

    private static func isLikelyDecoratorOrStatusBar(_ line: String) -> Bool {
        let stripped = line.trimmingCharacters(in: StringSanitizers.boxDrawingAndWhitespace)
        if stripped.isEmpty { return true }
        let lower = line.lowercased()
        if lower.contains("bypass permissions") || lower.contains("shift+tab") || lower.contains("esc to interrupt") {
            return true
        }
        return false
    }

    // MARK: - Terminal Cell Display Width

    private static func graphemeDisplayWidth(_ ch: Character) -> Int {
        let scalars = ch.unicodeScalars
        guard let first = scalars.first else { return 0 }

        // Fast path for single printable ASCII scalar.
        if scalars.count == 1 {
            let v = first.value
            if v >= 0x20 && v < 0x7F {
                return 1
            }
            return scalarDisplayWidth(first)
        }

        // Multi-scalar extended grapheme cluster checks:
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

        // Regional Indicator flag pairs (e.g. `🇺🇸`), keycaps (`1️⃣`), ZWJ emoji (`👩‍💻`),
        // and VS16 emoji-presentation clusters (`☀️`, `⚙️`) occupy 2 terminal cells.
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

        // Otherwise sum individual scalar widths (combining marks, skin tones, and variation
        // selectors contribute 0), capped at 2 for a single grapheme cluster.
        var width = 0
        for scalar in scalars {
            width += scalarDisplayWidth(scalar)
        }
        return min(2, width)
    }

    private static func scalarDisplayWidth(_ scalar: Unicode.Scalar) -> Int {
        let v = scalar.value

        // Zero-width: control characters, combining marks, variation selectors, ZWJ/ZWNJ,
        // soft hyphen, BOM, skin-tone modifiers, Hangul Jamo medial/trailing vowels.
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

        // Wide (2 cells): default-emoji-presentation characters and East Asian Wide / Fullwidth.
        if scalar.properties.isEmojiPresentation || isWideEmojiBlock(v) || isEastAsianWide(v) {
            return 2
        }

        // Supplemental POSIX `wcwidth` check (safe under both C and UTF-8 locales because
        // `-1` falls through cleanly to default width 1).
        let w = Darwin.wcwidth(Int32(v))
        if w == 2 { return 2 }
        if w == 0 { return 0 }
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
            || (0x3040 ... 0xA4CF).contains(v)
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
            || (0x20000 ... 0x3FFFF).contains(v)
    }
}
