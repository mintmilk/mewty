import Foundation

/// Parsed view of the active shell command segment currently being edited.
public struct ShellInputContext: Equatable, Sendable {
    /// Leading command tokens within the active pipeline segment after skipping wrappers
    /// (`sudo`, `env`, `time`, `command`, `nohup`) and leading `VAR=val` assignments.
    public let effectivePrecedingTokens: [String]
    /// The raw token currently being typed (preserving escapes or an opening quote).
    public let currentToken: String
    /// Lowercased command name (e.g. `"git"`, `"cd"`), or `""` when completing the 1st token.
    public let commandHead: String
    /// Single-space normalized lowercase preceding tokens key (e.g. `"docker compose"`).
    public let normalizedPrecedingKey: String
    /// Normalized single-space prefix with trailing space for history lookup (e.g. `"git status "`),
    /// or `""` when completing the 1st token.
    public let historyPrecedingPrefix: String
    /// Whether the input ends with unquoted whitespace (i.e. ready for a fresh argument token).
    public let endsWithUnquotedWhitespace: Bool

    public init(
        effectivePrecedingTokens: [String],
        currentToken: String,
        commandHead: String,
        normalizedPrecedingKey: String,
        historyPrecedingPrefix: String,
        endsWithUnquotedWhitespace: Bool
    ) {
        self.effectivePrecedingTokens = effectivePrecedingTokens
        self.currentToken = currentToken
        self.commandHead = commandHead
        self.normalizedPrecedingKey = normalizedPrecedingKey
        self.historyPrecedingPrefix = historyPrecedingPrefix
        self.endsWithUnquotedWhitespace = endsWithUnquotedWhitespace
    }
}

/// Quote-, escape-, and operator-aware shell tokenizer for autocomplete context extraction.
public enum ShellTokenizer {
    /// Leading command wrappers skipped when resolving the effective command being completed.
    private static let wrapperCommands: Set<String> = [
        "sudo", "env", "time", "command", "nohup", "nice", "doas",
    ]

    /// `sudo`/`env` short flags that consume the immediately following argument token.
    private static let wrapperValueFlags: [String: Set<String>] = [
        "sudo": ["-u", "-g", "-h", "-p", "-r", "-t", "-C", "-D", "-T"],
        "env": ["-u", "-C", "-S"],
        "nice": ["-n"],
    ]

    /// Parses `inputLine` by scoping to the active command segment after the last unquoted
    /// control operator (`|`, `&&`, `||`, `;`), tokenizing with quote/escape awareness,
    /// stripping leading `VAR=val` assignments and command wrappers, and normalizing multi-space keys.
    public static func parse(_ inputLine: String) -> ShellInputContext {
        let activeSegment = sliceActiveCommandSegment(from: inputLine)
        let (tokens, endsWithSpace) = tokenizeSegment(activeSegment)

        let rawPreceding: [String]
        let currentToken: String
        if endsWithSpace {
            rawPreceding = tokens
            currentToken = ""
        } else if let last = tokens.last {
            rawPreceding = Array(tokens.dropLast())
            currentToken = last
        } else {
            rawPreceding = []
            currentToken = ""
        }

        let effectivePreceding = stripLeadingAssignmentsAndWrappers(rawPreceding)
        let commandHead = effectivePreceding.first.map {
            URL(fileURLWithPath: $0).lastPathComponent.lowercased()
        } ?? ""
        let normalizedKey = effectivePreceding
            .map { $0.lowercased() }
            .joined(separator: " ")
        let historyPrefix = effectivePreceding.isEmpty
            ? ""
            : (effectivePreceding.joined(separator: " ") + " ")

        return ShellInputContext(
            effectivePrecedingTokens: effectivePreceding,
            currentToken: currentToken,
            commandHead: commandHead,
            normalizedPrecedingKey: normalizedKey,
            historyPrecedingPrefix: historyPrefix,
            endsWithUnquotedWhitespace: endsWithSpace
        )
    }

