import Darwin
import Foundation
import Testing
@testable import MewtyCore

@Suite("AgentClassifier & ProcessInspector")
struct AgentClassifierTests {
    @Test("Classifies Claude native symlinked binary and Node package invocations")
    func classifiesClaudeVariants() {
        let nativeSymlink = ProcessDescriptor(
            pid: 100,
            executablePath: "/Users/dev/.local/share/claude/versions/2.1.358",
            processName: "2.1.358",
            arguments: ["claude", "--resume"]
        )
        #expect(AgentClassifier.classify(process: nativeSymlink) == .claude)

        let versionedOnly = ProcessDescriptor(
            pid: 101,
            executablePath: "/Users/dev/.local/share/claude/versions/2.1.358",
            arguments: ["/Users/dev/.local/share/claude/versions/2.1.358"]
        )
        #expect(AgentClassifier.classify(process: versionedOnly) == .claude)

        let nodeClaude = ProcessDescriptor(
            pid: 102,
            executablePath: "/opt/homebrew/bin/node",
            arguments: ["node", "/usr/local/lib/node_modules/@anthropic-ai/claude-code/cli.js"]
        )
        #expect(AgentClassifier.classify(process: nodeClaude) == .claude)

        let shellExecClaude = ProcessDescriptor(
            pid: 103,
            executablePath: "/bin/zsh",
            arguments: ["/bin/zsh", "-lic", "exec claude"]
        )
        #expect(AgentClassifier.classify(process: shellExecClaude) == .claude)
    }

    @Test("Classifies Pi and Agy across native binaries, scripts, and package runners")
    func classifiesPiAndAgy() {
        let piShellWrapper = ProcessDescriptor(
            pid: 203,
            executablePath: "/bin/sh",
            arguments: ["/bin/sh", "/Users/dev/.local/bin/pi"]
        )
        #expect(AgentClassifier.classify(process: piShellWrapper) == .pi)

        let piManagedNode = ProcessDescriptor(
            pid: 204,
            executablePath: "/Users/dev/.local/share/pi-node/current/bin/node",
            arguments: [
                "node",
                "/Users/dev/.pi/agent/install/releases/1.0.0/node_modules/.bin/pi",
            ]
        )
        #expect(AgentClassifier.classify(process: piManagedNode) == .pi)

        let agyNative = ProcessDescriptor(
            pid: 205,
            executablePath: "/Users/dev/.local/bin/agy",
            arguments: ["agy"]
        )
        #expect(AgentClassifier.classify(process: agyNative) == .agy)

        let envWrapped = ProcessDescriptor(
            pid: 206,
            executablePath: "/usr/bin/env",
            arguments: ["env", "DEBUG=1", "pi", "--model", "sonnet"]
        )
        #expect(AgentClassifier.classify(process: envWrapped) == .pi)
    }

    @Test("Rejects plain shells, unrelated tools mentioning agent names, and Mewty itself")
    func rejectsFalsePositives() {
        let loginShell = ProcessDescriptor(
            pid: 301,
            executablePath: "/bin/zsh",
            processName: "zsh",
            arguments: ["-zsh"]
        )
        #expect(AgentClassifier.classify(process: loginShell) == nil)

        let gitGrep = ProcessDescriptor(
            pid: 302,
            executablePath: "/usr/bin/git",
            arguments: ["git", "grep", "claude"]
        )
        #expect(AgentClassifier.classify(process: gitGrep) == nil)

        let vimClaudeFile = ProcessDescriptor(
            pid: 303,
            executablePath: "/opt/homebrew/bin/nvim",
            arguments: ["nvim", "/Users/dev/.claude/settings.json"]
        )
        #expect(AgentClassifier.classify(process: vimClaudeFile) == nil)

        let nodeUserServer = ProcessDescriptor(
            pid: 304,
            executablePath: "/opt/homebrew/bin/node",
            arguments: ["node", "server.js", "--provider", "claude"]
        )
        #expect(AgentClassifier.classify(process: nodeUserServer) == nil)

        let shellGrep = ProcessDescriptor(
            pid: 305,
            executablePath: "/bin/sh",
            arguments: ["sh", "-c", "grep claude README.md"]
        )
        #expect(AgentClassifier.classify(process: shellGrep) == nil)

        let mewtyApp = ProcessDescriptor(
            pid: 306,
            executablePath: "/Applications/Mewty.app/Contents/MacOS/Mewty",
            arguments: ["Mewty", "--agent", "claude"]
        )
        #expect(AgentClassifier.classify(process: mewtyApp) == nil)

        // Inline Python `-c` code mentioning agent names and user repos named after an agent must NOT false-match.
        let pythonInline = ProcessDescriptor(
            pid: 307,
            executablePath: "/usr/bin/python3",
            arguments: ["python3", "-c", "import sys", "claude"]
        )
        #expect(AgentClassifier.classify(process: pythonInline) == nil)

        let userPiRepo = ProcessDescriptor(
            pid: 308,
            executablePath: "/opt/homebrew/bin/node",
            arguments: ["node", "/Users/dev/repos/pi-coding-agent/scripts/build.js"]
        )
        #expect(AgentClassifier.classify(process: userPiRepo) == nil)

        // Login shell `-zsh -c "claude --resume abc"` and `env -S "claude -r sess-1"` parse resume info cleanly.
        let loginShellResume = AgentClassifier.parseResumeInfo(
            arguments: ["-zsh", "-c", "claude --resume abc"]
        )
        #expect(loginShellResume.isResuming == true)
        #expect(loginShellResume.sessionID == "abc")

        let envSplitResume = AgentClassifier.parseResumeInfo(
            arguments: ["env", "-S", "claude -r sess-1"]
        )
        #expect(envSplitResume.isResuming == true)
        #expect(envSplitResume.sessionID == "sess-1")

        // The value of another flag must NOT be mistaken for one that resumes.
        #expect(AgentClassifier.isResumingSession(arguments: ["claude", "--agent", "--resume"]) == false)
    }

