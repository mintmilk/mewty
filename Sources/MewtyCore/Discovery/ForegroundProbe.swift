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
        let didAttemptTranscriptDiscovery: Bool
    }

    let foregroundPID: pid_t
    let watchedPID: pid_t?
    let currentWorkingDirectory: String
    let settings: MewtySettingsValues
    let findsTranscript: Bool
    let excludedTranscriptPaths: Set<String>
    let sessionCreatedAt: Date
    let existingAgentStartTime: Date?
    let existingIsResuming: Bool
    let existingSessionID: String?

    func run() -> Result {
        let inspection = ProcessInspector.inspectForeground(pgidOrPID: foregroundPID)
        let isWatchedAlive = watchedPID.map { ProcessInspector.isProcessAlive(pid: $0) } ?? false

        guard let inspection else {
            return Result(
                inspection: nil,
                isWatchedAgentAlive: isWatchedAlive,
                workingDirectory: nil,
                project: nil,
                discoveredTranscriptPath: nil,
                didAttemptTranscriptDiscovery: false
            )
        }

        let usableDirectory = inspection.workingDirectory.flatMap {
            TerminalLaunchConfiguration.isUsableDirectory($0) ? $0 : nil
        }

        var discoveredPath: String?
        var attemptedDiscovery = false
        if let detectedAgent = inspection.detectedAgent, let descriptor = detectedAgent.descriptor,
           findsTranscript
        {
            attemptedDiscovery = true
            let resuming = inspection.isResumingSession || existingIsResuming
            let startReference = inspection.agentStartTime ?? existingAgentStartTime ?? sessionCreatedAt
            let minDate: Date? = resuming ? nil : startReference.addingTimeInterval(-3.0)
            let context = TranscriptDiscoveryContext(
                workingDirectory: usableDirectory ?? currentWorkingDirectory,
                sessionID: inspection.resumedSessionID ?? existingSessionID,
                agentDirectory: inspection.agentEnvironment.map(descriptor.directory(ofAgentWith:))
                    ?? descriptor.directory(settings: settings),
                agentPID: inspection.agentPID,
                excludedTranscriptPaths: excludedTranscriptPaths,
                minimumModificationDate: minDate,
                minimumCreationDate: minDate,
                isResuming: resuming
            )
            discoveredPath = AgentLogAdapterRegistry.discoverLatestTranscript(
                agentKind: detectedAgent,
                context: context
            )?.path
        }

        return Result(
            inspection: inspection,
            isWatchedAgentAlive: isWatchedAlive,
            workingDirectory: usableDirectory,
            project: usableDirectory.map(ProjectInfo.read(at:)),
            discoveredTranscriptPath: discoveredPath,
            didAttemptTranscriptDiscovery: attemptedDiscovery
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
