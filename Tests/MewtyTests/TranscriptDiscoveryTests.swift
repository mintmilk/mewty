import Foundation
import Testing
@testable import MewtyCore

@Suite("Transcript Discovery")
struct TranscriptDiscoveryTests {
    @Test("A new agent gets neither the log of another tab nor an old one")
    func logsOfOthersAreLeftAlone() throws {
        let tempDir = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let repoPath = "/Users/dev/MewtyIso"
        let encoded = ClaudeLogAdapter.projectDirectoryName(for: repoPath)
        let projectDir = tempDir
            .appendingPathComponent("projects", isDirectory: true)
            .appendingPathComponent(encoded, isDirectory: true)
        try FileManager.default.createDirectory(at: projectDir, withIntermediateDirectories: true)

        let oldLog = projectDir.appendingPathComponent("old-sess.jsonl")
        let activeTab1Log = projectDir.appendingPathComponent("tab1-sess.jsonl")
        try "{}\n".write(to: oldLog, atomically: true, encoding: .utf8)
        try "{}\n".write(to: activeTab1Log, atomically: true, encoding: .utf8)

        let oldDate = Date().addingTimeInterval(-3600)
        let recentDate = Date()
        try FileManager.default.setAttributes([.modificationDate: oldDate], ofItemAtPath: oldLog.path)
        try FileManager.default.setAttributes([.modificationDate: recentDate], ofItemAtPath: activeTab1Log.path)

        let adapter = ClaudeLogAdapter()
        let claimed = Set([PathUtils.canonicalPath(activeTab1Log.path)])

        // Excluding Tab 1's transcript AND requiring files modified after agent launch (60s ago)
        // must return nil rather than attaching either Tab 1's transcript or the 1-hour-old session!
        let foundForFreshTab2 = adapter.discoverLatestTranscript(
            context: TranscriptDiscoveryContext(
                workingDirectory: repoPath,
                agentDirectory: tempDir,
                excludedTranscriptPaths: claimed,
                minimumModificationDate: Date().addingTimeInterval(-60)
            )
        )
        #expect(foundForFreshTab2 == nil)

        // When Tab 2 creates its own fresh transcript, discovery binds ONLY Tab 2's transcript.
        let tab2Log = projectDir.appendingPathComponent("tab2-sess.jsonl")
        try "{}\n".write(to: tab2Log, atomically: true, encoding: .utf8)
        let foundNow = adapter.discoverLatestTranscript(
            context: TranscriptDiscoveryContext(
                workingDirectory: repoPath,
                agentDirectory: tempDir,
                excludedTranscriptPaths: claimed,
                minimumModificationDate: Date().addingTimeInterval(-60)
            )
        )
        #expect(foundNow.map { PathUtils.canonicalPath($0.path) } == PathUtils.canonicalPath(tab2Log.path))
    }

    @Test("A resumed Claude session is found however old it is")
    func resumedClaudeSession() throws {
        let tempDir = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let workspace = "/Users/dev/ResumeRepo"
        let thirtyDaysAgo = Date().addingTimeInterval(-60 * 60 * 24 * 30)
        let claudeProjDir = tempDir.appendingPathComponent(
            ".claude/projects/\(ClaudeLogAdapter.projectDirectoryName(for: workspace))",
            isDirectory: true
        )
        try FileManager.default.createDirectory(at: claudeProjDir, withIntermediateDirectories: true)
        let oldClaudeFile = claudeProjDir.appendingPathComponent("sess-old-99.jsonl")
        try "{}\n".write(to: oldClaudeFile, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.modificationDate: thirtyDaysAgo], ofItemAtPath: oldClaudeFile.path)

        let foundClaude = ClaudeLogAdapter().discoverLatestTranscript(
            context: TranscriptDiscoveryContext(
                workingDirectory: workspace,
                sessionID: "sess-old-99",
                agentDirectory: tempDir.appendingPathComponent(".claude"),
                isResuming: true
            )
        )
        #expect(foundClaude.map { PathUtils.canonicalPath($0.path) } == PathUtils.canonicalPath(oldClaudeFile.path))
    }

    @Test("A resumed Pi session is found however old it is")
    func resumedPiSession() throws {
        let tempDir = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let workspace = "/Users/dev/ResumeRepo"
        let thirtyDaysAgo = Date().addingTimeInterval(-60 * 60 * 24 * 30)
        let piProjDir = tempDir.appendingPathComponent(
            ".pi/agent/sessions/\(PiLogAdapter.projectDirectoryName(for: workspace))",
            isDirectory: true
        )
        try FileManager.default.createDirectory(at: piProjDir, withIntermediateDirectories: true)
        let oldPiFile = piProjDir.appendingPathComponent("2025-01-01_pi-old-42.jsonl")
        try "{}\n".write(to: oldPiFile, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.modificationDate: thirtyDaysAgo], ofItemAtPath: oldPiFile.path)

        let foundPi = PiLogAdapter().discoverLatestTranscript(
            context: TranscriptDiscoveryContext(
                workingDirectory: workspace,
                sessionID: "pi-old-42",
                agentDirectory: tempDir.appendingPathComponent(".pi/agent"),
                isResuming: true
            )
        )
        #expect(foundPi.map { PathUtils.canonicalPath($0.path) } == PathUtils.canonicalPath(oldPiFile.path))
    }

    @Test("A new Agy gets no older log, even one still being written")
    func olderAgyLogInUse() throws {
        let tempDir = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let externalLogsDir = tempDir
            .appendingPathComponent(".gemini/antigravity-cli/brain/ext-conv-1/.system_generated/logs", isDirectory: true)
        try FileManager.default.createDirectory(at: externalLogsDir, withIntermediateDirectories: true)

        let workspace = "/Users/dev/MewtySharedWorkspace"
        let externalTranscript = externalLogsDir.appendingPathComponent("transcript.jsonl")
        try (#"{"type":"USER_INPUT","content":"<USER_REQUEST>Work on "# + workspace + #"</USER_REQUEST>"}"# + "\n")
            .write(to: externalTranscript, atomically: true, encoding: .utf8)

        // Simulate an external session created 1 hour ago whose mtime is right now (actively streaming).
        let oneHourAgo = Date().addingTimeInterval(-3600)
        try FileManager.default.setAttributes(
            [.creationDate: oneHourAgo, .modificationDate: Date()],
            ofItemAtPath: externalTranscript.path
        )

        let adapter = AgyLogAdapter()
        let freshAgentCutoff = Date().addingTimeInterval(-3)
        let discovered = adapter.discoverLatestTranscript(
            context: TranscriptDiscoveryContext(
                workingDirectory: workspace,
                agentDirectory: tempDir.appendingPathComponent(".gemini/antigravity-cli"),
                minimumModificationDate: freshAgentCutoff,
                minimumCreationDate: freshAgentCutoff
            )
        )
        #expect(discovered == nil)
    }
}
