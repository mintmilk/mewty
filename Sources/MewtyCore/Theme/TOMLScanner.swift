import Foundation

/// Value types recognized by Mewty's zero-dependency TOML subset scanner.
enum TOMLValue: Equatable, Sendable {
    case string(String)
    case number(Double)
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

/// Zero-dependency, quote/escape-aware TOML subset scanner used for `.mewtytheme`/`.ottytheme`
/// theme definitions and legacy `config.toml` imports.
enum TOMLScanner {
    private enum QuoteState {
        case none
        case doubleQuoted(escaped: Bool)
        case singleQuoted
    }

    /// Parses TOML text into a dictionary keyed by table name (`""` for the root table).
    /// Array-of-tables headers (`[[...]]`) switch into an isolated non-table scope so their
    /// keys never leak into the root table or preceding `[section]`.
    static func parseSections(_ contents: String) -> [String: [String: TOMLValue]] {
        var result: [String: [String: TOMLValue]] = [:]
        var currentSection: String? = ""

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

            // Array-of-tables header `[[array.table]]` — isolate into ignored scope
            // so keys never leak into the root table or previous `[section]`.
            if stripped.hasPrefix("[["), stripped.hasSuffix("]]"), stripped.count >= 4 {
                currentSection = nil
                continue
            }

            // Standard table header `[section.sub]`
            if stripped.hasPrefix("["), stripped.hasSuffix("]"), stripped.count >= 2 {
                let name = String(stripped.dropFirst().dropLast())
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                if !name.isEmpty {
                    currentSection = name
                    if result[name] == nil {
                        result[name] = [:]
                    }
                } else {
                    currentSection = nil
                }
                continue
            }

            guard let eqIndex = stripped.firstIndex(of: "=") else { continue }
            let key = stripped[..<eqIndex].trimmingCharacters(in: .whitespacesAndNewlines)
            guard !key.isEmpty else { continue }

            var rawValue = stripped[stripped.index(after: eqIndex)...]
                .trimmingCharacters(in: .whitespacesAndNewlines)

            // Always consume multi-line arrays `[ ... ]` even inside ignored `[[...]]` scopes.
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

            if let section = currentSection, let parsed = parseValue(rawValue) {
                result[section, default: [:]][key] = parsed
            }
        }

        return result
    }

    // MARK: - Unified Quote/Escape-Aware Scanner

    private static func scan(
        _ text: String,
        _ visit: (_ ch: Character, _ isUnquoted: Bool, _ stop: inout Bool) -> Void
    ) {
        var state: QuoteState = .none
        var stop = false

        for ch in text {
            switch state {
            case .none:
                if ch == "\"" {
                    state = .doubleQuoted(escaped: false)
                    visit(ch, false, &stop)
                } else if ch == "'" {
                    state = .singleQuoted
                    visit(ch, false, &stop)
                } else {
                    visit(ch, true, &stop)
                }

            case let .doubleQuoted(escaped):
                if escaped {
                    state = .doubleQuoted(escaped: false)
                } else if ch == "\\" {
                    state = .doubleQuoted(escaped: true)
                } else if ch == "\"" {
                    state = .none
                }
                visit(ch, false, &stop)

            case .singleQuoted:
                if ch == "'" {
                    state = .none
                }
                visit(ch, false, &stop)
            }

            if stop { break }
        }
    }

    static func stripInlineComment(_ line: String) -> String {
        var output = ""
        output.reserveCapacity(line.count)
        scan(line) { ch, isUnquoted, stop in
            if isUnquoted && ch == "#" {
                stop = true
                return
            }
            output.append(ch)
        }
        return output
    }

    static func hasMatchingCloseBracket(_ text: String) -> Bool {
        var depth = 0
        var matched = false
        scan(text) { ch, isUnquoted, stop in
            guard isUnquoted else { return }
            if ch == "[" {
                depth += 1
            } else if ch == "]" {
                depth -= 1
                if depth == 0 {
                    matched = true
                    stop = true
                }
            }
        }
        return matched
    }

