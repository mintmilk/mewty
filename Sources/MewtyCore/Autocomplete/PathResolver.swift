import CoreFoundation
import Foundation
import os

public enum PathMatchKind: Equatable, Sendable {
    case exactPrefix
    case pinyinOrRomaji
    case subsequence
    case typo

    /// Explicit ranking tier so `exactPrefix` always outranks phonetic, typo, and subsequence matches.
    public var tierRank: Int {
        switch self {
        case .exactPrefix: 4
        case .pinyinOrRomaji: 3
        case .typo: 2
        case .subsequence: 1
        }
    }
}

public struct ResolvedPathMatch: Equatable, Sendable {
    public let displayName: String
    public let insertText: String
    public let isDirectory: Bool
    public let matchKind: PathMatchKind
    public let score: Int

    public init(
        displayName: String,
        insertText: String,
        isDirectory: Bool,
        matchKind: PathMatchKind,
        score: Int
    ) {
        self.displayName = displayName
        self.insertText = insertText
        self.isDirectory = isDirectory
        self.matchKind = matchKind
        self.score = score
    }
}

/// Resolves filesystem paths from literal prefixes, Chinese Pinyin (full & initials),
/// Japanese Romaji (via macOS CoreFoundation `CFStringTransform`), and typos (banded
/// Damerau-Levenshtein), powering Mewty's `Tab to Resolve Paths` and path candidate suggestions.
public enum PathResolver {
    private enum Policy {
        static let directoryCacheTTL: TimeInterval = 1.5
        static let maxCachedDirectories = 64
        static let maxEntriesPerDirectory = 2_000
        static let maxRomanizationGenerationSize = 1_024
    }

    private struct DirectoryEntry: Sendable {
        let name: String
        let isDirectory: Bool
    }

    private struct CachedDirectoryListing: Sendable {
        let entries: [DirectoryEntry]
        let entryNames: Set<String>
        let modificationDate: Date?
        let fetchedAt: Date
        var lastAccessedAt: Date
    }

    private struct DirectoryCacheState: Sendable {
        var listings: [String: CachedDirectoryListing] = [:]
    }

    private struct RomanizedText: Sendable {
        let joined: String
        let initials: String
    }

    private struct RomanizationCacheState: Sendable {
        var hot: [String: RomanizedText] = [:]
        var warm: [String: RomanizedText] = [:]
    }

    private struct ParsedPathToken: Sendable {
        let dirPath: String
        let displayPrefix: String
        let insertPrefix: String
        let query: String
        let quoteChar: Character?
    }

    private static let directoryCache = OSAllocatedUnfairLock(initialState: DirectoryCacheState())
    private static let romanizationCache = OSAllocatedUnfairLock(initialState: RomanizationCacheState())

    /// Shell metacharacters requiring backslash escaping in unquoted POSIX/zsh tokens.
    private static let shellMetacharacters: Set<Character> = [
        " ", "\t", "\n", "\\", "'", "\"",
        "(", ")", "[", "]", "{", "}",
        "$", "`", ";", "&", "|", "*", "?", "<", ">", "#", "!",
    ]

    public static func resolve(
        token rawToken: String,
        workingDirectory: String,
        allowFuzzyAndPhonetic: Bool = true,
        limit: Int = 8,
        cacheOnly: Bool = false
    ) -> [ResolvedPathMatch] {
        guard let parsed = parsePathToken(rawToken, workingDirectory: workingDirectory) else {
            return []
        }

        let includeHidden = parsed.query.hasPrefix(".")
        guard let listing = loadDirectoryListing(for: parsed.dirPath, cacheOnly: cacheOnly) else {
            return []
        }

        let mapped: [(name: String, isDir: Bool)] = listing.entries.compactMap { entry in
            if !includeHidden && entry.name.hasPrefix(".") {
                return nil
            }
            return (entry.name, entry.isDirectory)
        }

        return matchEntries(
            query: parsed.query,
            displayPrefix: parsed.displayPrefix,
            entries: mapped,
            allowFuzzyAndPhonetic: allowFuzzyAndPhonetic,
            limit: limit,
            insertPrefix: parsed.insertPrefix,
            quoteChar: parsed.quoteChar
        )
    }