    /// Extracts the last path-eligible token from `inputLine` for `Tab to Resolve Paths`.
    public static func extractLastTokenForPath(
        from inputLine: String,
        pathPrimaryCommands: Set<String> = BuiltInCommandCatalog.pathPrimaryCommands
    ) -> String? {
        let trimmed = inputLine.drop(while: \.isWhitespace)
        guard !trimmed.isEmpty else { return nil }

        let context = parse(String(trimmed))
        if context.currentToken.isEmpty {
            guard !context.effectivePrecedingTokens.isEmpty,
                  pathPrimaryCommands.contains(context.commandHead)
            else { return nil }
            return ""
        }

        if context.effectivePrecedingTokens.isEmpty {
            let tok = context.currentToken
            if tok.contains("/") || tok.hasPrefix(".") || tok.hasPrefix("~") {
                return tok
            }
            return nil
        }

        if context.currentToken.hasPrefix("-") {
            return nil
        }
        return context.currentToken
    }

    /// Extracts strictly ONE word (or ONE path segment up to the next `/`) completing
    /// `currentToken` from `fullCommand` after `precedingPrefix`, handling normalized spaces,
    /// backslash-escaped spaces, and quoted path tokens cleanly.
    public static func extractNextSingleToken(
        from fullCommand: String,
        precedingPrefix: String,
        currentToken: String
    ) -> String? {
        let normalizedCommand = normalizeUnquotedSpaces(fullCommand)
        let expected = precedingPrefix + currentToken
        guard normalizedCommand.count > expected.count,
              normalizedCommand.lowercased().hasPrefix(expected.lowercased())
        else { return nil }

        let tokenStartIdx = normalizedCommand.index(
            normalizedCommand.startIndex,
            offsetBy: precedingPrefix.count
        )
        var slice = normalizedCommand[tokenStartIdx...]
        if currentToken.isEmpty {
            slice = slice.drop(while: \.isWhitespace)
        }
        guard !slice.isEmpty else { return nil }

        let rawToken = readFirstShellToken(from: slice)
        guard rawToken.count > currentToken.count else { return nil }

        // Skip old quoted free-text arguments (e.g. past commit messages) unless user started a quote.
        let userStartedQuote = currentToken.hasPrefix("\"") || currentToken.hasPrefix("'")
        if (rawToken.hasPrefix("\"") || rawToken.hasPrefix("'")) && !userStartedQuote {
            return nil
        }

        // If the remaining suffix crosses a `/`, cap to ONE path segment (`Sources/` -> `MewtyCore/`).
        let afterTypedIdx = rawToken.index(rawToken.startIndex, offsetBy: currentToken.count)
        let remainingSuffix = rawToken[afterTypedIdx...]
        if let slashIdx = remainingSuffix.firstIndex(of: "/") {
            let segEnd = rawToken.index(after: slashIdx)
            let segment = String(rawToken[..<segEnd])
            return segment.count > currentToken.count ? segment : nil
        }
        return rawToken
    }

    // MARK: - Internal Parsing Helpers

    /// Returns the substring after the last unquoted command separator (`|`, `&&`, `||`, `;`).
    static func sliceActiveCommandSegment(from line: String) -> Substring {
        var inSingle = false
        var inDouble = false
        var escaped = false
        var segmentStart = line.startIndex

        var idx = line.startIndex
        while idx < line.endIndex {
            let ch = line[idx]
            let nextIdx = line.index(after: idx)

            if escaped {
                escaped = false
                idx = nextIdx
                continue
            }
            if ch == "\\" && !inSingle {
                escaped = true
                idx = nextIdx
                continue
            }
            if ch == "'" && !inDouble {
                inSingle.toggle()
                idx = nextIdx
                continue
            }
            if ch == "\"" && !inSingle {
                inDouble.toggle()
                idx = nextIdx
                continue
            }

            if !inSingle && !inDouble {
                if ch == ";" {
                    segmentStart = nextIdx
                    idx = nextIdx
                    continue
                }
                if ch == "|" {
                    if nextIdx < line.endIndex, line[nextIdx] == "|" {
                        let afterOp = line.index(after: nextIdx)
                        segmentStart = afterOp
                        idx = afterOp
                    } else {
                        segmentStart = nextIdx
                        idx = nextIdx
                    }
                    continue
                }
                if ch == "&", nextIdx < line.endIndex, line[nextIdx] == "&" {
                    let afterOp = line.index(after: nextIdx)
                    segmentStart = afterOp
                    idx = afterOp
                    continue
                }
            }

            idx = nextIdx
        }

        return line[segmentStart...].drop(while: \.isWhitespace)
    }

