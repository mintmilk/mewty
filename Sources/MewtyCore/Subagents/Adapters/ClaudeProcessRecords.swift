import Foundation

/// The files Claude Code keeps about its running processes, `<config>/sessions/<pid>.json`. Each
/// says which session a process is on, also after `/clear`, `/resume`, or a fork, and is deleted
/// when the process exits.
struct ClaudeProcessRecords: Sendable {
    struct Record: Equatable {
        let sessionID: String
        let workingDirectory: String?
        let filePath: String?

        init(sessionID: String, workingDirectory: String?, filePath: String? = nil) {
            self.sessionID = sessionID
            self.workingDirectory = workingDirectory
            self.filePath = filePath
        }
    }

    struct ProcessTable: Sendable {
        /// `nil` if there is no such process.
        let startTime: @Sendable (pid_t) -> Date?
        let children: @Sendable (pid_t) -> [pid_t]

        static let live = ProcessTable(
            startTime: { ProcessInspector.basicInfo(pid: $0)?.startTime },
            children: { ProcessInspector.childPIDs(of: $0) }
        )
    }

    private static let maxFileBytes = 64 * 1024
    /// `npx` runs Claude Code through a shell.
    private static let maxLauncherDepth = 3
    private static let clockTolerance: TimeInterval = 2

    let configDirectory: URL
    let processes: ProcessTable

    private var directory: URL {
        configDirectory.appendingPathComponent("sessions", isDirectory: true)
    }

    /// - Parameter pid: Claude Code itself or what launched it.
    func record(ofAgent pid: pid_t) -> Record? {
        if let record = record(ofProcess: pid) { return record }
        for descendant in descendants(of: pid) {
            if let record = record(ofProcess: descendant) { return record }
        }
        return nil
    }

    func recordsOfOthers(than pid: pid_t) -> [Record] {
        let own = Set(descendants(of: pid) + [pid])
        let names = (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []
        return names.compactMap { name in
            guard name.hasSuffix(".json"), let other = pid_t(name.dropLast(5)), !own.contains(other) else {
                return nil
            }
            return record(ofProcess: other)
        }
    }

    private func record(ofProcess pid: pid_t) -> Record? {
        let path = directory.appendingPathComponent("\(pid).json").path
        guard let file = POSIXFileReader.readBounded(atPath: path, maxBytes: Self.maxFileBytes), !file.exceededLimit,
              let object = try? JSONSerialization.jsonObject(with: file.data) as? [String: Any],
              let sessionID = AdapterJSON.string(object["sessionId"]),
              !sessionID.contains("/"), !sessionID.contains(".."),
              // A crash leaves the file behind, and another process may have got the same ID since.
              let recordedAt = AdapterJSON.parseTimestamp(object["startedAt"]),
              let startedAt = processes.startTime(pid),
              recordedAt >= startedAt.addingTimeInterval(-Self.clockTolerance)
        else { return nil }
        return Record(
            sessionID: sessionID,
            workingDirectory: AdapterJSON.pathString(object["cwd"]),
            filePath: path
        )
    }

    /// Expected path of the session record file for `pid` (even before Claude writes it).
    func expectedRecordPath(forProcess pid: pid_t) -> String {
        directory.appendingPathComponent("\(pid).json").path
    }

    /// Nearest first.
    private func descendants(of pid: pid_t) -> [pid_t] {
        var descendants: [pid_t] = []
        var generation = [pid]
        for _ in 0 ..< Self.maxLauncherDepth {
            generation = generation.flatMap(processes.children)
            descendants += generation
        }
        return descendants
    }
}