    /// Returns the cached set of entry names (including hidden entries) in `directoryPath`,
    /// refreshing via the short-TTL + mtime-validated directory cache when needed.
    /// Pass `cacheOnly: true` on `@MainActor` to avoid any synchronous `stat()` or directory scan.
    public static func cachedDirectoryEntryNames(
        for directoryPath: String,
        cacheOnly: Bool = false
    ) -> Set<String>? {
        let normalized = PathUtils.normalize(directoryPath)
        guard !normalized.isEmpty else { return nil }
        return loadDirectoryListing(for: normalized, cacheOnly: cacheOnly)?.entryNames
    }

    /// Resolves the target directory on disk that `rawToken` refers to, returning `nil` if
    /// `workingDirectory` is empty for a relative token.
    public static func targetDirectoryPath(
        for rawToken: String,
        workingDirectory: String
    ) -> String? {
        parsePathToken(rawToken, workingDirectory: workingDirectory)?.dirPath
    }

    /// Clears internal directory and romanization caches.
    public static func invalidateCaches() {
        directoryCache.withLock { $0.listings.removeAll() }
        romanizationCache.withLock {
            $0.hot.removeAll()
            $0.warm.removeAll()
        }
    }

    /// Pure matching core exposed for deterministic unit testing without touching the filesystem.
    public static func matchEntries(
        query: String,
        displayPrefix: String = "",
        entries: [(name: String, isDir: Bool)],
        allowFuzzyAndPhonetic: Bool = true,
        limit: Int = 8,
        insertPrefix: String? = nil,
        quoteChar: Character? = nil
    ) -> [ResolvedPathMatch] {
        let queryLower = query.lowercased()
        let queryChars = Array(queryLower)
        let effectiveInsertPrefix = insertPrefix ?? displayPrefix
        var matches: [ResolvedPathMatch] = []

        for entry in entries {
            let name = entry.name
            let nameLower = name.lowercased()
            let fullInsert = formatInsertPath(
                insertPrefix: effectiveInsertPrefix,
                entryName: name,
                isDirectory: entry.isDir,
                quoteChar: quoteChar
            )
            let display = displayPrefix + name + (entry.isDir ? "/" : "")

            if queryLower.isEmpty {
                matches.append(
                    ResolvedPathMatch(
                        displayName: display,
                        insertText: fullInsert,
                        isDirectory: entry.isDir,
                        matchKind: .exactPrefix,
                        score: entry.isDir ? 90 : 80
                    )
                )
                continue
            }

            // 1. Literal prefix match (highest tier; bounded length penalty prevents score inversion)
            if nameLower.hasPrefix(queryLower) {
                let exactBonus = (nameLower == queryLower) ? 20 : 0
                let dirBonus = entry.isDir ? 15 : 0
                let lengthPenalty = min(80, max(0, name.count - query.count))
                matches.append(
                    ResolvedPathMatch(
                        displayName: display,
                        insertText: fullInsert,
                        isDirectory: entry.isDir,
                        matchKind: .exactPrefix,
                        score: 1_000 + dirBonus + exactBonus - lengthPenalty
                    )
                )
                continue
            }

            guard allowFuzzyAndPhonetic else { continue }

            // 2. Pinyin / Romaji phonetic match (for CJK / Kana / non-ASCII directory & file names)
            if containsNonASCII(name) {
                let phonetic = romanize(name)
                if phonetic.joined.hasPrefix(queryLower) || phonetic.initials.hasPrefix(queryLower) {
                    let exactBonus = (phonetic.joined == queryLower || phonetic.initials == queryLower) ? 40 : 0
                    let dirBonus = entry.isDir ? 15 : 0
                    matches.append(
                        ResolvedPathMatch(
                            displayName: display,
                            insertText: fullInsert,
                            isDirectory: entry.isDir,
                            matchKind: .pinyinOrRomaji,
                            score: 820 + exactBonus + dirBonus - min(40, phonetic.joined.count)
                        )
                    )
                    continue
                }
                // Handle common Japanese Hepburn/Kunrei variation (e.g. "tokyo" vs "toukyou")
                let collapsedPhonetic = phonetic.joined.replacingOccurrences(of: "ou", with: "o")
                let collapsedQuery = queryLower.replacingOccurrences(of: "ou", with: "o")
                if collapsedPhonetic.hasPrefix(collapsedQuery) {
                    matches.append(
                        ResolvedPathMatch(
                            displayName: display,
                            insertText: fullInsert,
                            isDirectory: entry.isDir,
                            matchKind: .pinyinOrRomaji,
                            score: 790 + (entry.isDir ? 15 : 0)
                        )
                    )
                    continue
                }
            }

            // 3. Typo tolerance via single-pass banded rolling 3-row Damerau-Levenshtein
            if queryChars.count >= 3 {
                let maxDistance = queryChars.count >= 6 ? 2 : 1
                if let typoResult = bandedPrefixDamerauLevenshtein(
                    query: queryChars,
                    target: nameLower,
                    maxDistance: maxDistance
                ) {
                    let fullBonus = typoResult.isFullMatch ? 12 : 0
                    let dirBonus = entry.isDir ? 12 : 0
                    let lengthPenalty = min(30, max(0, name.count - query.count))
                    matches.append(
                        ResolvedPathMatch(
                            displayName: display,
                            insertText: fullInsert,
                            isDirectory: entry.isDir,
                            matchKind: .typo,
                            score: 640 - typoResult.distance * 40 + fullBonus + dirBonus - lengthPenalty
                        )
                    )
                    continue
                }
            }

            // 4. Ordered subsequence match (e.g. `mwt` -> `Mewty`)
            if queryLower.count >= 2, isSubsequence(queryLower, of: nameLower) {
                matches.append(
                    ResolvedPathMatch(
                        displayName: display,
                        insertText: fullInsert,
                        isDirectory: entry.isDir,
                        matchKind: .subsequence,
                        score: 520 + (entry.isDir ? 10 : 0) - min(30, name.count)
                    )
                )
            }
        }

        // Strict structured comparator: `(tierRank, secondaryScore, displayName)` prevents score inversion.
        matches.sort { lhs, rhs in
            if lhs.matchKind.tierRank != rhs.matchKind.tierRank {
                return lhs.matchKind.tierRank > rhs.matchKind.tierRank
            }
            if lhs.score != rhs.score {
                return lhs.score > rhs.score
            }
            return lhs.displayName.localizedStandardCompare(rhs.displayName) == .orderedAscending
        }
        return Array(matches.prefix(limit))
    }