    static func splitArrayElements(_ inner: String) -> [String] {
        var parts: [String] = []
        var current = ""
        var bracketDepth = 0

        scan(inner) { ch, isUnquoted, _ in
            if isUnquoted {
                if ch == "[" {
                    bracketDepth += 1
                } else if ch == "]" {
                    bracketDepth = max(0, bracketDepth - 1)
                } else if ch == "," && bracketDepth == 0 {
                    let item = current.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !item.isEmpty { parts.append(item) }
                    current = ""
                    return
                }
            }
            current.append(ch)
        }

        let tail = current.trimmingCharacters(in: .whitespacesAndNewlines)
        if !tail.isEmpty { parts.append(tail) }
        return parts
    }

    // MARK: - Value Parsing

    static func parseValue(_ raw: String) -> TOMLValue? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        if trimmed.hasPrefix("\"") {
            guard let decoded = parseDoubleQuotedString(trimmed) else { return nil }
            return .string(decoded)
        }

        if trimmed.hasPrefix("'") {
            guard let decoded = parseSingleQuotedString(trimmed) else { return nil }
            return .string(decoded)
        }

        if trimmed.hasPrefix("["), trimmed.hasSuffix("]") {
            let inner = String(trimmed.dropFirst().dropLast())
            let items = splitArrayElements(inner)
            var strings: [String] = []
            var numbers: [Double] = []
            for item in items {
                guard let val = parseValue(item) else { continue }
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

        if let number = Double(trimmed), number.isFinite {
            return .number(number)
        }

        return nil
    }

    private static func parseDoubleQuotedString(_ trimmed: String) -> String? {
        guard trimmed.count >= 2, trimmed.first == "\"" else { return nil }
        var output = ""
        output.reserveCapacity(trimmed.count - 2)

        var idx = trimmed.index(after: trimmed.startIndex)
        while idx < trimmed.endIndex {
            let ch = trimmed[idx]
            if ch == "\"" {
                // Reject trailing tokens like `"a" "b"` parsed as one string.
                let nextIdx = trimmed.index(after: idx)
                guard nextIdx == trimmed.endIndex else { return nil }
                return output
            }
            if ch == "\\" {
                let escIdx = trimmed.index(after: idx)
                guard escIdx < trimmed.endIndex else { return nil }
                let esc = trimmed[escIdx]
                switch esc {
                case "n":
                    output.append("\n")
                    idx = trimmed.index(after: escIdx)
                case "t":
                    output.append("\t")
                    idx = trimmed.index(after: escIdx)
                case "r":
                    output.append("\r")
                    idx = trimmed.index(after: escIdx)
                case "b":
                    output.append("\u{0008}")
                    idx = trimmed.index(after: escIdx)
                case "f":
                    output.append("\u{000C}")
                    idx = trimmed.index(after: escIdx)
                case "\"":
                    output.append("\"")
                    idx = trimmed.index(after: escIdx)
                case "\\":
                    output.append("\\")
                    idx = trimmed.index(after: escIdx)
                case "u":
                    guard let (scalar, afterHex) = parseUnicodeEscape(in: trimmed, after: escIdx, digitCount: 4) else {
                        return nil
                    }
                    output.append(Character(scalar))
                    idx = afterHex
                case "U":
                    guard let (scalar, afterHex) = parseUnicodeEscape(in: trimmed, after: escIdx, digitCount: 8) else {
                        return nil
                    }
                    output.append(Character(scalar))
                    idx = afterHex
                default:
                    return nil
                }
            } else {
                output.append(ch)
                idx = trimmed.index(after: idx)
            }
        }

        return nil
    }

    private static func parseUnicodeEscape(
        in text: String,
        after escapeLetterIdx: String.Index,
        digitCount: Int
    ) -> (Unicode.Scalar, String.Index)? {
        let start = text.index(after: escapeLetterIdx)
        guard let end = text.index(start, offsetBy: digitCount, limitedBy: text.endIndex) else {
            return nil
        }
        let hex = text[start ..< end]
        guard hex.allSatisfy({ $0.isASCII && $0.isHexDigit }),
              let codePoint = UInt32(hex, radix: 16),
              let scalar = Unicode.Scalar(codePoint)
        else { return nil }
        return (scalar, end)
    }

    private static func parseSingleQuotedString(_ trimmed: String) -> String? {
        guard trimmed.count >= 2, trimmed.first == "'", trimmed.last == "'" else { return nil }
        let inner = trimmed.dropFirst().dropLast()
        // Reject malformed `'a' 'b'` literal concatenation.
        guard !inner.contains("'") else { return nil }
        return String(inner)
    }
}
