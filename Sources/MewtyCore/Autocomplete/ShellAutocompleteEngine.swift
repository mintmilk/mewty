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

/// Pure, event-driven **single-word / single-path-segment** dynamic autocomplete orchestrator.
/// Coordinates `ShellTokenizer`, `BuiltInCommandCatalog`, `CompletionDatabase`, `PathResolver`,
/// and `ShellScreenLineExtractor`.
@MainActor
public final class ShellAutocompleteEngine {
    private struct AggregatedHistoryToken: Sendable {
        var token: String
        var totalCount: Int
        var frecencyScore: Double
        var latestUsed: Date
        var exactCase: Bool
    }

    private struct SuggestionPlan: Sendable {
        let context: ShellInputContext
        let isFirstToken: Bool
        let looksLikeFirstTokenPath: Bool
        let isPathPrimary: Bool
        let needsPathResolution: Bool
        let needsDirectoryValidation: Bool
        let historyTokens: [AggregatedHistoryToken]
        let pathCommands: [String]
        let builtInCandidates: [AutocompleteCandidate]
    }

    private let database: CompletionDatabase

    public init(database: CompletionDatabase = .shared) {
        self.database = database
    }

    /// Computes ranked **single-word / single-path-segment** candidates and a concise
    /// faded inline ghost suffix synchronously.
    public func suggest(
        for inputLine: String,
        workingDirectory: String,
        allowPhoneticPaths: Bool,
        limit: Int = 8
    ) -> AutocompleteResult {
        guard limit > 0, let plan = buildSuggestionPlan(for: inputLine, limit: limit) else {
            return .empty
        }

        let pathMatches: [ResolvedPathMatch] = plan.needsPathResolution
            ? PathResolver.resolve(
                token: plan.context.currentToken,
                workingDirectory: workingDirectory,
                allowFuzzyAndPhonetic: allowPhoneticPaths,
                limit: max(limit, 12)
            )
            : []

        let validEntryNames: Set<String>? = plan.needsDirectoryValidation
            ? PathResolver.targetDirectoryPath(
                for: plan.context.currentToken,
                workingDirectory: workingDirectory
            ).flatMap { PathResolver.cachedDirectoryEntryNames(for: $0) }
            : nil

        return assembleResult(
            plan: plan,
            pathMatches: pathMatches,
            validEntryNames: validEntryNames,
            preloadedParentEntries: nil,
            workingDirectory: workingDirectory,
            limit: limit
        )
    }

    /// Asynchronous variant of `suggest(...)` that runs ALL filesystem path resolution,
    /// cross-directory history existence validation, and phonetic/fuzzy matching off `@MainActor`.
    public func suggestAsync(
        for inputLine: String,
        workingDirectory: String,
        allowPhoneticPaths: Bool,
        limit: Int = 8
    ) async -> AutocompleteResult {
        guard limit > 0, let plan = buildSuggestionPlan(for: inputLine, limit: limit) else {
            return .empty
        }

        let pathMatches: [ResolvedPathMatch]
        let validEntryNames: Set<String>?
        let preloadedParentEntries: [String: Set<String>]?

        if plan.needsPathResolution || plan.needsDirectoryValidation {
            let token = plan.context.currentToken
            let resolveLimit = max(limit, 12)
            let shouldResolve = plan.needsPathResolution
            let shouldValidate = plan.needsDirectoryValidation
            let historyTokens = shouldValidate ? plan.historyTokens.map(\.token) : []

            let offMainResult = await Task.detached(priority: .userInitiated) {
                let resolved: [ResolvedPathMatch] = shouldResolve
                    ? PathResolver.resolve(
                        token: token,
                        workingDirectory: workingDirectory,
                        allowFuzzyAndPhonetic: allowPhoneticPaths,
                        limit: resolveLimit
                    )
                    : []
                let entryNames: Set<String>? = shouldValidate
                    ? PathResolver.targetDirectoryPath(
                        for: token,
                        workingDirectory: workingDirectory
                    ).flatMap { PathResolver.cachedDirectoryEntryNames(for: $0) }
                    : nil

                var extraParents: [String: Set<String>] = [:]
                if shouldValidate {
                    let parentDirs = Self.crossDirectoryHistoryParents(
                        for: historyTokens,
                        typedToken: token,
                        workingDirectory: workingDirectory
                    )
                    for parentDir in parentDirs {
                        if let names = PathResolver.cachedDirectoryEntryNames(for: parentDir) {
                            extraParents[parentDir] = names
                        }
                    }
                }
                return (resolved, entryNames, extraParents)
            }.value

            if Task.isCancelled {
                return .empty
            }
            pathMatches = offMainResult.0
            validEntryNames = offMainResult.1
            preloadedParentEntries = offMainResult.2
        } else {
            pathMatches = []
            validEntryNames = nil
            preloadedParentEntries = [:]
        }

        return assembleResult(
            plan: plan,
            pathMatches: pathMatches,
            validEntryNames: validEntryNames,
            preloadedParentEntries: preloadedParentEntries,
            workingDirectory: workingDirectory,
            limit: limit
        )
    }