    /// Converts CJK / Kana text to lowercase ASCII Latin syllables + initials using CoreFoundation,
    /// backed by a thread-safe bounded 2-generation cache.
    public static func romanize(_ text: String) -> (joined: String, initials: String) {
        if let cached = romanizationCache.withLock({ state -> RomanizedText? in
            if let hit = state.hot[text] {
                return hit
            }
            if let warmHit = state.warm[text] {
                state.hot[text] = warmHit
                return warmHit
            }
            return nil
        }) {
            return (cached.joined, cached.initials)
        }

        let mutable = NSMutableString(string: text)
        CFStringTransform(mutable, nil, kCFStringTransformToLatin, false)
        CFStringTransform(mutable, nil, kCFStringTransformStripDiacritics, false)
        let ascii = (mutable as String).lowercased()

        let syllables = ascii
            .components(separatedBy: CharacterSet.alphanumerics.inverted)
            .filter { !$0.isEmpty }
        let joined = syllables.joined()
        let initials = String(syllables.compactMap(\.first))
        let result = RomanizedText(joined: joined, initials: initials)

        romanizationCache.withLock { state in
            if state.hot.count >= Policy.maxRomanizationGenerationSize {
                state.warm = state.hot
                state.hot.removeAll(keepingCapacity: true)
            }
            state.hot[text] = result
        }
        return (joined, initials)
    }

    /// Escapes POSIX/zsh shell metacharacters (including leading `~`) for unquoted insertion.
    public static func escapeForShell(_ name: String) -> String {
        let needsEscape = name.hasPrefix("~") || name.contains { shellMetacharacters.contains($0) }
        guard needsEscape else { return name }

        var escaped = ""
        escaped.reserveCapacity(name.count + 4)
        for (idx, ch) in name.enumerated() {
            if shellMetacharacters.contains(ch) || (idx == 0 && ch == "~") {
                escaped.append("\\")
            }
            escaped.append(ch)
        }
        return escaped
    }

