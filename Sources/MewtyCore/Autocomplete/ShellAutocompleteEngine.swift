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

/// Pure, event-driven **single-word / single-path-segment** dynamic autocomplete engine.
/// Completes only ONE token or path segment at a time and dynamically adapts to the
/// command prefix and live working directory as each character is typed.
@MainActor
public final class ShellAutocompleteEngine {
    /// Commands whose non-flag arguments are primarily filesystem paths in the current directory.
    private static let pathPrimaryCommands: Set<String> = [
        "cd", "ls", "ll", "la", "open", "cat", "less", "bat", "head", "tail",
        "vim", "nvim", "vi", "nano", "code", "cursor", "zed",
        "rm", "cp", "mv", "mkdir", "rmdir", "touch", "stat", "file", "du", "tree",
        "chmod", "chown", "source",
    ]

    /// Multi-level curated single-token subcommands & flags keyed by normalized preceding tokens.
    private static let builtInNextTokens: [String: [String]] = [
        "git": [
            "status", "diff", "commit", "add", "checkout", "switch",
            "branch", "pull", "push", "log", "stash", "rebase",
            "merge", "reset", "fetch", "cherry-pick", "show", "tag", "clone",
        ],
        "git commit": ["-m", "--amend", "--no-edit", "-a", "--fixup"],
        "git log": ["--oneline", "-n", "--stat", "--graph", "--all"],
        "git diff": ["--staged", "--cached", "--stat", "--name-only"],
        "git push": ["origin", "-u", "--force-with-lease", "--tags"],
        "git pull": ["--rebase", "origin"],
        "git stash": ["pop", "list", "apply", "drop", "push"],
        "git reset": ["--soft", "--hard", "HEAD~1"],
        "git branch": ["-a", "-d", "-D", "-m"],
        "git checkout": ["-b", "-"],
        "git switch": ["-c", "-"],

        "swift": ["build", "test", "run", "package", "format"],
        "swift build": ["-c", "--release", "--show-bin-path"],
        "swift test": ["--filter", "--parallel", "--list-tests"],
        "swift package": ["update", "resolve", "clean", "reset", "init", "show-dependencies"],

        "docker": ["ps", "compose", "images", "exec", "build", "logs", "stop", "rm", "run", "pull"],
        "docker compose": ["up", "down", "logs", "ps", "build", "restart", "exec"],
        "docker compose up": ["-d", "--build", "--force-recreate"],
        "docker compose logs": ["-f", "--tail"],
        "docker exec": ["-it"],

        "npm": ["run", "install", "ci", "test", "exec", "init", "publish", "update"],
        "npm run": ["dev", "build", "test", "lint", "start", "typecheck"],
        "pnpm": ["dev", "build", "test", "install", "add", "remove", "run", "dlx", "exec"],
        "yarn": ["dev", "build", "test", "install", "add", "remove", "run"],

        "cargo": ["build", "run", "test", "check", "clippy", "fmt", "add", "update", "clean"],
        "cargo build": ["--release"],
        "cargo test": ["--release", "--nocapture"],

        "brew": ["install", "uninstall", "upgrade", "update", "search", "list", "info", "services", "cleanup"],
        "brew services": ["list", "start", "stop", "restart"],

        "gh": ["pr", "issue", "repo", "auth", "run", "workflow"],
        "gh pr": ["list", "create", "view", "checkout", "merge", "diff", "checks"],
        "gh issue": ["list", "create", "view", "close"],
        "gh repo": ["view", "clone", "create"],

        "kubectl": ["get", "describe", "logs", "apply", "delete", "exec", "config"],
        "kubectl get": ["pods", "svc", "nodes", "deployments", "ingress", "ns"],
        "kubectl logs": ["-f", "--tail"],

        "conda": ["activate", "deactivate", "env", "install", "create", "list", "remove"],
        "conda env": ["list", "create", "remove", "export"],
        "pixi": ["run", "shell", "add", "install", "update", "list", "init"],
        "uv": ["run", "sync", "add", "venv", "pip", "python", "tool"],
        "uv pip": ["install", "uninstall", "list", "freeze"],

        "claude": ["--resume", "--continue", "--model", "mcp", "--print"],
        "claude mcp": ["list", "add", "remove"],
        "codex": ["--resume", "--model", "exec", "login"],
    ]

    private let database: CompletionDatabase

    public init(database: CompletionDatabase = .shared) {
        self.database = database
    }

