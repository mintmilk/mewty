import Foundation

/// Shared zero-regex text sanitization and box-drawing utilities.
public enum StringSanitizers {
    /// Box-drawing, border, and space characters commonly emitted by terminal TUI chrome.
    public static let boxDrawingAndWhitespace = CharacterSet(
        charactersIn: "─━═┄┈┌┐└┘├┤┬┴┼╭╮╰╯│┃▏▕▎▍▌▋▊▉█ \t"
    )

    /// Collapses arbitrary whitespace and control sequences into a clean single-line name,
    /// returning `nil` if empty (shared by tab titles and UI labels).
    public static func sanitizedSingleLineName(_ raw: String?, maxLength: Int = 120) -> String? {
        guard let raw else { return nil }
        let collapsed = collapseWhitespace(raw, maxLength: maxLength)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return collapsed.isEmpty ? nil : collapsed
    }

    /// Strips ANSI CSI/OSC/DCS/APC/charset escape sequences and stray C0/C1 control characters
    /// while preserving newlines and tabs so terminal-scraped text never renders garbled glyphs.
    public static func stripTerminalControlSequences(_ raw: String) -> String {
        guard raw.unicodeScalars.contains(where: { $0.value < 0x20 || $0.value == 0x7F || ($0.value >= 0x80 && $0.value <= 0x9F) }) else {
            return raw
        }

        let scalars = Array(raw.unicodeScalars)
        var out = String.UnicodeScalarView()
        out.reserveCapacity(scalars.count)
        var i = 0
        while i < scalars.count {
            let v = scalars[i].value
            if v == 0x9B { // 8-bit C1 CSI
                i += 1
                while i < scalars.count {
                    let c = scalars[i].value
                    i += 1
                    if c >= 0x40 && c <= 0x7E { break }
                }
                continue
            }
            if v == 0x1B { // ESC
                if i + 1 < scalars.count {
                    let next = scalars[i + 1].value
                    if next == 0x5B { // CSI: ESC [ ... final byte 0x40..0x7E
                        i += 2
                        while i < scalars.count {
                            let c = scalars[i].value
                            i += 1
                            if c >= 0x40 && c <= 0x7E { break }
                        }
                        continue
                    } else if next == 0x5D || next == 0x50 || next == 0x5F || next == 0x58 || next == 0x5E {
                        // OSC (]), DCS (P), APC (_), SOS (X), PM (^) ... terminated by BEL or ST (ESC \)
                        i += 2
                        while i < scalars.count {
                            let c = scalars[i].value
                            if c == 0x07 && next == 0x5D {
                                i += 1
                                break
                            }
                            if c == 0x9C { // 8-bit ST
                                i += 1
                                break
                            }
                            if c == 0x1B && i + 1 < scalars.count && scalars[i + 1].value == 0x5C {
                                i += 2
                                break
                            }
                            i += 1
                        }
                        continue
                    } else if next >= 0x20 && next <= 0x2F {
                        // nF escape sequence (e.g. charset designation `ESC ( B`): intermediates 0x20..0x2F + final 0x30..0x7E
                        i += 2
                        while i < scalars.count && scalars[i].value >= 0x20 && scalars[i].value <= 0x2F {
                            i += 1
                        }
                        if i < scalars.count {
                            i += 1
                        }
                        continue
                    } else {
                        i += 2
                        continue
                    }
                }
                i += 1
                continue
            }

            if v == 0x09 || v == 0x0A || v == 0x0D || (v >= 0x20 && v != 0x7F && !(v >= 0x80 && v <= 0x9F)) {
                out.append(scalars[i])
            }
            i += 1
        }
        return String(out)
    }

    /// Collapses arbitrary whitespace runs into single ASCII spaces without compiling an
    /// `NSRegularExpression`, then truncates safely to `maxLength` characters with `"…"`.
    public static func collapseWhitespace(_ raw: String, maxLength: Int) -> String {
        guard maxLength > 0 else { return "" }
        let sanitized = stripTerminalControlSequences(raw)
        let collapsed = sanitized.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        guard collapsed.count > maxLength else { return collapsed }
        if maxLength == 1 { return "…" }
        return String(collapsed.prefix(maxLength - 1)) + "…"
    }

    /// Safely extracts the inner text of `<tag>...</tag>` if present.
    public static func extractXMLTag(_ tag: String, from text: String) -> String? {
        let open = "<\(tag)>"
        let close = "</\(tag)>"
        guard let start = text.range(of: open)?.upperBound,
              let end = text.range(of: close, range: start ..< text.endIndex)?.lowerBound
        else { return nil }
        let value = String(text[start ..< end]).trimmingCharacters(in: .whitespacesAndNewlines)
        return value.isEmpty ? nil : value
    }