    /// Removes shell backslash escapes from a raw unquoted token.
    public static func unescapeShellToken(_ raw: String) -> String {
        guard raw.contains("\\") else { return raw }
        var result = ""
        result.reserveCapacity(raw.count)
        var escaped = false
        for ch in raw {
            if escaped {
                result.append(ch)
                escaped = false
            } else if ch == "\\" {
                escaped = true
            } else {
                result.append(ch)
            }
        }
        if escaped {
            result.append("\\")
        }
        return result
    }

    // MARK: - Directory Listing Cache

    private static func loadDirectoryListing(
        for rawDirPath: String,
        cacheOnly: Bool = false
    ) -> CachedDirectoryListing? {
        let key = PathUtils.normalize(rawDirPath)
        guard !key.isEmpty else { return nil }

        let now = Date()
        if cacheOnly {
            return directoryCache.withLock { state -> CachedDirectoryListing? in
                guard var hit = state.listings[key],
                      now.timeIntervalSince(hit.fetchedAt) <= Policy.directoryCacheTTL
                else { return nil }
                hit.lastAccessedAt = now
                state.listings[key] = hit
                return hit
            }
        }

        let dirURL = URL(fileURLWithPath: key, isDirectory: true)
        let currentMtime = (try? dirURL.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate

        if let cached = directoryCache.withLock({ state -> CachedDirectoryListing? in
            guard var hit = state.listings[key] else { return nil }
            let withinTTL = now.timeIntervalSince(hit.fetchedAt) <= Policy.directoryCacheTTL
            let mtimeUnchanged = (hit.modificationDate == currentMtime)
            guard withinTTL && mtimeUnchanged else { return nil }
            hit.lastAccessedAt = now
            state.listings[key] = hit
            return hit
        }) {
            return cached
        }

        let fm = FileManager.default
        guard let urls = try? fm.contentsOfDirectory(
            at: dirURL,
            includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey],
            options: []
        ) else {
            directoryCache.withLock { _ = $0.listings.removeValue(forKey: key) }
            return nil
        }

        var entries: [DirectoryEntry] = []
        let cap = min(urls.count, Policy.maxEntriesPerDirectory)
        entries.reserveCapacity(cap)
        var entryNames = Set<String>(minimumCapacity: cap)

        for url in urls.prefix(Policy.maxEntriesPerDirectory) {
            let values = try? url.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
            var isDir = values?.isDirectory ?? false
            if values?.isSymbolicLink == true {
                var targetIsDir: ObjCBool = false
                if fm.fileExists(atPath: url.path, isDirectory: &targetIsDir) {
                    isDir = targetIsDir.boolValue
                }
            }
            let name = url.lastPathComponent
            entries.append(DirectoryEntry(name: name, isDirectory: isDir))
            entryNames.insert(name)
        }

        let listing = CachedDirectoryListing(
            entries: entries,
            entryNames: entryNames,
            modificationDate: currentMtime,
            fetchedAt: now,
            lastAccessedAt: now
        )

        directoryCache.withLock { state in
            state.listings[key] = listing
            if state.listings.count > Policy.maxCachedDirectories {
                if let oldestKey = state.listings.min(by: { $0.value.lastAccessedAt < $1.value.lastAccessedAt })?.key {
                    state.listings.removeValue(forKey: oldestKey)
                }
            }
        }
        return listing
    }

    // MARK: - Path Token Parsing & Formatting Helpers

