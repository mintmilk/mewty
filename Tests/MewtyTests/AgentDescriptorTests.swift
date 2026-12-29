import Darwin
import Foundation
import Testing
@testable import MewtyCore

/// Covers where Mewty looks for an agent's files.
@Suite("Agent Directories")
struct AgentDescriptorTests {
    private let home = URL(fileURLWithPath: "/Users/dev", isDirectory: true)

    private func directory(_ kind: AgentKind, setting: String = "", environment: [String: String] = [:]) -> String? {
        var settings = MewtySettingsValues()
        settings.claudeConfigDir = setting
        settings.codexHomeDir = setting
        return kind.descriptor?.directory(settings: settings, environment: environment, homeDirectory: home).path
    }

    @Test("Settings decide first, then the environment, then each agent's own default")
    func order() {
        #expect(directory(.claude) == "/Users/dev/.claude")
        #expect(directory(.codex) == "/Users/dev/.codex")
        #expect(directory(.pi) == "/Users/dev/.pi/agent")
        #expect(directory(.agy) == "/Users/dev/.gemini/antigravity-cli")
        #expect(AgentKind.shell.descriptor == nil)

        #expect(directory(.claude, environment: ["CLAUDE_CONFIG_DIR": " ~/work/ "]) == "/Users/dev/work")
        #expect(directory(.codex, environment: ["CLAUDE_CONFIG_DIR": "/other"]) == "/Users/dev/.codex")
        #expect(directory(.claude, setting: "~/mine", environment: ["CLAUDE_CONFIG_DIR": "/other"]) == "/Users/dev/mine")
        #expect(directory(.pi, setting: "~/mine") == "/Users/dev/.pi/agent")
    }

    @Test("A running agent's own environment says where its files are")
    func runningAgent() throws {
        func directory(_ kind: AgentKind, _ environment: [String: String]) -> String? {
            kind.descriptor?.directory(ofAgentWith: environment).path
        }
        #expect(directory(.claude, ["CLAUDE_CONFIG_DIR": "/moved", "HOME": "/Users/other"]) == "/moved")
        #expect(directory(.claude, ["CLAUDE_CONFIG_DIR": "~/moved", "HOME": "/Users/other"]) == "/Users/other/moved")
        #expect(directory(.codex, ["HOME": "/Users/other"]) == "/Users/other/.codex")
        #expect(directory(.codex, [:]) == FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".codex").path)
        #expect(AgentDescriptor.directoryVariables == ["CLAUDE_CONFIG_DIR", "CODEX_HOME", "HOME"])
    }

    @Test("A process's environment is told apart from its arguments, and from what the kernel adds")
    func processEnvironment() throws {
        func buffer(_ argc: Int32, _ strings: [String]) -> Data {
            withUnsafeBytes(of: argc) { Data($0) } + Data((strings.joined(separator: "\0") + "\0").utf8)
        }
        // The path is padded; an empty string ends the environment.
        let process = buffer(3, ["/bin/claude", "", "", "claude", "", "A=argument", "HOME=/h", "EMPTY=", "", "ptr_munge="])
        #expect(ProcessInspector.parseProcArgs2(process) == ["claude", "", "A=argument"])
        #expect(ProcessInspector.environmentEntries(process) == ["HOME=/h", "EMPTY="])
        #expect(ProcessInspector.environmentEntries(buffer(1, ["/bin/claude", "claude"])).isEmpty)
        #expect(ProcessInspector.environmentEntries(buffer(5, ["/bin/claude", "claude"])).isEmpty)
        #expect(ProcessInspector.environmentEntries(Data([1, 0])).isEmpty)
        #expect(ProcessInspector.parseProcArgs2(buffer(-1, ["/bin/claude", "claude"])).isEmpty)

        // A process may always look at itself.
        let own = ProcessInspector.environment(pid: getpid(), names: ["HOME", "MEWTY_NOT_SET"])
        #expect(own == ["HOME": ProcessInfo.processInfo.environment["HOME"] ?? ""])

        // launchd belongs to another user.
        #expect(ProcessInspector.environment(pid: 1, names: ["HOME"]) == nil)
        #expect(ProcessInspector.arguments(pid: 1).isEmpty)
    }
}
