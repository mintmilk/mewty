import Foundation

public enum AutocompleteCandidateKind: String, Equatable, Sendable {
    case history
    case command
    case directory
    case file
}

public struct AutocompleteCandidate: Equatable, Sendable {
    public let title: String
    public let detail: String?
    public let kind: AutocompleteCandidateKind
    /// Number of characters to erase before inserting `insertText` (0 for pure suffix append).
    public let replaceBackspaces: Int
    public let insertText: String
    /// Optional faded ghost text shown inline right after the cursor (only when `replaceBackspaces == 0`).
    public let inlineGhostSuffix: String?

    public init(
        title: String,
        detail: String? = nil,
        kind: AutocompleteCandidateKind,
        replaceBackspaces: Int,
        insertText: String,
        inlineGhostSuffix: String? = nil
    ) {
        self.title = title
        self.detail = detail
        self.kind = kind
        self.replaceBackspaces = replaceBackspaces
        self.insertText = insertText
        self.inlineGhostSuffix = inlineGhostSuffix
    }
}

public struct AutocompleteResult: Equatable, Sendable {
    public let inlineSuggestion: AutocompleteCandidate?
    public let candidates: [AutocompleteCandidate]

    public static let empty = AutocompleteResult(inlineSuggestion: nil, candidates: [])

    public init(inlineSuggestion: AutocompleteCandidate?, candidates: [AutocompleteCandidate]) {
        self.inlineSuggestion = inlineSuggestion
        self.candidates = candidates
    }
}

/// Pure, event-driven autocomplete ranker combining on-device learned history,
/// `$PATH` executables, curated developer CLI subcommands, and smart path completion
/// (literal + Pinyin/Romaji/typo resolution).
@MainActor
public final class ShellAutocompleteEngine {
    private static let builtInSubcommands: [String: [String]] = [
        "git": [
            "status", "diff", "commit -m \"\"", "add .", "checkout ", "switch ",
            "branch", "pull", "push", "log --oneline -n 20", "stash", "stash pop",
            "rebase ", "merge ", "reset --soft HEAD~1", "fetch --all", "cherry-pick ",
        ],
        "swift": [
            "build", "test", "run", "package update", "package resolve", "package clean",
        ],
        "docker": [
            "ps", "ps -a", "compose up -d", "compose down", "compose logs -f",
            "images", "exec -it ", "build -t ", "logs -f ", "stop ", "rm ",
        ],
        "npm": [
            "run dev", "run build", "run test", "install", "install -D ", "ci", "exec ",
        ],
        "pnpm": [
            "dev", "build", "test", "install", "add ", "add -D ", "dlx ",
        ],
        "yarn": [
            "dev", "build", "test", "install", "add ", "add -D ",
        ],
        "cargo": [
            "build", "build --release", "run", "test", "check", "clippy", "fmt", "add ",
        ],
        "brew": [
            "install ", "uninstall ", "upgrade", "update", "search ", "list", "info ", "services list",
        ],
        "gh": [
            "pr list", "pr create", "pr view", "pr checkout ", "issue list", "repo view", "auth status",
        ],
        "kubectl": [
            "get pods", "get svc", "get nodes", "describe pod ", "logs -f ", "apply -f ", "ctx",
        ],
        "conda": [
            "activate ", "deactivate", "env list", "install ", "create -n ",
        ],
        "pixi": [
            "run ", "shell", "add ", "install", "update", "list",
        ],
        "uv": [
            "run ", "sync", "add ", "venv", "pip install ",
        ],
        "claude": [
            "--resume", "--continue", "--model ", "mcp list",
        ],
        "codex": [
            "--resume", "--model ", "exec ",
        ],
    ]

    private let database: CompletionDatabase

    public init(database: CompletionDatabase = .shared) {
        self.database = database
    }