    private static func parsePathToken(
        _ rawToken: String,
        workingDirectory: String
    ) -> ParsedPathToken? {
        let normalizedCWD = PathUtils.normalize(workingDirectory)
        let homeURL = FileManager.default.homeDirectoryForCurrentUser

        // Detect an opening quote (e.g. `cd "My Fol` or `cd 'My Fol`).
        var quoteChar: Character?
        var body = rawToken
        if let first = rawToken.first, first == "\"" || first == "'" {
            quoteChar = first
            body = String(rawToken.dropFirst())
            // If user already closed the quote with a matching trailing quote, strip it for matching.
            if body.last == first {
                body.removeLast()
            }
        }

        if body.isEmpty {
            guard !normalizedCWD.isEmpty else { return nil }
            let insertPrefix = quoteChar.map(String.init) ?? ""
            return ParsedPathToken(
                dirPath: normalizedCWD,
                displayPrefix: "",
                insertPrefix: insertPrefix,
                query: "",
                quoteChar: quoteChar
            )
        }

        // Find the last unescaped `/` inside `body` so `My\ Folder/sub` preserves `My\ Folder/`.
        if let lastSlash = lastUnescapedSlashIndex(in: body, quoteChar: quoteChar) {
            let rawPrefix = String(body[...lastSlash])
            let rawQuery = String(body[body.index(after: lastSlash)...])

            let unescapedPrefix = unescapeForQuote(rawPrefix, quoteChar: quoteChar)
            let unescapedQuery = unescapeForQuote(rawQuery, quoteChar: quoteChar)

            let expandedDir: String
            if unescapedPrefix.hasPrefix("~/") {
                expandedDir = PathUtils.expandTilde(unescapedPrefix, homeDirectory: homeURL)
            } else if unescapedPrefix.hasPrefix("/") {
                expandedDir = unescapedPrefix
            } else {
                guard !normalizedCWD.isEmpty else { return nil }
                expandedDir = (normalizedCWD as NSString).appendingPathComponent(unescapedPrefix)
            }

            let insertPrefix = (quoteChar.map(String.init) ?? "") + rawPrefix
            return ParsedPathToken(
                dirPath: PathUtils.normalize(expandedDir),
                displayPrefix: unescapedPrefix,
                insertPrefix: insertPrefix,
                query: unescapedQuery,
                quoteChar: quoteChar
            )
        }

        if quoteChar == nil, body == "~" {
            return ParsedPathToken(
                dirPath: PathUtils.normalize(homeURL.path),
                displayPrefix: "~/",
                insertPrefix: "~/",
                query: "",
                quoteChar: nil
            )
        }

        guard !normalizedCWD.isEmpty else { return nil }
        let unescapedQuery = unescapeForQuote(body, quoteChar: quoteChar)
        let insertPrefix = quoteChar.map(String.init) ?? ""
        return ParsedPathToken(
            dirPath: normalizedCWD,
            displayPrefix: "",
            insertPrefix: insertPrefix,
            query: unescapedQuery,
            quoteChar: quoteChar
        )
    }

    private static func lastUnescapedSlashIndex(in text: String, quoteChar: Character?) -> String.Index? {
        if quoteChar == "'" {
            return text.lastIndex(of: "/")
        }
        var lastSlash: String.Index?
        var escaped = false
        var idx = text.startIndex
        while idx < text.endIndex {
            let ch = text[idx]
            if escaped {
                escaped = false
            } else if ch == "\\" {
                escaped = true
            } else if ch == "/" {
                lastSlash = idx
            }
            idx = text.index(after: idx)
        }
        return lastSlash
    }

    private static func unescapeForQuote(_ text: String, quoteChar: Character?) -> String {
        switch quoteChar {
        case "'":
            return text
        case "\"":
            guard text.contains("\\") else { return text }
            var result = ""
            result.reserveCapacity(text.count)
            var idx = text.startIndex
            while idx < text.endIndex {
                let ch = text[idx]
                if ch == "\\" {
                    let next = text.index(after: idx)
                    if next < text.endIndex {
                        let nextCh = text[next]
                        if nextCh == "\"" || nextCh == "\\" || nextCh == "$" || nextCh == "`" {
                            result.append(nextCh)
                            idx = text.index(after: next)
                            continue
                        }
                    }
                }
                result.append(ch)
                idx = text.index(after: idx)
            }
            return result
        default:
            return unescapeShellToken(text)
        }
    }

    private static func formatInsertPath(
        insertPrefix: String,
        entryName: String,
        isDirectory: Bool,
        quoteChar: Character?
    ) -> String {
        let trailingSlash = isDirectory ? "/" : ""
        guard let quoteChar else {
            return insertPrefix + escapeForShell(entryName) + trailingSlash
        }

        let formattedName: String
        if quoteChar == "\"" {
            var escaped = ""
            escaped.reserveCapacity(entryName.count)
            for ch in entryName {
                if ch == "\"" || ch == "\\" || ch == "$" || ch == "`" {
                    escaped.append("\\")
                }
                escaped.append(ch)
            }
            formattedName = escaped
        } else {
            // Single-quoted shell string: embed literal `'` as `'\''`.
            formattedName = entryName.replacingOccurrences(of: "'", with: "'\\''")
        }

        // Leave opening quote open for directories so nested path completion can continue;
        // close the quote cleanly for leaf files.
        let closingQuote = isDirectory ? "" : String(quoteChar)
        return insertPrefix + formattedName + trailingSlash + closingQuote
    }