    /// Dedicated path resolver for Mewty's `Tab to Resolve Paths`:
    /// activates when no literal prefix match exists and a phonetic/typo path match is found.
    /// Performs a single `PathResolver.resolve` pass and inspects the top match's tier.
    public func resolvePathOnTab(
        inputLine: String,
        workingDirectory: String,
        cacheOnly: Bool = false
    ) -> [AutocompleteCandidate] {
        guard let lastToken = ShellTokenizer.extractLastTokenForPath(from: inputLine),
              !lastToken.isEmpty
        else {
            return []
        }

        let matches = PathResolver.resolve(
            token: lastToken,
            workingDirectory: workingDirectory,
            allowFuzzyAndPhonetic: true,
            limit: 6,
            cacheOnly: cacheOnly
        )

        // Exact prefix matches always sort first (`tierRank == 4`); let native shell Tab handle them.
        if matches.first?.matchKind == .exactPrefix {
            return []
        }

        return buildPathCandidates(from: matches, typedToken: lastToken, historyBoosts: [:], limit: 6)
    }

    /// Off-MainActor variant of `resolvePathOnTab(...)` for cache misses.
    public func resolvePathOnTabAsync(
        inputLine: String,
        workingDirectory: String
    ) async -> [AutocompleteCandidate] {
        guard let lastToken = ShellTokenizer.extractLastTokenForPath(from: inputLine),
              !lastToken.isEmpty
        else {
            return []
        }

        let matches = await Task.detached(priority: .userInitiated) {
            PathResolver.resolve(
                token: lastToken,
                workingDirectory: workingDirectory,
                allowFuzzyAndPhonetic: true,
                limit: 6
            )
        }.value

        if Task.isCancelled || matches.first?.matchKind == .exactPrefix {
            return []
        }
        return buildPathCandidates(from: matches, typedToken: lastToken, historyBoosts: [:], limit: 6)
    }