    @Test("An ID given with --session-id names the session without resuming one", arguments: [
        ["claude", "--session-id", "sess-1"],
        ["pi", "--session-id=sess-1"],
        ["sh", "-c", "claude --model opus --session-id sess-1"],
    ])
    func sessionIDDoesNotResume(arguments: [String]) {
        let info = AgentClassifier.parseResumeInfo(arguments: arguments)
        #expect(info == .init(isResuming: false, sessionID: "sess-1"))
    }

    @Test("A session is still resumed when --session-id comes with a flag that resumes one")
    func sessionIDBesideResume() {
        #expect(AgentClassifier.isResumingSession(arguments: ["claude", "--session-id", "sess-1", "--continue"]))
        #expect(AgentClassifier.isResumingSession(arguments: ["claude", "--continue", "--session-id=sess-1"]))
    }

    @Test("Every name of an agent identifies it as a program, as a package, and in settings", arguments: AgentKind.codingAgents)
    func agentNames(kind: AgentKind) throws {
        for name in try #require(kind.descriptor).names {
            #expect(AgentClassifier.parseAgentAlias(name.replacingOccurrences(of: "-", with: "_").uppercased()) == kind)
            #expect(AgentStatusTelemetry.sanitizedAgentTitle(name, agentKind: kind) == nil)
            for arguments in [[name], ["npx", "\(name)@latest"], ["sh", "-c", "cd /w && \(name) -c"]] {
                #expect(AgentClassifier.classify(process: ProcessDescriptor(pid: 1, arguments: arguments)) == kind)
            }
        }
    }

    @Test("Derives project name from Git root, home tilde, or directory basename")
    func derivesProjectName() {
        let gitMarkers: Set<String> = [
            "/Users/dev/Developer/sandbox/mewty/.git",
            "/Users/dev/.git",
        ]
        let resolver: (String) -> String? = { dir in
            GitInfoReader.findGitRoot(for: dir, fileExists: { gitMarkers.contains($0) })
        }

        // Subdirectory inside git repo -> repo root basename.
        #expect(
            AgentClassifier.projectName(
                for: "/Users/dev/Developer/sandbox/mewty/Sources/MewtyCore/",
                homeDirectory: "/Users/dev",
                gitRootResolver: resolver
            ) == "mewty"
        )

        // Unrelated directory under $HOME should not collapse to `~` even if `~/.git` exists.
        #expect(
            AgentClassifier.projectName(
                for: "/Users/dev/scratch/notes",
                homeDirectory: "/Users/dev",
                gitRootResolver: resolver
            ) == "notes"
        )

        // Home directory itself displays as `~`.
        #expect(
            AgentClassifier.projectName(
                for: "/Users/dev",
                homeDirectory: "/Users/dev",
                gitRootResolver: resolver
            ) == "~"
        )

        // Root directory stays `/`.
        #expect(
            AgentClassifier.projectName(
                for: "/",
                homeDirectory: "/Users/dev",
                gitRootResolver: { _ in nil }
            ) == "/"
        )
    }

    @Test("Parses Darwin KERN_PROCARGS2 binary buffer accurately without leaking envp")
    func parsesProcArgs2Buffer() {
        var buffer = Data()
        var argc: Int32 = 3
        withUnsafeBytes(of: &argc) { buffer.append(contentsOf: $0) }
        buffer.append(contentsOf: "/opt/homebrew/bin/node".utf8)
        buffer.append(contentsOf: [0, 0, 0, 0]) // NUL terminator + alignment padding
        buffer.append(contentsOf: "node".utf8)
        buffer.append(0)
        buffer.append(contentsOf: "".utf8) // Empty argv[1]
        buffer.append(0)
        buffer.append(contentsOf: "/Users/dev/.pi/agent/bin/pi".utf8)
        buffer.append(0)
        // Trailing environment entries must NOT be returned as argv.
        buffer.append(contentsOf: "SECRET_TOKEN=should_not_appear".utf8)
        buffer.append(0)

        let parsed = ProcessInspector.parseProcArgs2(buffer)
        #expect(parsed == ["node", "", "/Users/dev/.pi/agent/bin/pi"])
    }

    @Test("Live Darwin ProcessInspector reads current process metadata and ProcessExitWatcher detects exit via kqueue")
    @MainActor
    func liveInspectorAndKqueueExitWatcher() async throws {
        let selfPID = getpid()
        let selfInfo = ProcessInspector.inspect(pid: selfPID)
        #expect(selfInfo != nil)
        #expect(selfInfo?.executablePath != nil)
        #expect(selfInfo?.workingDirectory != nil)
        #expect(!(selfInfo?.arguments.isEmpty ?? true))

        // Spawn a short-lived process, inspect it, attach kqueue NOTE_EXIT, and terminate it.
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/bin/sleep")
        proc.arguments = ["10"]
        try proc.run()
        let childPID = proc.processIdentifier

        defer {
            if proc.isRunning {
                proc.terminate()
            }
        }

        let inspectedChild = ProcessInspector.inspect(pid: childPID)
        #expect(inspectedChild?.arguments.first?.hasSuffix("sleep") == true)
        #expect(inspectedChild?.arguments.contains("10") == true)

        let watcher = ProcessExitWatcher()
        var exitedPID: pid_t?
        watcher.watch(pid: childPID) { pid in
            exitedPID = pid
        }
        #expect(watcher.watchedPID == childPID)

        proc.terminate()

        // Wait up to 1s for kqueue NOTE_EXIT delivery on MainActor.
        for _ in 0 ..< 50 {
            if exitedPID != nil { break }
            try await Task.sleep(nanoseconds: 20_000_000)
        }

        #expect(exitedPID == childPID)
        #expect(watcher.watchedPID == nil)
    }

    @Test("Resuming is recognized whatever runs the agent")
    func resumingThroughWrappers() {
        // `-c` is `--continue` to an agent, but not to the shell that runs it.
        #expect(AgentClassifier.isResumingSession(arguments: ["claude", "-c"]) == true)
        #expect(AgentClassifier.isResumingSession(arguments: ["sh", "-c", "claude -c"]) == true)
        #expect(AgentClassifier.isResumingSession(arguments: ["sh", "-c", "claude"]) == false)

        #expect(AgentClassifier.isResumingSession(arguments: ["node", "--", "/opt/claude.js", "--resume"]) == true)
        #expect(AgentClassifier.isResumingSession(arguments: ["npx", "-y", "@anthropic-ai/claude-code", "--resume"]) == true)

        // No agent has a `resume` subcommand, so this is a prompt.
        #expect(AgentClassifier.isResumingSession(arguments: ["claude", "resume", "abc"]) == false)
        // Agy's `--sandbox` takes no value.
        #expect(AgentClassifier.resumedSessionID(arguments: ["agy", "--sandbox", "-r", "abc"]) == "abc")
    }

    @Test("A script named like an agent is none, and a shell may run one")
    func scriptsAndShells() {
        // `python3 pi.py` must NOT be misclassified as `.pi` agent; `sh -c "env -u FOO claude"` MUST match `.claude`
        let piScript = ProcessDescriptor(pid: 10, ppid: 1, executablePath: "/usr/bin/python3", processName: "python3", arguments: ["python3", "pi.py"])
        #expect(AgentClassifier.classify(process: piScript) == nil)

        let envInShell = ProcessDescriptor(pid: 11, ppid: 1, executablePath: "/bin/sh", processName: "sh", arguments: ["sh", "-c", "env -u FOO claude"])
        #expect(AgentClassifier.classify(process: envInShell) == .claude)

        // Chained shell wrapper `sh -c "cd /repo && claude --resume abc"` classifies accurately.
        let chainedShell = ProcessDescriptor(pid: 12, ppid: 1, executablePath: "/bin/sh", processName: "sh", arguments: ["sh", "-c", "cd /repo && claude --resume abc"])
        #expect(AgentClassifier.classify(process: chainedShell) == .claude)
        #expect(AgentClassifier.resumedSessionID(arguments: chainedShell.arguments) == "abc")
        // Whitespace in resume query is rejected as a session ID.
        #expect(AgentClassifier.resumedSessionID(arguments: ["claude", "--resume", "fix login bug"]) == nil)
    }
}