    /// Computes ranked **single-word / single-path-segment** candidates and a concise
    /// faded inline ghost suffix that dynamically adapts to what has been typed so far.
    public func suggest(
        for inputLine: String,
        workingDirectory: String,
        allowPhoneticPaths: Bool,
        limit: Int = 8
    ) -> AutocompleteResult {
        let trimmedLeading = inputLine.drop(while: \.isWhitespace)
        let line = String(trimmedLeading)
        guard !line.isEmpty else { return .empty }

        let context = splitInputContext(line)
        var candidates: [AutocompleteCandidate] = []
        var seenTitles = Set<String>()

        func appendUnique(_ candidate: AutocompleteCandidate) {
            let key = candidate.title.lowercased()
            guard seenTitles.insert(key).inserted else { return }
            candidates.append(candidate)
        }

        // Case A: First token (command name or path executable like `./scripts/...`)
        if context.precedingPrefix.isEmpty {
            let token = context.currentToken
            let looksLikePath = token.contains("/") || token.hasPrefix(".") || token.hasPrefix("~")

            if looksLikePath {
                for match in livePathCandidates(
                    token: token,
                    workingDirectory: workingDirectory,
                    allowPhonetic: allowPhoneticPaths,
                    limit: limit
                ) {
                    appendUnique(match)
                }
                for hist in historyNextTokenCandidates(
                    precedingPrefix: "",
                    currentToken: token,
                    workingDirectory: workingDirectory,
                    validatePathExistence: false,
                    limit: limit
                ) {
                    appendUnique(hist)
                }
            } else {
                // 1. Most frequently/recently used 1st-word commands from personal history
                for hist in historyNextTokenCandidates(
                    precedingPrefix: "",
                    currentToken: token,
                    workingDirectory: workingDirectory,
                    validatePathExistence: false,
                    limit: limit
                ) {
                    appendUnique(hist)
                }
                // 2. $PATH executables, aliases, and shell builtins
                for cmd in database.matchingPathCommands(prefix: token, limit: limit) {
                    let (bs, insert, ghost) = computeTokenReplacement(typedToken: token, resolvedInsert: cmd)
                    guard !insert.isEmpty else { continue }
                    appendUnique(
                        AutocompleteCandidate(
                            title: cmd,
                            detail: "command",
                            kind: .command,
                            replaceBackspaces: bs,
                            insertText: insert,
                            inlineGhostSuffix: ghost
                        )
                    )
                }
            }
        } else {
            // Case B: 2nd+ token dynamically conditioned on `context.precedingPrefix`
            let isPathPrimary = Self.pathPrimaryCommands.contains(context.commandHead)
                && !context.currentToken.hasPrefix("-")

            if isPathPrimary {
                // For `cd`, `ls`, `cat`, `open`, `code`, etc.: live filesystem paths in CWD first,
                // boosted by personal history; filter out stale history paths that don't exist here.
                let historyBoosts = historyTokenWeights(
                    precedingPrefix: context.precedingPrefix,
                    currentToken: context.currentToken
                )
                let livePaths = livePathCandidates(
                    token: context.currentToken,
                    workingDirectory: workingDirectory,
                    allowPhonetic: allowPhoneticPaths,
                    historyBoosts: historyBoosts,
                    limit: limit
                )
                for pathCandidate in livePaths {
                    appendUnique(pathCandidate)
                }
                for hist in historyNextTokenCandidates(
                    precedingPrefix: context.precedingPrefix,
                    currentToken: context.currentToken,
                    workingDirectory: workingDirectory,
                    validatePathExistence: true,
                    limit: limit
                ) {
                    appendUnique(hist)
                }
            } else {
                // 1. History-conditioned next single token (aggregated across all matching runs!)
                for hist in historyNextTokenCandidates(
                    precedingPrefix: context.precedingPrefix,
                    currentToken: context.currentToken,
                    workingDirectory: workingDirectory,
                    validatePathExistence: false,
                    limit: limit
                ) {
                    appendUnique(hist)
                }
                // 2. Curated multi-level single-word subcommands & flags (e.g. `git `, `docker compose `)
                for sub in builtInNextTokenCandidates(
                    precedingTokensKey: context.normalizedPrecedingKey,
                    currentToken: context.currentToken,
                    limit: limit
                ) {
                    appendUnique(sub)
                }
                // 3. Live filesystem path single-segment completion for non-flag args (e.g. `git add Sou`)
                if !context.currentToken.isEmpty && !context.currentToken.hasPrefix("-") {
                    for pathCandidate in livePathCandidates(
                        token: context.currentToken,
                        workingDirectory: workingDirectory,
                        allowPhonetic: allowPhoneticPaths,
                        limit: limit
                    ) {
                        appendUnique(pathCandidate)
                    }
                }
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

        return livePathCandidates(
            token: lastToken,
            workingDirectory: workingDirectory,
            allowPhonetic: true,
            limit: 6
        )
    }

    /// Extracts the next word chunk (including trailing separator like space or `/`) from
    /// an inline ghost suffix for `⌥→` word-by-word acceptance.
    public static func nextWordChunk(of suffix: String) -> String {
        guard !suffix.isEmpty else { return "" }
        var idx = suffix.startIndex
        while idx < suffix.endIndex, suffix[idx].isWhitespace {
            idx = suffix.index(after: idx)
        }
        var consumedNonDelim = false
        while idx < suffix.endIndex {
            let ch = suffix[idx]
            if ch.isWhitespace {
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

    // MARK: - Single-Token Aggregation & Context Helpers

    private struct InputContext {
        let precedingPrefix: String
        let currentToken: String
        let commandHead: String
        let normalizedPrecedingKey: String
    }

    private func splitInputContext(_ line: String) -> InputContext {
        let commandHead = line.split(whereSeparator: \.isWhitespace).first.map { String($0).lowercased() } ?? ""

        if line.last?.isWhitespace == true {
            let key = line
                .split(whereSeparator: \.isWhitespace)
                .map { String($0).lowercased() }
                .joined(separator: " ")
            return InputContext(
                precedingPrefix: line,
                currentToken: "",
                commandHead: commandHead,
                normalizedPrecedingKey: key
            )
        }

        if let lastSpace = line.lastIndex(where: \.isWhitespace) {
            let prefixEnd = line.index(after: lastSpace)
            let preceding = String(line[..<prefixEnd])
            let current = String(line[prefixEnd...])
            let key = preceding
                .split(whereSeparator: \.isWhitespace)
                .map { String($0).lowercased() }
                .joined(separator: " ")
            return InputContext(
                precedingPrefix: preceding,
                currentToken: current,
                commandHead: commandHead,
                normalizedPrecedingKey: key
            )
        }

        return InputContext(
            precedingPrefix: "",
            currentToken: line,
            commandHead: "",
            normalizedPrecedingKey: ""
        )
    }

    private func historyTokenWeights(
        precedingPrefix: String,
        currentToken: String
    ) -> [String: Int] {
        let query = precedingPrefix + currentToken
        guard !query.isEmpty else { return [:] }
        var weights: [String: Int] = [:]
        for entry in database.matchingLearnedCommands(prefix: query, limit: 64) {
            guard let token = Self.extractNextSingleToken(
                from: entry.command,
                precedingPrefix: precedingPrefix,
                currentToken: currentToken
            ) else { continue }
            weights[token.lowercased(), default: 0] += max(1, entry.count)
        }
        return weights
    }

    /// Aggregates learned history commands by their NEXT SINGLE WORD / PATH SEGMENT
    /// conditioned on `precedingPrefix + currentToken`.
    private func historyNextTokenCandidates(
        precedingPrefix: String,
        currentToken: String,
        workingDirectory: String,
        validatePathExistence: Bool,
        limit: Int
    ) -> [AutocompleteCandidate] {
        let query = precedingPrefix + currentToken
        guard !query.isEmpty else { return [] }

        struct AggregatedToken {
            var token: String
            var totalCount: Int
            var latestUsed: Date
            var exactCase: Bool
        }

        var buckets: [String: AggregatedToken] = [:]
        for entry in database.matchingLearnedCommands(prefix: query, limit: 80) {
            guard let nextToken = Self.extractNextSingleToken(
                from: entry.command,
                precedingPrefix: precedingPrefix,
                currentToken: currentToken
            ) else { continue }

            // Avoid suggesting stale folder/file names from other directories for `cd`/`ls`/etc.
            if validatePathExistence && !nextToken.hasPrefix("-") {
                if !pathTokenExists(nextToken, workingDirectory: workingDirectory) {
                    continue
                }
            }

            let key = nextToken.lowercased()
            let exact = currentToken.isEmpty || nextToken.hasPrefix(currentToken)
            if var existing = buckets[key] {
                existing.totalCount += max(1, entry.count)
                if entry.lastUsed > existing.latestUsed {
                    existing.latestUsed = entry.lastUsed
                }
                if exact && !existing.exactCase {
                    existing.token = nextToken
                    existing.exactCase = true
                }
                buckets[key] = existing
            } else {
                buckets[key] = AggregatedToken(
                    token: nextToken,
                    totalCount: max(1, entry.count),
                    latestUsed: entry.lastUsed,
                    exactCase: exact
                )
            }
        }

        let sorted = buckets.values.sorted { lhs, rhs in
            if lhs.exactCase != rhs.exactCase { return lhs.exactCase }
            if lhs.totalCount != rhs.totalCount { return lhs.totalCount > rhs.totalCount }
            if lhs.latestUsed != rhs.latestUsed { return lhs.latestUsed > rhs.latestUsed }
            return lhs.token.count < rhs.token.count
        }

        var results: [AutocompleteCandidate] = []
        for item in sorted.prefix(limit) {
            let (bs, insert, ghost) = computeTokenReplacement(
                typedToken: currentToken,
                resolvedInsert: item.token
            )
            guard !insert.isEmpty else { continue }
            let kind: AutocompleteCandidateKind = item.token.hasSuffix("/") ? .directory : .history
            results.append(
                AutocompleteCandidate(
                    title: item.token,
                    detail: item.totalCount > 1 ? "history · \(item.totalCount)×" : "history",
                    kind: kind,
                    replaceBackspaces: bs,
                    insertText: insert,
                    inlineGhostSuffix: ghost
                )
            )
        }
        return results
    }

    private func builtInNextTokenCandidates(
        precedingTokensKey: String,
        currentToken: String,
        limit: Int
    ) -> [AutocompleteCandidate] {
        guard !precedingTokensKey.isEmpty,
              let options = Self.builtInNextTokens[precedingTokensKey]
        else { return [] }

        let lower = currentToken.lowercased()
        var results: [AutocompleteCandidate] = []
        for option in options {
            if !lower.isEmpty {
                guard option.count > currentToken.count,
                      option.lowercased().hasPrefix(lower)
                else { continue }
            }
            let (bs, insert, ghost) = computeTokenReplacement(
                typedToken: currentToken,
                resolvedInsert: option
            )
            guard !insert.isEmpty else { continue }
            results.append(
                AutocompleteCandidate(
                    title: option,
                    detail: option.hasPrefix("-") ? "flag" : "subcommand",
                    kind: .command,
                    replaceBackspaces: bs,
                    insertText: insert,
                    inlineGhostSuffix: ghost
                )
            )
            if results.count >= limit { break }
        }
        return results
    }

    private func livePathCandidates(
        token: String,
        workingDirectory: String,
        allowPhonetic: Bool,
        historyBoosts: [String: Int] = [:],
        limit: Int
    ) -> [AutocompleteCandidate] {
        let matches = PathResolver.resolve(
            token: token,
            workingDirectory: workingDirectory,
            allowFuzzyAndPhonetic: allowPhonetic,
            limit: max(limit, 12)
        )
        let ranked: [ResolvedPathMatch]
        if historyBoosts.isEmpty {
            ranked = matches
        } else {
            ranked = matches.sorted { lhs, rhs in
                let lBoost = historyBoosts[lhs.insertText.lowercased()] ?? 0
                let rBoost = historyBoosts[rhs.insertText.lowercased()] ?? 0
                if lBoost != rBoost { return lBoost > rBoost }
                if lhs.score != rhs.score { return lhs.score > rhs.score }
                return lhs.displayName.localizedCaseInsensitiveCompare(rhs.displayName) == .orderedAscending
            }
        }

        var results: [AutocompleteCandidate] = []
        for match in ranked.prefix(limit) {
            let (bs, insert, ghost) = computeTokenReplacement(
                typedToken: token,
                resolvedInsert: match.insertText
            )
            guard !insert.isEmpty else { continue }
            let detail: String = switch match.matchKind {
            case .exactPrefix: match.isDirectory ? "folder" : "file"
            case .pinyinOrRomaji: "pinyin / romaji"
            case .typo: "typo fix"
            case .subsequence: "path match"
            }
            results.append(
                AutocompleteCandidate(
                    title: match.displayName,
                    detail: detail,
                    kind: match.isDirectory ? .directory : .file,
                    replaceBackspaces: bs,
                    insertText: insert,
                    inlineGhostSuffix: ghost
                )
            )
        }
        return results
    }

    /// Extracts strictly ONE word (or ONE path segment up to the next `/`) completing
    /// `currentToken` from `fullCommand` after `precedingPrefix`.
    nonisolated static func extractNextSingleToken(
        from fullCommand: String,
        precedingPrefix: String,
        currentToken: String
    ) -> String? {
        let expected = precedingPrefix + currentToken
        guard fullCommand.count > expected.count,
              fullCommand.lowercased().hasPrefix(expected.lowercased())
        else { return nil }

        // Slice starting at the beginning of the target token inside `fullCommand`
        let tokenStartIdx = fullCommand.index(fullCommand.startIndex, offsetBy: precedingPrefix.count)
        var slice = fullCommand[tokenStartIdx...]
        if currentToken.isEmpty {
            slice = slice.drop(while: \.isWhitespace)
        }
        guard !slice.isEmpty else { return nil }

        // Stop at the end of this single whitespace-delimited word
        let tokenEnd = slice.firstIndex(where: \.isWhitespace) ?? slice.endIndex
        let rawToken = String(slice[..<tokenEnd])
        guard rawToken.count > currentToken.count else { return nil }

        // Skip old quoted free-text arguments (e.g. past commit messages) unless user started a quote
        if (rawToken.hasPrefix("\"") || rawToken.hasPrefix("'"))
            && !(currentToken.hasPrefix("\"") || currentToken.hasPrefix("'"))
        {
            return nil
        }

        // If the remaining suffix crosses a `/`, cap to ONE path segment (`Sources/` -> `MewtyCore/`)
        let afterTypedIdx = rawToken.index(rawToken.startIndex, offsetBy: currentToken.count)
        let remainingSuffix = rawToken[afterTypedIdx...]
        if let slashIdx = remainingSuffix.firstIndex(of: "/") {
            let segEnd = rawToken.index(after: slashIdx)
            let segment = String(rawToken[..<segEnd])
            return segment.count > currentToken.count ? segment : nil
        }
        return rawToken
    }

    private func pathTokenExists(_ token: String, workingDirectory: String) -> Bool {
        let cleaned = token.hasSuffix("/") ? String(token.dropLast()) : token
        guard !cleaned.isEmpty else { return false }
        let resolved: String
        if cleaned.hasPrefix("~/") || cleaned == "~" {
            resolved = (cleaned as NSString).expandingTildeInPath
        } else if cleaned.hasPrefix("/") {
            resolved = cleaned
        } else {
            resolved = (workingDirectory as NSString).appendingPathComponent(cleaned)
        }
        return FileManager.default.fileExists(atPath: resolved)
    }

    private func extractLastTokenForPath(from line: String) -> String? {
        guard !line.isEmpty else { return nil }
        if line.last?.isWhitespace == true {
            let firstWord = line.split(whereSeparator: \.isWhitespace).first.map { String($0).lowercased() } ?? ""
            return Self.pathPrimaryCommands.contains(firstWord) ? "" : nil
        }

        if let lastSpace = line.lastIndex(where: \.isWhitespace) {
            let token = String(line[line.index(after: lastSpace)...])
            if token.hasPrefix("-") { return nil }
            return token
        }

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
            return (typedToken.count, resolvedInsert, nil)
        }
        return (typedToken.count, resolvedInsert, nil)
    }

    /// Extracts the currently typed shell command text from the last non-empty screen line
    /// right after a recognizable shell prompt marker, while:
    /// - stripping any right-aligned `RPROMPT` separated by wide whitespace padding,
    /// - restoring a trailing space (e.g. `git `, `cd `) when Ghostty trims trailing blank cells
    ///   using `cursorColumn`, and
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

        // Strip right-aligned RPROMPT (e.g. Starship / p10k clock/git badge after >= 4 spaces)
        // from the user-input portion of the line before computing display width.
        var input = String(line[markerRange.upperBound...])
        if let rpromptGap = input.range(of: "    ") {
            let afterGap = input[rpromptGap.upperBound...].trimmingCharacters(in: .whitespaces)
            if !afterGap.isEmpty {
                input = String(input[..<rpromptGap.lowerBound])
                line = String(line[..<markerRange.upperBound]) + input
            } else {
                let beforeGap = String(input[..<rpromptGap.lowerBound])
                input = beforeGap.isEmpty ? "" : (beforeGap + " ")
                line = String(line[..<markerRange.upperBound]) + input
            }
        }
        while input.hasSuffix("  ") {
            input.removeLast()
        }

        if let cursorColumn {
            let trimmedLine = String(line.reversed().drop(while: \.isWhitespace).reversed())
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

        return input.isEmpty ? nil : input
    }

    private static func displayColumnWidth(of text: String) -> Int {
        text.reduce(0) { sum, ch in
            guard let scalar = ch.unicodeScalars.first else { return sum + 1 }
            let v = scalar.value
            if (0x1100 ... 0x115F).contains(v)
                || (0x2E80 ... 0xA4CF).contains(v)
                || (0xAC00 ... 0xD7A3).contains(v)
                || (0xF900 ... 0xFAFF).contains(v)
                || (0xFE10 ... 0xFE6F).contains(v)
                || (0xFF00 ... 0xFF60).contains(v)
                || (0xFFE0 ... 0xFFE6).contains(v)
                || (0x20000 ... 0x3FFFF).contains(v)
            {
                return sum + 2
            }
            return sum + 1
        }
    }
}