    /// Computes ranked candidates and (when a leading suffix match exists) a faded inline ghost suffix.
    public func suggest(
        for inputLine: String,
        workingDirectory: String,
        allowPhoneticPaths: Bool,
        limit: Int = 8
    ) -> AutocompleteResult {
        let trimmedLeading = inputLine.drop(while: \.isWhitespace)
        let line = String(trimmedLeading)
        guard !line.isEmpty else { return .empty }

        var candidates: [AutocompleteCandidate] = []
        var seenTitles = Set<String>()

        // 1. On-device learned history commands (highest priority -> clean inline ghost text)
        for entry in database.matchingLearnedCommands(prefix: line, limit: limit) {
            guard seenTitles.insert(entry.command).inserted else { continue }
            let suffix = String(entry.command.dropFirst(line.count))
            guard !suffix.isEmpty else { continue }
            candidates.append(
                AutocompleteCandidate(
                    title: entry.command,
                    detail: entry.count > 1 ? "history · \(entry.count)×" : "history",
                    kind: .history,
                    replaceBackspaces: 0,
                    insertText: suffix,
                    inlineGhostSuffix: suffix
                )
            )
        }

        // 2. Single-token command completion from $PATH executables, aliases, and builtins
        let hasSpace = line.contains(where: \.isWhitespace)
        if !hasSpace && !line.contains("/") && !line.hasPrefix(".") && !line.hasPrefix("~") {
            for cmd in database.matchingPathCommands(prefix: line, limit: limit) {
                guard seenTitles.insert(cmd).inserted else { continue }
                let suffix = String(cmd.dropFirst(line.count))
                guard !suffix.isEmpty else { continue }
                candidates.append(
                    AutocompleteCandidate(
                        title: cmd,
                        detail: "command",
                        kind: .command,
                        replaceBackspaces: 0,
                        insertText: suffix,
                        inlineGhostSuffix: suffix
                    )
                )
            }
        }

        // 3. Built-in developer CLI subcommand suggestions (e.g. `git st` -> `atus`, `swift t` -> `est`)
        if hasSpace {
            for fullSubcommand in matchingBuiltInSubcommands(for: line, limit: limit) {
                guard seenTitles.insert(fullSubcommand).inserted else { continue }
                let suffix = String(fullSubcommand.dropFirst(line.count))
                guard !suffix.isEmpty else { continue }
                candidates.append(
                    AutocompleteCandidate(
                        title: fullSubcommand,
                        detail: "subcommand",
                        kind: .command,
                        replaceBackspaces: 0,
                        insertText: suffix,
                        inlineGhostSuffix: suffix
                    )
                )
            }
        }

        // 4. Path argument completion (for multi-word commands or path-like single tokens)
        if let lastToken = extractLastTokenForPath(from: line) {
            let pathMatches = PathResolver.resolve(
                token: lastToken,
                workingDirectory: workingDirectory,
                allowFuzzyAndPhonetic: allowPhoneticPaths,
                limit: limit
            )
            for match in pathMatches {
                guard seenTitles.insert(match.displayName).inserted else { continue }
                let (backspaces, insertText, ghostSuffix) = computeTokenReplacement(
                    typedToken: lastToken,
                    resolvedInsert: match.insertText
                )
                let detail: String = switch match.matchKind {
                case .exactPrefix: match.isDirectory ? "folder" : "file"
                case .pinyinOrRomaji: "pinyin / romaji"
                case .typo: "typo fix"
                case .subsequence: "path match"
                }
                candidates.append(
                    AutocompleteCandidate(
                        title: match.displayName,
                        detail: detail,
                        kind: match.isDirectory ? .directory : .file,
                        replaceBackspaces: backspaces,
                        insertText: insertText,
                        inlineGhostSuffix: ghostSuffix
                    )
                )
            }
        }

        let capped = Array(candidates.prefix(limit))
        let inline = capped.first { $0.inlineGhostSuffix != nil && !($0.inlineGhostSuffix?.isEmpty ?? true) }
        return AutocompleteResult(inlineSuggestion: inline, candidates: capped)
    }

    /// Dedicated path resolver for Otty's `Tab to Resolve Paths`:
    /// activates when no literal prefix match exists and a phonetic/typo path match is found.
    public func resolvePathOnTab(
        inputLine: String,
        workingDirectory: String
    ) -> [AutocompleteCandidate] {
        guard let lastToken = extractLastTokenForPath(from: inputLine), !lastToken.isEmpty else {
            return []
        }

        // If a literal prefix match exists, let the native shell handle normal Tab completion.
        let literalMatches = PathResolver.resolve(
            token: lastToken,
            workingDirectory: workingDirectory,
            allowFuzzyAndPhonetic: false,
            limit: 1
        )
        if !literalMatches.isEmpty {
            return []
        }

        let smartMatches = PathResolver.resolve(
            token: lastToken,
            workingDirectory: workingDirectory,
            allowFuzzyAndPhonetic: true,
            limit: 6
        )
        return smartMatches.map { match in
            let (backspaces, insertText, ghostSuffix) = computeTokenReplacement(
                typedToken: lastToken,
                resolvedInsert: match.insertText
            )
            let detail: String = switch match.matchKind {
            case .exactPrefix: match.isDirectory ? "folder" : "file"
            case .pinyinOrRomaji: "pinyin / romaji"
            case .typo: "typo fix"
            case .subsequence: "path match"
            }
            return AutocompleteCandidate(
                title: match.displayName,
                detail: detail,
                kind: match.isDirectory ? .directory : .file,
                replaceBackspaces: backspaces,
                insertText: insertText,
                inlineGhostSuffix: ghostSuffix
            )
        }
    }

    /// Extracts the next word chunk (including trailing separator like space or `/`) from
    /// an inline ghost suffix for `⌥→` word-by-word acceptance.
    public static func nextWordChunk(of suffix: String) -> String {
        guard !suffix.isEmpty else { return "" }
        var idx = suffix.startIndex
        // Consume any leading spaces first so ` --flag` accepts cleanly.
        while idx < suffix.endIndex, suffix[idx].isWhitespace {
            idx = suffix.index(after: idx)
        }
        // Consume word characters until the next delimiter (`/`, space, `-`, etc.).
        var consumedNonDelim = false
        while idx < suffix.endIndex {
            let ch = suffix[idx]
            if ch.isWhitespace {
                // Include trailing space so the user can continue typing smoothly.
                idx = suffix.index(after: idx)
                break
            }
            if ch == "/" {
                idx = suffix.index(after: idx)
                if consumedNonDelim { break }
                continue
            }
            consumedNonDelim = true
            idx = suffix.index(after: idx)
        }
        return String(suffix[..<idx])
    }

