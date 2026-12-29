import Foundation
import GhosttyTerminal
import Testing
@testable import MewtyCore

@Suite("Terminal Session")
@MainActor
struct TerminalSessionTests {
    @Test("Turning off transcripts stops following the log")
    func transcriptSettingIsLive() throws {
        let tempDir = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let settings = MewtySettings(configFileURL: tempDir.appendingPathComponent("settings.json"))
        let log1 = tempDir.appendingPathComponent("sess-1.jsonl")
        try "{}\n".write(to: log1, atomically: true, encoding: .utf8)

        let session = TerminalSession(
            profile: TabLaunchProfile(agentKind: .claude, command: "/bin/cat"),
            settings: settings
        )
        defer { session.terminate() }

        session.logFollower.follow(transcriptPath: log1.path, agentKind: .claude)
        #expect(session.logFollower.transcriptPath == PathUtils.canonicalPath(log1.path))

        settings.update { $0.autoDiscoverTranscriptPrompts = false }
        session.syncTranscriptDiscoverySetting()
        #expect(session.logFollower.transcriptPath == nil)
    }

    @Test("Progress reported by a shell is not the status of an agent")
    func earlyProgressOfShell() throws {
        let tempDir = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let settings = MewtySettings(configFileURL: tempDir.appendingPathComponent("settings.json"))
        let session = TerminalSession(
            profile: TabLaunchProfile(agentKind: .shell, command: "/bin/cat"),
            settings: settings
        )
        defer { session.terminate() }

        // Early OSC 9;4 in `.shell` must NOT flip shell status to `.running` or `.waitingInput`
        session.terminalDidReportProgress(state: .indeterminate, percent: nil)
        #expect(session.agentKind == .shell)
        #expect(session.status == .idle)
    }

    @Test("The bell is ignored when unwanted and after the tab is closed")
    func bellIsGuarded() throws {
        let tempDir = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let settings = MewtySettings(configFileURL: tempDir.appendingPathComponent("settings.json"))
        settings.update { $0.notifyWhenWaitingInput = false }
        let session = TerminalSession(
            profile: TabLaunchProfile(agentKind: .shell, command: "/bin/cat"),
            settings: settings
        )
        let presenter = PresenterSpy()
        session.presenter = presenter

        // Bell with `notifyWhenWaitingInput == false` must NOT emit alerts
        session.terminalDidRingBell()
        #expect(presenter.notifications.isEmpty)

        // Bell after `terminate()` must be ignored even when `notifyWhenWaitingInput == true`
        settings.update { $0.notifyWhenWaitingInput = true }
        session.terminate()
        session.terminalDidRingBell()
        #expect(presenter.notifications.isEmpty)
    }
}