    // MARK: - String Matching & Banded Damerau-Levenshtein

    private static func containsNonASCII(_ s: String) -> Bool {
        s.unicodeScalars.contains { !$0.isASCII }
    }

    private static func isSubsequence(_ needle: String, of haystack: String) -> Bool {
        var needleIndex = needle.startIndex
        for ch in haystack {
            if ch == needle[needleIndex] {
                needleIndex = needle.index(after: needleIndex)
                if needleIndex == needle.endIndex {
                    return true
                }
            }
        }
        return false
    }

    /// Single-pass banded rolling 3-row Optimal String Alignment (Damerau-Levenshtein) distance.
    /// Simultaneously evaluates all target prefixes of length `max(1, q - maxDistance) ... min(n, q + maxDistance)`
    /// as well as full-string match, with early row-minimum pruning.
    private static func bandedPrefixDamerauLevenshtein(
        query a: [Character],
        target: String,
        maxDistance: Int
    ) -> (distance: Int, isFullMatch: Bool)? {
        let m = a.count
        guard m > 0, maxDistance >= 0 else { return nil }

        // Only up to `m + maxDistance` prefix characters of `target` can ever be within `maxDistance`.
        let kMax = m + maxDistance
        var b: [Character] = []
        b.reserveCapacity(min(target.count, kMax))
        var targetTotalCount = 0
        for ch in target {
            targetTotalCount += 1
            if b.count < kMax {
                b.append(ch)
            }
        }

        let k = b.count
        let minPrefixLen = max(1, m - maxDistance)
        guard k >= minPrefixLen else { return nil }

        let inf = maxDistance + 1
        var prev2 = [Int](repeating: inf, count: k + 1)
        var prev1 = [Int](repeating: inf, count: k + 1)
        var curr = [Int](repeating: inf, count: k + 1)

        let initLimit = min(k, maxDistance)
        for j in 0 ... initLimit {
            prev1[j] = j
        }

        for i in 1 ... m {
            let jStart = max(1, i - maxDistance)
            let jEnd = min(k, i + maxDistance)

            curr[0] = (i <= maxDistance) ? i : inf
            if jStart > 1 {
                curr[jStart - 1] = inf
            }
            if jEnd < k {
                curr[jEnd + 1] = inf
            }
            if jEnd + 2 <= k {
                curr[jEnd + 2] = inf
            }

            var rowMin = curr[0]
            let ai = a[i - 1]

            if jStart <= jEnd {
                for j in jStart ... jEnd {
                    let cost = (ai == b[j - 1]) ? 0 : 1
                    var best = min(
                        prev1[j] + 1,
                        curr[j - 1] + 1,
                        prev1[j - 1] + cost
                    )
                    if i > 1 && j > 1 && ai == b[j - 2] && a[i - 2] == b[j - 1] {
                        best = min(best, prev2[j - 2] + 1)
                    }
                    curr[j] = best
                    if best < rowMin {
                        rowMin = best
                    }
                }
            }

            // Early prune: in Optimal String Alignment, once every cell in row `i` exceeds
            // `maxDistance`, no subsequent row (even via transposition) can drop back <= `maxDistance`.
            if rowMin > maxDistance {
                return nil
            }

            // Rotate rolling rows without allocating.
            swap(&prev2, &prev1)
            swap(&prev1, &curr)
        }

        // `prev1` now holds row `m`. Scan valid prefix lengths `[minPrefixLen ... k]`.
        var bestDist = inf
        for j in minPrefixLen ... k {
            if prev1[j] < bestDist {
                bestDist = prev1[j]
            }
        }
        guard bestDist <= maxDistance else { return nil }

        let isFullMatch = (targetTotalCount <= k && prev1[targetTotalCount] == bestDist)
        return (bestDist, isFullMatch)
    }
}
