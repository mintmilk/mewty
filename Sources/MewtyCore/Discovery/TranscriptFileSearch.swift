import Foundation

/// Finds a session's log for agents that keep one directory of `.jsonl` files per project.
enum TranscriptFileSearch {
    private static let maxAge: TimeInterval = 60 * 60 * 24 * 7

    /// - Parameter projectDirectory: Where the agent keeps the logs of a working directory.
    static func find(for context: TranscriptDiscoveryContext, in projectDirectory: (String) -> URL) -> URL? {
        let sessionID = context.sessionID?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let filter = TranscriptFilter(context, maxAge: maxAge)

        // The agent may have named the project after either spelling.
        for workingDirectory in PathUtils.spellings(of: context.workingDirectory) {
            let directory = projectDirectory(workingDirectory)
            if !sessionID.isEmpty, let exact = transcript(of: sessionID, in: directory, filter: filter) {
                return exact
            }
            // The agent was told which session to write and has not begun it, so no other log is its own.
            if !sessionID.isEmpty, !context.isResuming { continue }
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
           !isDirectory.boolValue, !filter.excludes(direct)
        {
            return direct
        }

        return logs(in: directory).filter { url in
            let name = url.deletingPathExtension().lastPathComponent
            let isNamedAfterSession = name == sessionID
                || name.hasSuffix("-\(sessionID)")
                || name.hasSuffix("_\(sessionID)")
                || name.contains("-\(sessionID)-")
                || name.contains("_\(sessionID)_")
            return isNamedAfterSession && TranscriptFilter.dates(of: url) != nil && !filter.excludes(url)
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

/// Which logs may be the one that is searched for, going by their age and by who else has them.
struct TranscriptFilter {
    static let resourceKeys: Set<URLResourceKey> = [.contentModificationDateKey, .creationDateKey, .isRegularFileKey]

    let oldestModification: Date
    private let oldestCreation: Date?
    private var excluded: Set<String>

    /// - Parameter maxAge: How long ago a log may have been written, unless an older session is resumed.
    init(_ context: TranscriptDiscoveryContext, maxAge: TimeInterval) {
        oldestModification = max(
            context.isResuming ? .distantPast : Date().addingTimeInterval(-maxAge),
            context.minimumModificationDate ?? .distantPast
        )
        oldestCreation = context.minimumCreationDate
        excluded = Set(context.excludedTranscriptPaths.map { PathUtils.canonicalPath($0) }.filter { !$0.isEmpty })
    }

    mutating func exclude(_ logs: some Sequence<URL>) {
        excluded.formUnion(logs.map { PathUtils.canonicalPath($0.path) })
    }

    func excludes(_ url: URL) -> Bool {
        !excluded.isEmpty && excluded.contains(PathUtils.canonicalPath(url.path))
    }

    /// When a log was last written, or `nil` if it cannot be the one.
    func modificationDate(of url: URL) -> Date? {
        guard !excludes(url), let dates = Self.dates(of: url),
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