    /// Extracts the next word chunk (including trailing separator like space or `/`) from
    /// an inline ghost suffix for `⌥→` word-by-word acceptance.
    public nonisolated static func nextWordChunk(of suffix: String) -> String {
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

    /// Forwards to `ShellScreenLineExtractor.extractShellInputLine(...)` for backwards compatibility.
    public nonisolated static func extractShellInputLine(
        fromScreenText text: String,
        cursorColumn: Int? = nil
    ) -> String? {
        ShellScreenLineExtractor.extractShellInputLine(
            fromScreenText: text,
            cursorColumn: cursorColumn
        )
    }

    // MARK: - Planning & Assembly

    private func buildSuggestionPlan(for inputLine: String, limit: Int) -> SuggestionPlan? {
        let trimmedLeading = inputLine.drop(while: \.isWhitespace)
        let line = String(trimmedLeading)
        guard !line.isEmpty else { return nil }

        let context = ShellTokenizer.parse(line)
        let isFirstToken = context.effectivePrecedingTokens.isEmpty
        if isFirstToken && context.currentToken.isEmpty {
            return nil
        }

        let token = context.currentToken
        let looksLikeFirstTokenPath = isFirstToken
            && (token.contains("/") || token.hasPrefix(".") || token.hasPrefix("~"))
        let isPathPrimary = !isFirstToken
            && BuiltInCommandCatalog.pathPrimaryCommands.contains(context.commandHead)
            && !token.hasPrefix("-")

        // Single database history query per keystroke, preserving frecency scores.
        let historyTokens = aggregateHistoryNextTokens(
            precedingPrefix: context.historyPrecedingPrefix,
            currentToken: token
        )

        let pathCommands: [String] = (isFirstToken && !looksLikeFirstTokenPath)
            ? database.matchingPathCommands(prefix: token, limit: limit)
            : []

        let builtInCandidates: [AutocompleteCandidate] = (!isFirstToken && !isPathPrimary)
            ? builtInNextTokenCandidates(
                precedingTokensKey: context.normalizedPrecedingKey,
                currentToken: token,
                limit: limit
            )
            : []

        let needsPathResolution = looksLikeFirstTokenPath
            || isPathPrimary
            || (!isFirstToken && !token.isEmpty && !token.hasPrefix("-"))
        let needsDirectoryValidation = isPathPrimary

        return SuggestionPlan(
            context: context,
            isFirstToken: isFirstToken,
            looksLikeFirstTokenPath: looksLikeFirstTokenPath,
            isPathPrimary: isPathPrimary,
            needsPathResolution: needsPathResolution,
            needsDirectoryValidation: needsDirectoryValidation,
            historyTokens: historyTokens,
            pathCommands: pathCommands,
            builtInCandidates: builtInCandidates
        )
    }

    private func assembleResult(
        plan: SuggestionPlan,
        pathMatches: [ResolvedPathMatch],
        validEntryNames: Set<String>?,
        preloadedParentEntries: [String: Set<String>]?,
        workingDirectory: String,
        limit: Int
    ) -> AutocompleteResult {
        var candidates: [AutocompleteCandidate] = []
        var seenKeys = Set<String>()

        func appendUnique(_ candidate: AutocompleteCandidate) {
            let key = Self.normalizedDedupeKey(for: candidate.title)
            guard seenKeys.insert(key).inserted else { return }
            candidates.append(candidate)
        }

        let token = plan.context.currentToken

        if plan.isFirstToken {
            if plan.looksLikeFirstTokenPath {
                for pathCandidate in buildPathCandidates(
                    from: pathMatches,
                    typedToken: token,
                    historyBoosts: [:],
                    limit: limit
                ) {
                    appendUnique(pathCandidate)
                }
                for hist in buildHistoryCandidates(
                    from: plan.historyTokens,
                    typedToken: token,
                    validEntryNames: nil,
                    preloadedParentEntries: nil,
                    workingDirectory: workingDirectory,
                    validatePathExistence: false,
                    limit: limit
                ) {
                    appendUnique(hist)
                }
            } else {
                for hist in buildHistoryCandidates(
                    from: plan.historyTokens,
                    typedToken: token,
                    validEntryNames: nil,
                    preloadedParentEntries: nil,
                    workingDirectory: workingDirectory,
                    validatePathExistence: false,
                    limit: limit
                ) {
                    appendUnique(hist)
                }
                for cmd in plan.pathCommands {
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
        } else if plan.isPathPrimary {
            // Derive normalized history boosts from the single aggregated history pass.
            var historyBoosts: [String: Double] = [:]
            for item in plan.historyTokens {
                let key = Self.normalizedDedupeKey(for: item.token)
                historyBoosts[key, default: 0] += item.frecencyScore
            }

            for pathCandidate in buildPathCandidates(
                from: pathMatches,
                typedToken: token,
                historyBoosts: historyBoosts,
                limit: limit
            ) {
                appendUnique(pathCandidate)
            }
            for hist in buildHistoryCandidates(
                from: plan.historyTokens,
                typedToken: token,
                validEntryNames: validEntryNames,
                preloadedParentEntries: preloadedParentEntries,
                workingDirectory: workingDirectory,
                validatePathExistence: true,
                limit: limit
            ) {
                appendUnique(hist)
            }
        } else {
            for hist in buildHistoryCandidates(
                from: plan.historyTokens,
                typedToken: token,
                validEntryNames: nil,
                preloadedParentEntries: nil,
                workingDirectory: workingDirectory,
                validatePathExistence: false,
                limit: limit
            ) {
                appendUnique(hist)
            }
            for sub in plan.builtInCandidates {
                appendUnique(sub)
            }
            if !pathMatches.isEmpty {
                for pathCandidate in buildPathCandidates(
                    from: pathMatches,
                    typedToken: token,
                    historyBoosts: [:],
                    limit: limit
                ) {
                    appendUnique(pathCandidate)
                }
            }
        }

        let capped = Array(candidates.prefix(limit))
        // Keep inline ghost strictly consistent with the top-ranked candidate.
        let inline: AutocompleteCandidate?
        if let top = capped.first,
           let suffix = top.inlineGhostSuffix,
           !suffix.isEmpty
        {
            inline = top
        } else {
            inline = nil
        }

        return AutocompleteResult(inlineSuggestion: inline, candidates: capped)
    }

    // MARK: - Single-Token Aggregation & Ranking

    private func aggregateHistoryNextTokens(
        precedingPrefix: String,
        currentToken: String
    ) -> [AggregatedHistoryToken] {
        let query = precedingPrefix + currentToken
        guard !query.isEmpty else { return [] }

        let now = Date().timeIntervalSince1970
        var buckets: [String: AggregatedHistoryToken] = [:]

        for entry in database.matchingLearnedCommands(prefix: query, limit: 80) {
            guard let nextToken = ShellTokenizer.extractNextSingleToken(
                from: entry.command,
                precedingPrefix: precedingPrefix,
                currentToken: currentToken
            ) else { continue }

            let key = Self.normalizedDedupeKey(for: nextToken)
            let exact = currentToken.isEmpty || nextToken.hasPrefix(currentToken)
            let entryFrecency = CompletionDatabase.frecencyScore(entry: entry, nowEpoch: now)

            if var existing = buckets[key] {
                existing.totalCount += max(1, entry.count)
                existing.frecencyScore += entryFrecency
                if entry.lastUsed > existing.latestUsed {
                    existing.latestUsed = entry.lastUsed
                }
                if (exact && !existing.exactCase)
                    || (nextToken.hasSuffix("/") && !existing.token.hasSuffix("/"))
                {
                    existing.token = nextToken
                    existing.exactCase = existing.exactCase || exact
                }
                buckets[key] = existing
            } else {
                buckets[key] = AggregatedHistoryToken(
                    token: nextToken,
                    totalCount: max(1, entry.count),
                    frecencyScore: entryFrecency,
                    latestUsed: entry.lastUsed,
                    exactCase: exact
                )
            }
        }

        return buckets.values.sorted { lhs, rhs in
            if lhs.exactCase != rhs.exactCase { return lhs.exactCase }
            if abs(lhs.frecencyScore - rhs.frecencyScore) > 0.001 {
                return lhs.frecencyScore > rhs.frecencyScore
            }
            if lhs.latestUsed != rhs.latestUsed { return lhs.latestUsed > rhs.latestUsed }
            return lhs.token.count < rhs.token.count
        }
    }

    private func buildHistoryCandidates(
        from aggregated: [AggregatedHistoryToken],
        typedToken: String,
        validEntryNames: Set<String>?,
        preloadedParentEntries: [String: Set<String>]?,
        workingDirectory: String,
        validatePathExistence: Bool,
        limit: Int
    ) -> [AutocompleteCandidate] {
        var results: [AutocompleteCandidate] = []

        for item in aggregated {
            if validatePathExistence && !item.token.hasPrefix("-") {
                if !isHistoryPathValid(
                    item.token,
                    typedToken: typedToken,
                    validEntryNames: validEntryNames,
                    preloadedParentEntries: preloadedParentEntries,
                    workingDirectory: workingDirectory
                ) {
                    continue
                }
            }

            let (bs, insert, ghost) = computeTokenReplacement(
                typedToken: typedToken,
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
            if results.count >= limit { break }
        }
        return results
    }

    private func builtInNextTokenCandidates(
        precedingTokensKey: String,
        currentToken: String,
        limit: Int
    ) -> [AutocompleteCandidate] {
        guard !precedingTokensKey.isEmpty else { return [] }
        let options = BuiltInCommandCatalog.nextTokens(forNormalizedPrecedingKey: precedingTokensKey)
        guard !options.isEmpty else { return [] }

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

    private func buildPathCandidates(
        from matches: [ResolvedPathMatch],
        typedToken: String,
        historyBoosts: [String: Double],
        limit: Int
    ) -> [AutocompleteCandidate] {
        let ranked: [ResolvedPathMatch]
        if historyBoosts.isEmpty {
            ranked = matches
        } else {
            // Preserve strict match-tier ordering (`exactPrefix` > `pinyinOrRomaji` > `typo` > `subsequence`)
            // and apply history frecency boosts only within the same tier.
            ranked = matches.sorted { lhs, rhs in
                if lhs.matchKind.tierRank != rhs.matchKind.tierRank {
                    return lhs.matchKind.tierRank > rhs.matchKind.tierRank
                }
                let lBoost = historyBoosts[Self.normalizedDedupeKey(for: lhs.insertText)]
                    ?? historyBoosts[Self.normalizedDedupeKey(for: lhs.displayName)]
                    ?? 0
                let rBoost = historyBoosts[Self.normalizedDedupeKey(for: rhs.insertText)]
                    ?? historyBoosts[Self.normalizedDedupeKey(for: rhs.displayName)]
                    ?? 0
                if abs(lBoost - rBoost) > 0.001 {
                    return lBoost > rBoost
                }
                if lhs.score != rhs.score { return lhs.score > rhs.score }
                return lhs.displayName.localizedStandardCompare(rhs.displayName) == .orderedAscending
            }
        }

        var results: [AutocompleteCandidate] = []
        for match in ranked.prefix(limit) {
            let (bs, insert, ghost) = computeTokenReplacement(
                typedToken: typedToken,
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

    /// Validates a history path token in O(1) against preloaded/cached directory entry sets
    /// without issuing synchronous disk I/O on `@MainActor` during `suggestAsync`.
    private func isHistoryPathValid(
        _ historyToken: String,
        typedToken: String,
        validEntryNames: Set<String>?,
        preloadedParentEntries: [String: Set<String>]?,
        workingDirectory: String
    ) -> Bool {
        guard let withoutTrailingSlash = Self.cleanHistoryPathToken(historyToken) else {
            return false
        }

        if withoutTrailingSlash == "/" || withoutTrailingSlash == "~"
            || withoutTrailingSlash == "." || withoutTrailingSlash == ".."
        {
            return true
        }

        // Fast path: check directly against the already-loaded target directory entry set.
        if let validEntryNames {
            let sameTargetDir: Bool = {
                if typedToken.contains("/") {
                    return true
                }
                return !withoutTrailingSlash.contains("/")
            }()
            if sameTargetDir {
                let leafName = (withoutTrailingSlash as NSString).lastPathComponent
                return validEntryNames.contains(leafName)
            }
        }

        guard let (parentPath, leafName) = Self.resolveCrossDirectoryParentAndLeaf(
            cleanedToken: withoutTrailingSlash,
            workingDirectory: workingDirectory
        ) else {
            return false
        }

        if let preloadedParentEntries {
            // `suggestAsync` preloaded all required parent directories off `@MainActor`.
            return preloadedParentEntries[parentPath]?.contains(leafName) ?? false
        }

        guard let parentEntries = PathResolver.cachedDirectoryEntryNames(for: parentPath) else {
            return false
        }
        return parentEntries.contains(leafName)
    }

    private nonisolated static func cleanHistoryPathToken(_ historyToken: String) -> String? {
        var stripped = historyToken
        if (stripped.hasPrefix("\"") && stripped.hasSuffix("\""))
            || (stripped.hasPrefix("'") && stripped.hasSuffix("'")),
            stripped.count >= 2
        {
            stripped = String(stripped.dropFirst().dropLast())
        } else if stripped.hasPrefix("\"") || stripped.hasPrefix("'") {
            stripped = String(stripped.dropFirst())
        }
        let unescaped = PathResolver.unescapeShellToken(stripped)
        let withoutTrailingSlash = (unescaped.count > 1 && unescaped.hasSuffix("/"))
            ? String(unescaped.dropLast())
            : unescaped
        return withoutTrailingSlash.isEmpty ? nil : withoutTrailingSlash
    }

    private nonisolated static func resolveCrossDirectoryParentAndLeaf(
        cleanedToken: String,
        workingDirectory: String
    ) -> (parentPath: String, leafName: String)? {
        let expanded: String
        if cleanedToken.hasPrefix("~/") {
            expanded = PathUtils.expandTilde(cleanedToken)
        } else if cleanedToken.hasPrefix("/") {
            expanded = cleanedToken
        } else {
            let normalizedCWD = PathUtils.normalize(workingDirectory)
            guard !normalizedCWD.isEmpty else { return nil }
            expanded = (normalizedCWD as NSString).appendingPathComponent(cleanedToken)
        }

        let url = URL(fileURLWithPath: expanded)
        let parentPath = PathUtils.normalize(url.deletingLastPathComponent().path)
        let leafName = url.lastPathComponent
        guard !parentPath.isEmpty, !leafName.isEmpty else { return nil }
        return (parentPath, leafName)
    }

    private nonisolated static func crossDirectoryHistoryParents(
        for historyTokens: [String],
        typedToken: String,
        workingDirectory: String
    ) -> Set<String> {
        var parents = Set<String>()
        for token in historyTokens where !token.hasPrefix("-") {
            guard let cleaned = cleanHistoryPathToken(token) else { continue }
            if cleaned == "/" || cleaned == "~" || cleaned == "." || cleaned == ".." {
                continue
            }
            if !typedToken.contains("/") && !cleaned.contains("/") {
                continue
            }
            if let (parentPath, _) = resolveCrossDirectoryParentAndLeaf(
                cleanedToken: cleaned,
                workingDirectory: workingDirectory
            ) {
                parents.insert(parentPath)
            }
        }
        return parents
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
        return (typedToken.count, resolvedInsert, nil)
    }

    private nonisolated static func normalizedDedupeKey(for raw: String) -> String {
        var key = PathResolver.unescapeShellToken(raw)
        if key.count > 1 && key.hasSuffix("/") {
            key.removeLast()
        }
        return key.lowercased()
    }
}
