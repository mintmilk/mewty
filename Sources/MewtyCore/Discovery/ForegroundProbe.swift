import Darwin
import Foundation

/// One look at what runs in the foreground of a tab, where, and which log it writes. Reads the disk
/// and the process table, so run it off the main thread.
struct ForegroundProbe: Sendable {
    struct Result: Sendable {
        /// `nil` if nothing is running.
        let inspection: ForegroundInspection?
        let isWatchedAgentAlive: Bool
        let workingDirectory: String?
        let project: ProjectInfo?
        let discoveredTranscriptPath: String?
        /// `true` when `discoveredTranscriptPath` was matched by an exact session ID rather than
        /// directory/time heuristics (allows recovering a path this tab previously retired).
        var discoveredTranscriptIsExact: Bool = false
        let didAttemptTranscriptDiscovery: Bool
        var currentTranscript: CurrentTranscript = .unknown
        /// Optional path to a process-owned session record file (e.g. Claude `sessions/<pid>.json`)
        /// watched via `kqueue` for zero-polling `/clear` and `/resume` detection.
        var sessionRecordWatchPath: String? = nil
        /// Monotonic conversation epoch captured before probing so stale async results are rejected.
        var probeEpoch: UInt64? = nil
        var isWatchedSSHAlive: Bool = false
        var probedForegroundPID: pid_t? = nil
    }

    let foregroundPID: pid_t
    let watchedPID: pid_t?
    var watchedSSHPID: pid_t? = nil
    let currentWorkingDirectory: String
    let settings: MewtySettingsValues
    let findsTranscript: Bool
    /// Paths currently claimed by other open tabs.
    let occupiedTranscriptPaths: Set<String>
    /// Paths this tab previously left (forbidden only for heuristic guessing).
    let retiredTranscriptPaths: Set<String>
    let sessionCreatedAt: Date
    let existingAgentStartTime: Date?
    let existingIsResuming: Bool
    let existingSessionID: String?
    let existingHasExactSessionID: Bool
    let existingIsTranscriptRecorded: Bool
    let probeEpoch: UInt64

    func run() -> Result {
        let inspection = ProcessInspector.inspectForeground(pgidOrPID: foregroundPID)
        let isWatchedAlive = watchedPID.map { ProcessInspector.isProcessAlive(pid: $0) } ?? false
        let isWatchedSSHAlive = watchedSSHPID.map { ProcessInspector.isProcessAlive(pid: $0) } ?? false

        guard let inspection else {
            return Result(
                inspection: nil,
                isWatchedAgentAlive: isWatchedAlive,
                workingDirectory: nil,
                project: nil,
                discoveredTranscriptPath: nil,
                didAttemptTranscriptDiscovery: false,
                probeEpoch: probeEpoch,
                isWatchedSSHAlive: isWatchedSSHAlive,
                probedForegroundPID: foregroundPID
            )
        }

        let usableDirectory = inspection.workingDirectory.flatMap {
            TerminalLaunchConfiguration.isUsableDirectory($0) ? $0 : nil
        }

        var discoveredPath: String?
        var discoveredIsExact = false
        var currentTranscript = CurrentTranscript.unknown
        var sessionRecordWatchPath: String?
        if let detectedAgent = inspection.detectedAgent, let descriptor = detectedAgent.descriptor,
           let adapter = AgentLogAdapterRegistry.adapter(for: detectedAgent),
           settings.autoDiscoverTranscriptPrompts
        {
            let resuming = inspection.isResumingSession || existingIsResuming
            let startReference = inspection.agentStartTime ?? existingAgentStartTime ?? sessionCreatedAt
            let minDate: Date? = resuming ? nil : startReference.addingTimeInterval(-3.0)

            let effectiveSessionID: String?
            let effectiveIsExact: Bool
            if existingIsTranscriptRecorded, let existingSessionID {
                effectiveSessionID = existingSessionID
                effectiveIsExact = true
            } else if let cliID = inspection.resumedSessionID {
                effectiveSessionID = cliID
                effectiveIsExact = true
            } else if inspection.hasExplicitSessionTarget {
                effectiveSessionID = nil
                effectiveIsExact = true
            } else {
                effectiveSessionID = existingSessionID
                effectiveIsExact = existingHasExactSessionID
            }

            let context = TranscriptDiscoveryContext(
                workingDirectory: usableDirectory ?? currentWorkingDirectory,
                sessionID: effectiveSessionID,
                sessionPath: inspection.resumedSessionPath,
                isExactSessionID: effectiveIsExact,
                agentDirectory: inspection.agentEnvironment.map(descriptor.directory(ofAgentWith:))
                    ?? descriptor.directory(settings: settings),
                agentPID: inspection.agentPID,
                occupiedTranscriptPaths: occupiedTranscriptPaths,
                retiredTranscriptPaths: retiredTranscriptPaths,
                minimumModificationDate: minDate,
                minimumCreationDate: minDate,
                isResuming: resuming
            )
            currentTranscript = adapter.currentTranscript(context: context)
            if let claudeAdapter = adapter as? ClaudeLogAdapter {
                sessionRecordWatchPath = claudeAdapter.sessionRecordWatchPath(context: context)
            }
            if findsTranscript, currentTranscript == .unknown {
                if let found = adapter.discoverLatestTranscript(context: context) {
                    discoveredPath = found.path
                    discoveredIsExact = context.sessionPath != nil || (effectiveIsExact && effectiveSessionID != nil)
                }
            }
        }

        return Result(
            inspection: inspection,
            isWatchedAgentAlive: isWatchedAlive,
            workingDirectory: usableDirectory,
            project: usableDirectory.map(ProjectInfo.read(at:)),
            discoveredTranscriptPath: discoveredPath,
            discoveredTranscriptIsExact: discoveredIsExact,
            didAttemptTranscriptDiscovery: findsTranscript && inspection.detectedAgent?.descriptor != nil,
            currentTranscript: currentTranscript,
            sessionRecordWatchPath: sessionRecordWatchPath,
            probeEpoch: probeEpoch,
            isWatchedSSHAlive: isWatchedSSHAlive,
            probedForegroundPID: foregroundPID
        )
    }
}

/// What a directory is called in the tab list.
struct ProjectInfo: Equatable, Sendable {
    let name: String
    let gitBranch: String?

    static func read(at path: String) -> ProjectInfo {
        let git = GitInfoReader.read(for: path)
        return ProjectInfo(
            name: AgentClassifier.projectName(for: path, gitRoot: git?.rootPath ?? ""),
            gitBranch: git?.branch
        )
    }
}
