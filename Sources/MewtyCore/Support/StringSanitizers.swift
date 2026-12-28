import Foundation

/// Shared zero-regex text sanitization and box-drawing utilities.
public enum StringSanitizers {
    /// Box-drawing, border, and space characters commonly emitted by terminal TUI chrome.
    public static let boxDrawingAndWhitespace = CharacterSet(
        charactersIn: "─━═┄┈┌┐└┘├┤┬┴┼╭╮╰╯│┃▏▕▎▍▌▋▊▉█ \t"
    )

    /// Strips ANSI CSI/OSC escape sequences and stray C0/C1 control characters while preserving
    /// newlines and tabs so terminal-scraped text never renders garbled glyphs.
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
                    } else if next == 0x5D { // OSC: ESC ] ... BEL or ESC \
                        i += 2
                        while i < scalars.count {
                            let c = scalars[i].value
                            if c == 0x07 {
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
}
