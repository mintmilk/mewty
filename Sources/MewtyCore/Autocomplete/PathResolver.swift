import CoreFoundation
import Foundation

public enum PathMatchKind: Equatable, Sendable {
    case exactPrefix
    case pinyinOrRomaji
    case subsequence
    case typo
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
/// Japanese Romaji (via macOS CoreFoundation `CFStringTransform`), and typos (Levenshtein),
/// powering Otty's `Tab to Resolve Paths` and path candidate suggestions.
public enum PathResolver {
    public static func resolve(
        token rawToken: String,
        workingDirectory: String,
        allowFuzzyAndPhonetic: Bool = true,
        limit: Int = 8
    ) -> [ResolvedPathMatch] {
        let token = rawToken.replacingOccurrences(of: "\\ ", with: " ")
        let (dirPrefix, displayPrefix, query) = splitPathToken(token, workingDirectory: workingDirectory)

        let dirURL = URL(fileURLWithPath: dirPrefix, isDirectory: true)
        guard let entries = try? FileManager.default.contentsOfDirectory(
            at: dirURL,
            includingPropertiesForKeys: [.isDirectoryKey],
            options: query.hasPrefix(".") ? [] : [.skipsHiddenFiles]
        ) else {
            return []
        }

        let mapped: [(name: String, isDir: Bool)] = entries.map { url in
            let isDir = (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) ?? false
            return (url.lastPathComponent, isDir)
        }

        return matchEntries(
            query: query,
            displayPrefix: displayPrefix,
            entries: mapped,
            allowFuzzyAndPhonetic: allowFuzzyAndPhonetic,
            limit: limit
        )
    }

    /// Pure matching core exposed for deterministic unit testing without touching the filesystem.
    public static func matchEntries(
        query: String,
        displayPrefix: String = "",
        entries: [(name: String, isDir: Bool)],
        allowFuzzyAndPhonetic: Bool = true,
        limit: Int = 8
    ) -> [ResolvedPathMatch] {
        let queryLower = query.lowercased()
        var matches: [ResolvedPathMatch] = []

        for entry in entries {
            let name = entry.name
            let nameLower = name.lowercased()
            let escaped = escapeForShell(name) + (entry.isDir ? "/" : "")
            let fullInsert = displayPrefix + escaped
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

            // 1. Literal prefix match (highest priority)
            if nameLower.hasPrefix(queryLower) {
                let exactBonus = (nameLower == queryLower) ? 10 : 0
                let dirBonus = entry.isDir ? 15 : 0
                matches.append(
                    ResolvedPathMatch(
                        displayName: display,
                        insertText: fullInsert,
                        isDirectory: entry.isDir,
                        matchKind: .exactPrefix,
                        score: 1000 + dirBonus + exactBonus - max(0, name.count - query.count)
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

            // 3. Typo tolerance via bounded Levenshtein distance on prefix/full name
            if queryLower.count >= 3 {
                let maxDistance = queryLower.count >= 6 ? 2 : 1
                let compareTarget = String(nameLower.prefix(min(nameLower.count, queryLower.count + maxDistance)))
                let dist = levenshtein(queryLower, compareTarget)
                let fullDist = levenshtein(queryLower, nameLower)
                let bestDist = min(dist, fullDist)
                if bestDist <= maxDistance {
                    matches.append(
                        ResolvedPathMatch(
                            displayName: display,
                            insertText: fullInsert,
                            isDirectory: entry.isDir,
                            matchKind: .typo,
                            score: 640 - bestDist * 40 + (entry.isDir ? 12 : 0)
                        )
                    )
                    continue
                }
            }

            // 4. Ordered subsequence match (e.g. `wsp` -> `Mewty`)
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

        matches.sort { lhs, rhs in
            if lhs.score != rhs.score { return lhs.score > rhs.score }
            return lhs.displayName.localizedStandardCompare(rhs.displayName) == .orderedAscending
        }
        return Array(matches.prefix(limit))
    }

    /// Converts CJK / Kana text to lowercase ASCII Latin syllables + initials using CoreFoundation.
    public static func romanize(_ text: String) -> (joined: String, initials: String) {
        let mutable = NSMutableString(string: text)
        CFStringTransform(mutable, nil, kCFStringTransformToLatin, false)
        CFStringTransform(mutable, nil, kCFStringTransformStripDiacritics, false)
        let ascii = (mutable as String).lowercased()

        let syllables = ascii
            .components(separatedBy: CharacterSet.alphanumerics.inverted)
            .filter { !$0.isEmpty }
        let joined = syllables.joined()
        let initials = String(syllables.compactMap(\.first))
        return (joined, initials)
    }

    // MARK: - Helpers

    private static func splitPathToken(
        _ token: String,
        workingDirectory: String
    ) -> (dirPath: String, displayPrefix: String, query: String) {
        if token.isEmpty {
            return (workingDirectory, "", "")
        }

        let home = NSHomeDirectory()
        if let lastSlash = token.lastIndex(of: "/") {
            let prefixInclusive = String(token[...lastSlash])
            let query = String(token[token.index(after: lastSlash)...])

            let expandedDir: String
            if prefixInclusive.hasPrefix("~/") {
                expandedDir = home + String(prefixInclusive.dropFirst())
            } else if prefixInclusive.hasPrefix("/") {
                expandedDir = prefixInclusive
            } else {
                expandedDir = (workingDirectory as NSString).appendingPathComponent(prefixInclusive)
            }
            return (expandedDir, prefixInclusive, query)
        }

        if token == "~" {
            return (home, "~/", "")
        }

        return (workingDirectory, "", token)
    }

    private static func containsNonASCII(_ s: String) -> Bool {
        s.unicodeScalars.contains { !$0.isASCII }
    }

    private static func escapeForShell(_ name: String) -> String {
        name.replacingOccurrences(of: " ", with: "\\ ")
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

    /// Damerau-Levenshtein (optimal string alignment) distance so adjacent key
    /// transpositions like `wsip` -> `mewty` count as a single typo (distance 1).
    private static func levenshtein(_ lhs: String, _ rhs: String) -> Int {
        let a = Array(lhs)
        let b = Array(rhs)
        if a.isEmpty { return b.count }
        if b.isEmpty { return a.count }

        var d = Array(repeating: Array(repeating: 0, count: b.count + 1), count: a.count + 1)
        for i in 0 ... a.count { d[i][0] = i }
        for j in 0 ... b.count { d[0][j] = j }

        for i in 1 ... a.count {
            for j in 1 ... b.count {
                let cost = a[i - 1] == b[j - 1] ? 0 : 1
                var best = min(
                    d[i - 1][j] + 1,
                    d[i][j - 1] + 1,
                    d[i - 1][j - 1] + cost
                )
                if i > 1 && j > 1 && a[i - 1] == b[j - 2] && a[i - 2] == b[j - 1] {
                    best = min(best, d[i - 2][j - 2] + 1)
                }
                d[i][j] = best
            }
        }
        return d[a.count][b.count]
    }
}