    /// Decodes a NUL-terminated UTF-8 string safely from a fixed-size C buffer without
    /// scanning past `raw.count`.
    public static func decodeFixedCString(from raw: UnsafeRawBufferPointer) -> String? {
        guard !raw.isEmpty else { return nil }
        let length = raw.firstIndex(of: 0) ?? raw.count
        guard length > 0 else { return nil }
        let slice = UnsafeRawBufferPointer(rebasing: raw[0 ..< length])
        return String(decoding: slice, as: UTF8.self)
    }

    /// Computes a deterministic 64-bit FNV-1a hex digest across one or more UTF-8 segments
    /// separated by `0xFF` domain bytes (single segment when `parts.count == 1`).
    public static func fnv1a64Hex(_ parts: [String]) -> String {
        var hash: UInt64 = 0xcbf2_9ce4_8422_2325
        let prime: UInt64 = 0x0000_0100_0000_01b3
        let separate = parts.count > 1
        for part in parts {
            for byte in part.utf8 {
                hash ^= UInt64(byte)
                hash &*= prime
            }
            if separate {
                hash ^= 0xFF
                hash &*= prime
            }
        }
        return String(format: "%016llx", hash)
    }

    private static let asciiNegationWords: [String] = [
        "no longer",
        "not yet",
        "without",
        "cannot",
        "can't",
        "don't",
        "doesn't",
        "isn't",
        "aren't",
        "won't",
        "never",
        "not",
        "no",
    ]

    private static let cjkNegationPrefixes: [String] = [
        "不需要",
        "无需",
        "不用",
        "不再",
        "未",
        "还没",
        "没有",
    ]

    /// Matches a lowercased word or multi-word phrase inside `lowercasedText` with strict
    /// word-boundary enforcement for ASCII edges (preventing e.g. `"unblocked"` from matching
    /// `"blocked"` or `"api"` from matching `"pi"`).
    ///
    /// When `rejectNegated` is `true`, ignores occurrences immediately preceded by a negation
    /// cue. Set `treatWithoutAsNegation = false` for approval/confirmation phrases where
    /// `"cannot proceed without approval"` expresses a blocking requirement rather than absence.
    public static func containsPhrase(
        _ phrase: String,
        inLowercased lowercasedText: String,
        rejectNegated: Bool = false,
        treatWithoutAsNegation: Bool = true
    ) -> Bool {
        guard !phrase.isEmpty else { return false }

        let startsWithASCIIWordChar = phrase.first.map(isASCIIWordChar) ?? false
        let endsWithASCIIWordChar = phrase.last.map(isASCIIWordChar) ?? false
        let isASCIIPhrase = phrase.unicodeScalars.allSatisfy(\.isASCII)

        var searchStart = lowercasedText.startIndex
        while let range = lowercasedText.range(of: phrase, range: searchStart ..< lowercasedText.endIndex) {
            searchStart = range.upperBound

            if startsWithASCIIWordChar, range.lowerBound > lowercasedText.startIndex {
                let prev = lowercasedText[lowercasedText.index(before: range.lowerBound)]
                if isASCIIWordChar(prev) {
                    continue
                }
            }
            if endsWithASCIIWordChar, range.upperBound < lowercasedText.endIndex {
                let next = lowercasedText[range.upperBound]
                if isASCIIWordChar(next) {
                    continue
                }
            }

            if rejectNegated && isPrecededByNegation(
                in: lowercasedText,
                before: range.lowerBound,
                isASCIIPhrase: isASCIIPhrase,
                treatWithoutAsNegation: treatWithoutAsNegation
            ) {
                continue
            }

            return true
        }
        return false
    }

    private static func isASCIIWordChar(_ ch: Character) -> Bool {
        guard ch.isASCII else { return false }
        return ch.isLetter || ch.isNumber || ch == "_"
    }

    private static func isPrecededByNegation(
        in text: String,
        before startIndex: String.Index,
        isASCIIPhrase: Bool,
        treatWithoutAsNegation: Bool
    ) -> Bool {
        var end = startIndex
        while end > text.startIndex {
            let prevIdx = text.index(before: end)
            if text[prevIdx].isWhitespace {
                end = prevIdx
            } else {
                break
            }
        }
        let trimmed = text[..<end]

        if isASCIIPhrase {
            guard end < startIndex else { return false }
            for neg in asciiNegationWords {
                if !treatWithoutAsNegation && neg == "without" {
                    continue
                }
                guard trimmed.hasSuffix(neg) else { continue }
                let negStart = text.index(end, offsetBy: -neg.count)
                if negStart == text.startIndex {
                    return true
                }
                let beforeNeg = text[text.index(before: negStart)]
                if !isASCIIWordChar(beforeNeg) {
                    return true
                }
            }
            return false
        }

        return cjkNegationPrefixes.contains { trimmed.hasSuffix($0) }
    }
}