    /// Splits a single command segment into raw tokens while keeping escaped spaces and
    /// quoted substrings intact inside their owning token.
    static func tokenizeSegment(_ segment: Substring) -> (tokens: [String], endsWithUnquotedWhitespace: Bool) {
        var tokens: [String] = []
        var current = ""
        var inSingle = false
        var inDouble = false
        var escaped = false
        var endedWithUnquotedSpace = false

        for ch in segment {
            if escaped {
                current.append(ch)
                escaped = false
                endedWithUnquotedSpace = false
                continue
            }
            if ch == "\\" && !inSingle {
                current.append(ch)
                escaped = true
                endedWithUnquotedSpace = false
                continue
            }
            if ch == "'" && !inDouble {
                inSingle.toggle()
                current.append(ch)
                endedWithUnquotedSpace = false
                continue
            }
            if ch == "\"" && !inSingle {
                inDouble.toggle()
                current.append(ch)
                endedWithUnquotedSpace = false
                continue
            }
            if !inSingle && !inDouble && ch.isWhitespace {
                if !current.isEmpty {
                    tokens.append(current)
                    current.removeAll(keepingCapacity: true)
                }
                endedWithUnquotedSpace = true
                continue
            }

            current.append(ch)
            endedWithUnquotedSpace = false
        }

        if !current.isEmpty {
            tokens.append(current)
        }
        return (tokens, endedWithUnquotedSpace)
    }

    /// Strips leading `VAR=val` assignments and wrapper commands (`sudo`, `env`, `time`, etc.)
    /// along with their wrapper flags so `sudo git st` or `FOO=1 env git st` resolves to `["git"]`.
    private static func stripLeadingAssignmentsAndWrappers(_ tokens: [String]) -> [String] {
        var idx = 0
        while idx < tokens.count {
            let tok = tokens[idx]
            if isEnvironmentAssignment(tok) {
                idx += 1
                continue
            }
            let base = URL(fileURLWithPath: tok).lastPathComponent.lowercased()
            if wrapperCommands.contains(base) {
                idx += 1
                let valueFlags = wrapperValueFlags[base] ?? []
                // Consume wrapper options (e.g. `sudo -E -u root`, `env -i`, `time -p`)
                while idx < tokens.count {
                    let opt = tokens[idx]
                    if opt == "--" {
                        idx += 1
                        break
                    }
                    guard opt.hasPrefix("-"), opt.count >= 2 else { break }
                    idx += 1
                    if valueFlags.contains(opt), idx < tokens.count {
                        idx += 1
                    }
                }
                continue
            }
            break
        }
        return Array(tokens[idx...])
    }

    private static func isEnvironmentAssignment(_ token: String) -> Bool {
        guard let eqIdx = token.firstIndex(of: "="), eqIdx > token.startIndex else { return false }
        let name = token[..<eqIdx]
        guard let first = name.first, first.isLetter || first == "_" else { return false }
        return name.allSatisfy { $0.isLetter || $0.isNumber || $0 == "_" }
    }

    private static func readFirstShellToken(from slice: Substring) -> String {
        var inSingle = false
        var inDouble = false
        var escaped = false
        var idx = slice.startIndex

        while idx < slice.endIndex {
            let ch = slice[idx]
            if escaped {
                escaped = false
            } else if ch == "\\" && !inSingle {
                escaped = true
            } else if ch == "'" && !inDouble {
                inSingle.toggle()
            } else if ch == "\"" && !inSingle {
                inDouble.toggle()
            } else if !inSingle && !inDouble && ch.isWhitespace {
                break
            }
            idx = slice.index(after: idx)
        }
        return String(slice[..<idx])
    }

    /// Tokenizes the leading simple command in a shell string (stopping at the first unquoted
    /// `;`, `|`, or `&`), stripping outer quotes and interpreting standard POSIX escapes.
    /// Shared by `AgentClassifier` for `sh -c "..."` command unwrapping.
    public static func splitFirstSimpleCommand(_ command: String) -> [String] {
        splitUnquotedTokens(command, stopAtControlOperator: true)
    }

    /// Splits a command string into unquoted/unescaped argument tokens across the full line
    /// (handling single quotes, double quotes, and backslash escapes). Shared by `ClaudeHookInstaller`.
    public static func splitArguments(_ command: String) -> [String] {
        splitUnquotedTokens(command, stopAtControlOperator: false)
    }

