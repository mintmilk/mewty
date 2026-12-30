import Foundation

/// Finds a session's log for agents that keep one directory of `.jsonl` files per project.
enum TranscriptFileSearch {
    private static let maxAge: TimeInterval = 60 * 60 * 24 * 7

    /// - Parameter projectDirectory: Where the agent keeps the logs of a working directory.
    static func find(for context: TranscriptDiscoveryContext, in projectDirectory: (String) -> URL) -> URL? {
        let sessionID = context.sessionID?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let filter = TranscriptFilter(context, maxAge: maxAge)
        let spellings = PathUtils.spellings(of: context.workingDirectory)

        // Exact session IDs may recover a file this tab previously left (`retiredTranscriptPaths`),
        // must never steal one occupied by another tab/process, and must NEVER fall back to
        // heuristic guessing when missing or occupied.
        if !sessionID.isEmpty, context.isExactSessionID {
            for workingDirectory in spellings {
                let directory = projectDirectory(workingDirectory)
                if let exact = transcript(of: sessionID, in: directory, filter: filter) {
                    return exact
                }
            }
            return nil
        }

        // Heuristic directory + time lookup for requests without an exact identity (or search terms).
        for workingDirectory in spellings {
            let directory = projectDirectory(workingDirectory)
            if !sessionID.isEmpty,
               let exact = transcript(of: sessionID, in: directory, filter: filter),
               !filter.isExcludedFromHeuristic(exact)
            {
                return exact
            }
            let newest = logs(in: directory)
                .compactMap { url in filter.modificationDate(of: url).map { (url: url, modified: $0) } }
                .max { $0.modified < $1.modified }
            if let newest {
                return newest.url
            }
        }
        return nil
    }

    private static func transcript(of sessionID: String, in directory: URL, filter: TranscriptFilter) -> URL? {
        guard !sessionID.contains("/"), !sessionID.contains("..") else { return nil }

        let direct = directory.appendingPathComponent("\(sessionID).jsonl")
        var isDirectory: ObjCBool = false
        if FileManager.default.fileExists(atPath: direct.path, isDirectory: &isDirectory),
           !isDirectory.boolValue, !filter.isOccupied(direct)
        {
            return direct
        }

        return logs(in: directory).filter { url in
            let name = url.deletingPathExtension().lastPathComponent
            let isNamedAfterSession = name == sessionID
                || name.hasSuffix("-\(sessionID)")
                || name.contains("-\(sessionID)-")
                // Pi names a log `<time>_<id>` and accepts the beginning of the ID.
                || name.contains("_\(sessionID)")
            return isNamedAfterSession && TranscriptFilter.dates(of: url) != nil && !filter.isOccupied(url)
        }.max { modified($0) < modified($1) }
    }

    private static func modified(_ url: URL) -> Date {
        TranscriptFilter.dates(of: url)?.modified ?? .distantPast
    }

    private static func logs(in directory: URL) -> [URL] {
        let files = try? FileManager.default.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: Array(TranscriptFilter.resourceKeys),
            options: [.skipsHiddenFiles]
        )
        // Claude Code used to keep the logs of subagents here too.
        return (files ?? []).filter { $0.pathExtension == "jsonl" && !$0.lastPathComponent.hasPrefix("agent-") }
    }
}

/// Decides which logs may be attached, separating paths currently occupied by another tab or
/// process from paths this tab previously left (forbidden only for heuristic time-based guessing).
struct TranscriptFilter {
    static let resourceKeys: Set<URLResourceKey> = [.contentModificationDateKey, .creationDateKey, .isRegularFileKey]

    let oldestModification: Date
    private let oldestCreation: Date?
    private var occupied: Set<String>
    private var retired: Set<String>

    /// - Parameter maxAge: How long ago a log may have been written, unless an older session is resumed.
    init(_ context: TranscriptDiscoveryContext, maxAge: TimeInterval) {
        oldestModification = max(
            context.isResuming ? .distantPast : Date().addingTimeInterval(-maxAge),
            context.minimumModificationDate ?? .distantPast
        )
        oldestCreation = context.minimumCreationDate
        occupied = Set(context.occupiedTranscriptPaths.map { PathUtils.canonicalPath($0) }.filter { !$0.isEmpty })
        retired = Set(context.retiredTranscriptPaths.map { PathUtils.canonicalPath($0) }.filter { !$0.isEmpty })
    }

    mutating func excludeOccupied(_ logs: some Sequence<URL>) {
        occupied.formUnion(logs.map { PathUtils.canonicalPath($0.path) }.filter { !$0.isEmpty })
    }

    /// Whether another tab or another running agent process currently owns `url`.
    func isOccupied(_ url: URL) -> Bool {
        !occupied.isEmpty && occupied.contains(PathUtils.canonicalPath(url.path))
    }

    /// Whether `url` is forbidden for heuristic directory+time guessing (occupied elsewhere OR retired by this tab).
    func isExcludedFromHeuristic(_ url: URL) -> Bool {
        let canonical = PathUtils.canonicalPath(url.path)
        guard !canonical.isEmpty else { return true }
        return occupied.contains(canonical) || retired.contains(canonical)
    }

    /// When a log was last written, or `nil` if it cannot be matched heuristically.
    func modificationDate(of url: URL) -> Date? {
        guard !isExcludedFromHeuristic(url), let dates = Self.dates(of: url),
              let modified = dates.modified, modified >= oldestModification
        else { return nil }
        if let oldestCreation, let created = dates.created, created < oldestCreation {
            return nil
        }
        return modified
    }

    /// Returns `nil` for anything but a file.
    static func dates(of url: URL) -> (modified: Date?, created: Date?)? {
        guard let values = try? url.resourceValues(forKeys: resourceKeys), values.isRegularFile == true else { return nil }
        return (values.contentModificationDate, values.creationDate)
    }
}
