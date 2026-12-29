import Foundation

/// Finds a session's log for agents that keep one directory of `.jsonl` files per project.
enum TranscriptFileSearch {
    private static let maxAge: TimeInterval = 60 * 60 * 24 * 7

    /// - Parameter projectDirectory: Where the agent keeps the logs of a working directory.
    static func find(for context: TranscriptDiscoveryContext, in projectDirectory: (String) -> URL) -> URL? {
        let sessionID = context.sessionID?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let oldest = max(
            context.isResuming ? .distantPast : Date().addingTimeInterval(-maxAge),
            context.minimumModificationDate ?? .distantPast
        )
        let excluded = Set(context.excludedTranscriptPaths.map { PathUtils.canonicalPath($0) }.filter { !$0.isEmpty })

        for workingDirectory in spellings(of: context.workingDirectory) {
            let directory = projectDirectory(workingDirectory)
            if !sessionID.isEmpty, let exact = transcript(of: sessionID, in: directory, excluding: excluded) {
                return exact
            }
            // The agent was told which session to write and has not begun it, so no other log is its own.
            if !sessionID.isEmpty, !context.isResuming { continue }
            if let newest = newestTranscript(
                in: directory,
                modifiedSince: oldest,
                createdSince: context.minimumCreationDate,
                excluding: excluded
            ) {
                return newest
            }
        }
        return nil
    }

    /// The agent may have named the project after the path as given or with its links resolved.
    private static func spellings(of workingDirectory: String) -> [String] {
        let normalized = PathUtils.normalize(workingDirectory)
        let canonical = PathUtils.canonicalPath(workingDirectory)
        if canonical.isEmpty || canonical == normalized {
            return normalized.isEmpty ? [] : [normalized]
        }
        return [canonical, normalized]
    }

    private static func transcript(of sessionID: String, in directory: URL, excluding excluded: Set<String>) -> URL? {
        guard !sessionID.contains("/"), !sessionID.contains("..") else { return nil }

        let direct = directory.appendingPathComponent("\(sessionID).jsonl")
        var isDirectory: ObjCBool = false
        if FileManager.default.fileExists(atPath: direct.path, isDirectory: &isDirectory),
           !isDirectory.boolValue, !isExcluded(direct, by: excluded)
        {
            return direct
        }

        return candidates(in: directory, excluding: excluded).filter { file in
            let name = file.url.deletingPathExtension().lastPathComponent
            return name == sessionID
                || name.hasSuffix("-\(sessionID)")
                || name.hasSuffix("_\(sessionID)")
                || name.contains("-\(sessionID)-")
                || name.contains("_\(sessionID)_")
        }.max { ($0.modified ?? .distantPast) < ($1.modified ?? .distantPast) }?.url
    }

    private static func newestTranscript(
        in directory: URL,
        modifiedSince oldest: Date,
        createdSince oldestCreation: Date?,
        excluding excluded: Set<String>
    ) -> URL? {
        candidates(in: directory, excluding: excluded).filter { file in
            guard let modified = file.modified, modified >= oldest else { return false }
            guard let oldestCreation, let created = file.created else { return true }
            return created >= oldestCreation
        }.max { ($0.modified ?? .distantPast) < ($1.modified ?? .distantPast) }?.url
    }

    private struct Candidate {
        let url: URL
        let modified: Date?
        let created: Date?
    }

    private static func candidates(in directory: URL, excluding excluded: Set<String>) -> [Candidate] {
        let keys: Set<URLResourceKey> = [.contentModificationDateKey, .creationDateKey, .isRegularFileKey]
        let files = try? FileManager.default.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: Array(keys),
            options: [.skipsHiddenFiles]
        )
        return (files ?? []).compactMap { url in
            // Claude Code used to keep the logs of subagents here too.
            guard url.pathExtension == "jsonl", !url.lastPathComponent.hasPrefix("agent-"),
                  !isExcluded(url, by: excluded),
                  let values = try? url.resourceValues(forKeys: keys), values.isRegularFile == true
            else { return nil }
            return Candidate(url: url, modified: values.contentModificationDate, created: values.creationDate)
        }
    }

    private static func isExcluded(_ url: URL, by excluded: Set<String>) -> Bool {
        !excluded.isEmpty && excluded.contains(PathUtils.canonicalPath(url.path))
    }
}