    private static func splitUnquotedTokens(
        _ command: String,
        stopAtControlOperator: Bool
    ) -> [String] {
        var tokens: [String] = []
        var current = ""
        var quote: Character?
        var idx = command.startIndex

        while idx < command.endIndex {
            let ch = command[idx]
            let nextIdx = command.index(after: idx)

            if let activeQuote = quote {
                if activeQuote == "\"", ch == "\\", nextIdx < command.endIndex {
                    let escaped = command[nextIdx]
                    if escaped == "\"" || escaped == "\\" || escaped == "$" || escaped == "`" {
                        current.append(escaped)
                    } else {
                        current.append(ch)
                        current.append(escaped)
                    }
                    idx = command.index(after: nextIdx)
                    continue
                }
                if ch == activeQuote {
                    quote = nil
                } else {
                    current.append(ch)
                }
            } else if ch == "\\", nextIdx < command.endIndex {
                current.append(command[nextIdx])
                idx = command.index(after: nextIdx)
                continue
            } else if ch == "'" || ch == "\"" {
                quote = ch
            } else if ch.isWhitespace {
                if !current.isEmpty {
                    tokens.append(current)
                    current.removeAll(keepingCapacity: true)
                }
            } else if stopAtControlOperator && (ch == ";" || ch == "|" || ch == "&") {
                if !current.isEmpty {
                    tokens.append(current)
                }
                return tokens
            } else {
                current.append(ch)
            }
            idx = nextIdx
        }
        if !current.isEmpty {
            tokens.append(current)
        }
        return tokens
    }

    /// Splits a full shell command line into raw tokens while preserving quotes/escapes and
    /// emitting unquoted control operators (`|`, `||`, `&&`, `;`) as standalone tokens.
    /// Shared by `SecretFilter` for multi-command pipeline inspection.
    public static func splitPreservingQuotesAndOperators(_ text: String) -> [String] {
        var tokens: [String] = []
        var current = ""
        var inSingle = false
        var inDouble = false
        var escaped = false

        let chars = Array(text)
        var i = 0
        while i < chars.count {
            let ch = chars[i]
            if escaped {
                current.append(ch)
                escaped = false
                i += 1
                continue
            }
            if ch == "\\" && !inSingle {
                escaped = true
                current.append(ch)
                i += 1
                continue
            }
            if ch == "'" && !inDouble {
                inSingle.toggle()
                current.append(ch)
                i += 1
                continue
            }
            if ch == "\"" && !inSingle {
                inDouble.toggle()
                current.append(ch)
                i += 1
                continue
            }
            if !inSingle && !inDouble {
                if ch.isWhitespace {
                    if !current.isEmpty {
                        tokens.append(current)
                        current.removeAll(keepingCapacity: true)
                    }
                    i += 1
                    continue
                }
                if ch == ";" {
                    if !current.isEmpty {
                        tokens.append(current)
                        current.removeAll(keepingCapacity: true)
                    }
                    tokens.append(";")
                    i += 1
                    continue
                }
                if ch == "|" || ch == "&" {
                    let isDouble = (i + 1 < chars.count && chars[i + 1] == ch)
                    if ch == "|" || isDouble {
                        if !current.isEmpty {
                            tokens.append(current)
                            current.removeAll(keepingCapacity: true)
                        }
                        tokens.append(isDouble ? String([ch, ch]) : String(ch))
                        i += isDouble ? 2 : 1
                        continue
                    }
                }
            }
            current.append(ch)
            i += 1
        }
        if !current.isEmpty {
            tokens.append(current)
        }
        return tokens
    }

    private static func normalizeUnquotedSpaces(_ text: String) -> String {
        guard text.contains("  ") || text.contains("\t") else { return text }
        var result = ""
        result.reserveCapacity(text.count)
        var inSingle = false
        var inDouble = false
        var escaped = false
        var lastWasSpace = false

        for ch in text {
            if escaped {
                result.append(ch)
                escaped = false
                lastWasSpace = false
                continue
            }
            if ch == "\\" && !inSingle {
                result.append(ch)
                escaped = true
                lastWasSpace = false
                continue
            }
            if ch == "'" && !inDouble {
                inSingle.toggle()
                result.append(ch)
                lastWasSpace = false
                continue
            }
            if ch == "\"" && !inSingle {
                inDouble.toggle()
                result.append(ch)
                lastWasSpace = false
                continue
            }
            if !inSingle && !inDouble && ch.isWhitespace {
                if !lastWasSpace {
                    result.append(" ")
                    lastWasSpace = true
                }
                continue
            }
            result.append(ch)
            lastWasSpace = false
        }
        return result
    }
}