    // MARK: - Built-in Subcommands & Line Extraction Helpers

    private func matchingBuiltInSubcommands(for line: String, limit: Int) -> [String] {
        guard let firstSpace = line.firstIndex(where: \.isWhitespace) else { return [] }
        let cmd = String(line[..<firstSpace]).lowercased()
        guard let subcommands = Self.builtInSubcommands[cmd] else { return [] }

        let typedPrefix = String(line[line.index(after: firstSpace)...])
        let lowerPrefix = typedPrefix.lowercased()
        guard !lowerPrefix.isEmpty else { return [] }

        let rawHead = String(line[..<firstSpace])
        var matches: [String] = []
        for sub in subcommands {
            if sub.count > typedPrefix.count && sub.lowercased().hasPrefix(lowerPrefix) {
                matches.append("\(rawHead) \(sub)")
                if matches.count >= limit { break }
            }
        }
        return matches
    }

    private func extractLastTokenForPath(from line: String) -> String? {
        guard !line.isEmpty else { return nil }
        if line.last?.isWhitespace == true {
            // Only suggest directory contents immediately after path-taking commands like `cd `
            let firstWord = line.split(whereSeparator: \.isWhitespace).first.map(String.init) ?? ""
            let pathCommands: Set<String> = ["cd", "ls", "open", "cat", "vim", "nvim", "code", "cursor", "rm", "cp", "mv", "less", "bat"]
            return pathCommands.contains(firstWord) ? "" : nil
        }

        if let lastSpace = line.lastIndex(where: \.isWhitespace) {
            let token = String(line[line.index(after: lastSpace)...])
            if token.hasPrefix("-") { return nil }
            return token
        }

        // Single token that already looks like a path
        if line.contains("/") || line.hasPrefix(".") || line.hasPrefix("~") {
            return line
        }
        return nil
    }

    private func computeTokenReplacement(
        typedToken: String,
        resolvedInsert: String
    ) -> (backspaces: Int, insertText: String, ghostSuffix: String?) {
        if typedToken.isEmpty {
            return (0, resolvedInsert, resolvedInsert)
        }
        if resolvedInsert.hasPrefix(typedToken) {
            let suffix = String(resolvedInsert.dropFirst(typedToken.count))
            return (0, suffix, suffix.isEmpty ? nil : suffix)
        }
        if resolvedInsert.lowercased().hasPrefix(typedToken.lowercased()) {
            // Case-only difference: replace typed token cleanly
            return (typedToken.count, resolvedInsert, nil)
        }
        return (typedToken.count, resolvedInsert, nil)
    }

    /// Extracts the currently typed shell command text from the last non-empty screen line
    /// right after a recognizable shell prompt marker, while stripping any right-aligned
    /// `RPROMPT` separated by wide whitespace padding.
    public static func extractShellInputLine(fromScreenText text: String) -> String? {
        let normalized = text
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\u{00A0}", with: " ")
        let lines = normalized
            .split(separator: "\n", omittingEmptySubsequences: false)
            .map(String.init)

        guard let lastNonEmpty = lines.last(where: { !$0.trimmingCharacters(in: .whitespaces).isEmpty }) else {
            return nil
        }
        // Do not strip a single trailing space (important for `cd `), only carriage returns.
        let line = lastNonEmpty.replacingOccurrences(of: "\r", with: "")

        let primaryMarkers = [
            "❯ ", "➜ ", "› ", "» ", "→ ", "λ ", "▶ ",
            "% ", "$ ", "# ",
        ]
        var markerRange: Range<String.Index>?
        for marker in primaryMarkers {
            if let range = line.range(of: marker) {
                if markerRange == nil || range.lowerBound < markerRange!.lowerBound {
                    markerRange = range
                }
            }
        }
        if markerRange == nil, line.hasPrefix("> ") {
            markerRange = line.startIndex ..< line.index(line.startIndex, offsetBy: 2)
        }
        guard let markerRange else { return nil }

        var input = String(line[markerRange.upperBound...])
        // Strip right-aligned RPROMPT (e.g. Starship / p10k clock/git badge after >= 4 spaces).
        if let rpromptGap = input.range(of: "    ") {
            let afterGap = input[rpromptGap.upperBound...].trimmingCharacters(in: .whitespaces)
            if !afterGap.isEmpty {
                input = String(input[..<rpromptGap.lowerBound])
            } else {
                // Only trailing whitespace padding from screen buffer cells: keep at most 1 trailing space
                let beforeGap = String(input[..<rpromptGap.lowerBound])
                input = beforeGap.isEmpty ? "" : (beforeGap + " ")
            }
        }
        // Trim extra trailing cell-padding spaces beyond a single intentional space
        while input.hasSuffix("  ") {
            input.removeLast()
        }
        return input.isEmpty ? nil : input
    }
}
