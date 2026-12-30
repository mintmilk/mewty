import Foundation
import Testing
@testable import MewtyCore

@Suite("Agent Integrations")
struct AgentIntegrationTests {
    @Test("Only an executable file on the PATH is a CLI")
    func locatingCLIs() throws {
        let tempDir = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let fakeBin = tempDir.appendingPathComponent("bin", isDirectory: true)
        try FileManager.default.createDirectory(at: fakeBin, withIntermediateDirectories: true)
        let fakeAgy = fakeBin.appendingPathComponent("agy")
        try "#!/bin/sh\nexit 0\n".write(to: fakeAgy, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: fakeAgy.path)

        let located = CLIBinaryLocator.locateCLI(
            named: "agy",
            environment: ["PATH": fakeBin.path],
            homeDirectory: tempDir
        )
        #expect(located == fakeAgy.path)

        // Directory named `pi` on PATH must NOT be mistaken for an executable binary.
        let fakePiDir = fakeBin.appendingPathComponent("pi", isDirectory: true)
        try FileManager.default.createDirectory(at: fakePiDir, withIntermediateDirectories: true)
        #expect(CLIBinaryLocator.locateCLI(named: "pi", environment: ["PATH": fakeBin.path], homeDirectory: tempDir) == nil)
    }

    @Test("An agent is as integrated as its CLI and the settings allow")
    func integrationStatus() throws {
        let tempDir = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        var vals = MewtySettingsValues()
        vals.claudeConfigDir = tempDir.appendingPathComponent("custom-claude").path
        let snapshots = AgentIntegrationSnapshot.inspectAll(
            settings: vals,
            environment: [:],
            homeDirectory: tempDir,
            cliLocator: { $0 == "agy" ? "/opt/bin/agy" : nil }
        )
        #expect(snapshots.map(\.agentKind) == [.claude, .pi, .agy])
        let agySnap = try #require(snapshots.first(where: { $0.agentKind == .agy }))
        let claudeSnap = try #require(snapshots.first(where: { $0.agentKind == .claude }))
        let piSnap = try #require(snapshots.first(where: { $0.agentKind == .pi }))
        #expect(agySnap.isCLIInstalled == true)
        #expect(agySnap.integrationStatus == .detected)
        #expect(agySnap.statusBadgeText == "Detected")
        #expect(claudeSnap.integrationStatus == .cliMissing)
        #expect(claudeSnap.statusBadgeText == "CLI Missing")
        #expect(piSnap.integrationStatus == .cliMissing)
        #expect(piSnap.statusBadgeText == "CLI Missing")
        #expect(claudeSnap.configDirectoryPath == PathUtils.normalize(vals.claudeConfigDir))

        // Verify clean read-only semantic statuses across transcript toggle (never mutates external agents).
        var pausedVals = vals
        pausedVals.autoDiscoverTranscriptPrompts = false
        let pausedSnapshots = AgentIntegrationSnapshot.inspectAll(
            settings: pausedVals,
            environment: [:],
            homeDirectory: tempDir,
            cliLocator: { $0 == "agy" ? "/opt/bin/agy" : nil }
        )
        #expect(pausedSnapshots.first(where: { $0.agentKind == .agy })?.integrationStatus == .basic)
        #expect(pausedSnapshots.first(where: { $0.agentKind == .agy })?.statusBadgeText == "Basic")
        #expect(pausedSnapshots.first(where: { $0.agentKind == .pi })?.integrationStatus == .cliMissing)
    }
}
