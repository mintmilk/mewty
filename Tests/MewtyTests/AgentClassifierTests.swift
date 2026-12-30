import Darwin
import Foundation
import Testing
@testable import MewtyCore

@Suite("AgentClassifier & ProcessInspector")
struct AgentClassifierTests {
    private static let sampleUUID = "550e8400-e29b-41d4-a716-446655440000"

    @Test("Classifies real Claude binaries and Node/Bun scripts separately from shell/env/npx launch hints")
    func classifiesClaudeVariants() {
        let nativeSymlink = ProcessDescriptor(
            pid: 100,
            executablePath: "/Users/dev/.local/share/claude/versions/2.1.358",
            processName: "2.1.358",
            arguments: ["claude", "--resume"]
        )
        #expect(AgentClassifier.classify(process: nativeSymlink) == .claude)
        #expect(AgentClassifier.classifyProcess(nativeSymlink) == .agent(.claude))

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
        #expect(AgentClassifier.classifyProcess(nodeClaude) == .agent(.claude))

        let bunClaude = ProcessDescriptor(
            pid: 104,
            executablePath: "/opt/homebrew/bin/bun",
            arguments: ["bun", "run", "/usr/local/lib/node_modules/@anthropic-ai/claude-code/cli.js"]
        )
        #expect(AgentClassifier.classify(process: bunClaude) == .claude)
        #expect(AgentClassifier.classifyProcess(bunClaude) == .agent(.claude))

        // Outer shell `-c` wrapper is ONLY a launch hint, never the real agent process.
        let shellExecClaude = ProcessDescriptor(
            pid: 103,
            executablePath: "/bin/zsh",
            arguments: ["/bin/zsh", "-lic", "exec claude"]
        )
        #expect(AgentClassifier.classify(process: shellExecClaude) == nil)
        #expect(AgentClassifier.classifyProcess(shellExecClaude) == nil)
    }

    @Test("Classifies Pi and Agy binaries/scripts while treating env and npx as launch hints")
    func classifiesPiAndAgy() {
        let piShellWrapper = ProcessDescriptor(
            pid: 203,
            executablePath: "/bin/sh",
            arguments: ["/bin/sh", "/Users/dev/.local/bin/pi"]
        )
        #expect(AgentClassifier.classify(process: piShellWrapper) == .pi)
        #expect(AgentClassifier.classifyProcess(piShellWrapper) == .scriptWrapper(.pi))

        let piManagedNode = ProcessDescriptor(
            pid: 204,
            executablePath: "/Users/dev/.local/share/pi-node/current/bin/node",
            arguments: [
                "node",
                "/Users/dev/.pi/agent/install/releases/1.0.0/node_modules/.bin/pi",
            ]
        )
        #expect(AgentClassifier.classify(process: piManagedNode) == .pi)
        #expect(AgentClassifier.classifyProcess(piManagedNode) == .agent(.pi))

        let agyNative = ProcessDescriptor(
            pid: 205,
            executablePath: "/Users/dev/.local/bin/agy",
            arguments: ["agy"]
        )
        #expect(AgentClassifier.classify(process: agyNative) == .agy)

        // `env` and `npx` are launch hints, never real agent processes.
        let envWrapped = ProcessDescriptor(
            pid: 206,
            executablePath: "/usr/bin/env",
            arguments: ["env", "DEBUG=1", "pi", "--model", "sonnet"]
        )
        #expect(AgentClassifier.classify(process: envWrapped) == nil)

        let npxWrapped = ProcessDescriptor(
            pid: 207,
            executablePath: "/opt/homebrew/bin/npx",
            arguments: ["npx", "-y", "@anthropic-ai/claude-code"]
        )
        #expect(AgentClassifier.classify(process: npxWrapped) == nil)
    }

    @Test("Rejects plain shells, unrelated tools mentioning agent names, and Mewty itself")
    func rejectsFalsePositives() {
        let loginShell = ProcessDescriptor(
            pid: 301,
            executablePath: "/bin/zsh",
            processName: "zsh",
            arguments: ["-zsh"]
        )
        #expect(AgentClassifier.classifyProcess(loginShell) == nil)

        let gitGrep = ProcessDescriptor(
            pid: 302,
            executablePath: "/usr/bin/git",
            arguments: ["git", "grep", "claude"]
        )
        #expect(AgentClassifier.classifyProcess(gitGrep) == nil)

        let vimClaudeFile = ProcessDescriptor(
            pid: 303,
            executablePath: "/opt/homebrew/bin/nvim",
            arguments: ["nvim", "/Users/dev/.claude/settings.json"]
        )
        #expect(AgentClassifier.classifyProcess(vimClaudeFile) == nil)

        let nodeUserServer = ProcessDescriptor(
            pid: 304,
            executablePath: "/opt/homebrew/bin/node",
            arguments: ["node", "server.js", "--provider", "claude"]
        )
        #expect(AgentClassifier.classifyProcess(nodeUserServer) == nil)

        let shellGrep = ProcessDescriptor(
            pid: 305,
            executablePath: "/bin/sh",
            arguments: ["sh", "-c", "grep claude README.md"]
        )
        #expect(AgentClassifier.classifyProcess(shellGrep) == nil)

        let mewtyApp = ProcessDescriptor(
            pid: 306,
            executablePath: "/Applications/Mewty.app/Contents/MacOS/Mewty",
            arguments: ["Mewty", "--agent", "claude"]
        )
        #expect(AgentClassifier.classifyProcess(mewtyApp) == nil)

        // Inline Python `-c` code mentioning agent names and user repos named after an agent must NOT false-match.
        let pythonInline = ProcessDescriptor(
            pid: 307,
            executablePath: "/usr/bin/python3",
            arguments: ["python3", "-c", "import sys", "claude"]
        )
        #expect(AgentClassifier.classifyProcess(pythonInline) == nil)

        let userPiRepo = ProcessDescriptor(
            pid: 308,
            executablePath: "/opt/homebrew/bin/node",
            arguments: ["node", "/Users/dev/repos/pi-coding-agent/scripts/build.js"]
        )
        #expect(AgentClassifier.classifyProcess(userPiRepo) == nil)

        // The value of another flag must NOT be mistaken for one that resumes.
        #expect(AgentClassifier.isResumingSession(arguments: ["claude", "--agent", "--resume"]) == false)
        #expect(AgentClassifier.isResumingSession(arguments: ["claude", "-p", "--resume"]) == false)
    }

    @Test("An ID given with --session-id names the session without resuming one", arguments: [
        ["claude", "--session-id", "sess-1"],
        ["pi", "--session-id=sess-1"],
        ["/bin/sh", "/Users/dev/.local/bin/claude", "--model", "opus", "--session-id", "sess-1"],
    ])
    func sessionIDDoesNotResume(arguments: [String]) {
        let info = AgentClassifier.parseResumeInfo(arguments: arguments)
        #expect(info == .init(isResuming: false, sessionID: "sess-1"))
    }

    @Test("Distinguishes UUID resume IDs, explicit session flags, search terms, shell -c, and -- prompts")
    func resumeFlagSemantics() {
        // UUID passed to --resume / -r is an exact session ID.
        let uuidResume = AgentClassifier.parseResumeInfo(arguments: ["claude", "--resume", Self.sampleUUID])
        #expect(uuidResume == .init(isResuming: true, sessionID: Self.sampleUUID))

        let agyUUID = AgentClassifier.parseResumeInfo(arguments: ["agy", "--sandbox", "-r", Self.sampleUUID])
        #expect(agyUUID == .init(isResuming: true, sessionID: Self.sampleUUID))

        // Arbitrary non-UUID words after `--resume`/`-r` are search terms, NOT exact UUIDs.
        let searchWord = AgentClassifier.parseResumeInfo(arguments: ["claude", "--resume", "refactor"])
        #expect(searchWord == .init(isResuming: true, sessionID: nil))

        let searchPhrase = AgentClassifier.parseResumeInfo(arguments: ["claude", "--resume", "fix login bug"])
        #expect(searchPhrase == .init(isResuming: true, sessionID: nil))

        // Explicit ID flags (`--session`, `--conversation`, `--conversation-id`) always take an exact ID.
        #expect(AgentClassifier.parseResumeInfo(arguments: ["pi", "--session", "pi-old-42"])
            == .init(isResuming: true, sessionID: "pi-old-42"))
        #expect(AgentClassifier.parseResumeInfo(arguments: ["agy", "--conversation=conv-abc"])
            == .init(isResuming: true, sessionID: "conv-abc"))

        // Shell `-c` must NEVER be mistaken for an agent's `-c` (`--continue`).
        #expect(AgentClassifier.isResumingSession(arguments: ["sh", "-c", "claude"]) == false)
        #expect(AgentClassifier.isResumingSession(arguments: ["sh", "-c"]) == false)
        #expect(AgentClassifier.isResumingSession(arguments: ["zsh", "-lic", "echo hi"]) == false)

        // Direct agent `-c` and direct script shim `-c` DO resume.
        #expect(AgentClassifier.isResumingSession(arguments: ["claude", "-c"]) == true)
        #expect(AgentClassifier.isResumingSession(arguments: ["/bin/sh", "/Users/dev/.local/bin/pi", "-c"]) == true)

        // Anything after `--` is a plain prompt, not a flag.
        #expect(AgentClassifier.parseResumeInfo(arguments: ["claude", "--", "-c"])
            == .init(isResuming: false, sessionID: nil))
        #expect(AgentClassifier.parseResumeInfo(arguments: ["claude", "--", "--resume", Self.sampleUUID])
            == .init(isResuming: false, sessionID: nil))
        #expect(AgentClassifier.parseResumeInfo(arguments: ["claude", "--", "--session-id", "sess-1"])
            == .init(isResuming: false, sessionID: nil))
        #expect(AgentClassifier.parseResumeInfo(arguments: ["node", "/opt/claude.js", "--", "-c"])
            == .init(isResuming: false, sessionID: nil))

        // Runtime `--` separates runtime flags from script path, leaving agent flags after script.
        #expect(AgentClassifier.isResumingSession(arguments: ["node", "--", "/opt/claude.js", "--resume"]) == true)
        #expect(AgentClassifier.isResumingSession(arguments: ["claude", "resume", "abc"]) == false)
    }

    @Test("A session is still resumed when --session-id comes with a flag that resumes one")
    func sessionIDBesideResume() {
        #expect(AgentClassifier.isResumingSession(arguments: ["claude", "--session-id", "sess-1", "--continue"]))
        #expect(AgentClassifier.isResumingSession(arguments: ["claude", "--continue", "--session-id=sess-1"]))
    }

    @Test("Every name of an agent identifies it as a program, launch hint, and in settings", arguments: AgentKind.codingAgents)
    func agentNames(kind: AgentKind) throws {
        for name in try #require(kind.descriptor).names {
            #expect(AgentClassifier.parseAgentAlias(name.replacingOccurrences(of: "-", with: "_").uppercased()) == kind)
            #expect(AgentStatusTelemetry.sanitizedAgentTitle(name, agentKind: kind) == nil)
            #expect(AgentClassifier.classify(process: ProcessDescriptor(pid: 1, arguments: [name])) == kind)
            for wrapperArgs in [["npx", "\(name)@latest"], ["sh", "-c", "cd /w && \(name) -c"]] {
                let desc = ProcessDescriptor(pid: 1, arguments: wrapperArgs)
                #expect(AgentClassifier.classify(process: desc) == nil)
            }
        }
    }

    @Test("Real child process wins over sh -c, exec, env, and local npx wrappers and exposes child CLAUDE_CONFIG_DIR")
    func liveWrapperProcessFixtures() async throws {
        let tempDir = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let childWorkDir = tempDir.appendingPathComponent("child-cwd", isDirectory: true)
        let customCfgSh = tempDir.appendingPathComponent("cfg-sh", isDirectory: true).path
        let customCfgExec = tempDir.appendingPathComponent("cfg-exec", isDirectory: true).path
        let customCfgEnv = tempDir.appendingPathComponent("cfg-env", isDirectory: true).path
        let customCfgNpx = tempDir.appendingPathComponent("cfg-npx", isDirectory: true).path
        try FileManager.default.createDirectory(at: childWorkDir, withIntermediateDirectories: true)

        // Compile a tiny native Mach-O `claude` binary so macOS SIP does not hide `KERN_PROCARGS2`
        // `envp` (unlike `/bin/sh` scripts, whose environment the kernel strips).
        let stubSource = tempDir.appendingPathComponent("stub.c")
        try "#include <unistd.h>\nint main(void) { pause(); return 0; }\n"
            .write(to: stubSource, atomically: true, encoding: .utf8)
        let fakeClaude = tempDir.appendingPathComponent("claude")
        let compile = Process()
        compile.executableURL = URL(fileURLWithPath: "/usr/bin/cc")
        compile.arguments = ["-o", fakeClaude.path, stubSource.path]
        try compile.run()
        compile.waitUntilExit()
        #expect(compile.terminationStatus == 0)

        // Local fake `npx` script (never touches network; spawns local native fake claude with custom env).
        let fakeNpx = tempDir.appendingPathComponent("npx")
        let npxBody = "#!/bin/sh\nCLAUDE_CONFIG_DIR=\"\(customCfgNpx)\" \"\(fakeClaude.path)\" &\nwait\n"
        try npxBody.write(to: fakeNpx, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: fakeNpx.path)

        func spawn(_ executable: String, _ args: [String], env: [String: String]? = nil) throws -> Process {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: executable)
            p.arguments = args
            if let env {
                p.environment = ProcessInfo.processInfo.environment.merging(env) { _, new in new }
            }
            try p.run()
            return p
        }

        func waitForInspection(
            pid: pid_t,
            matching predicate: (ForegroundInspection) -> Bool
        ) async -> ForegroundInspection? {
            for _ in 0 ..< 200 {
                if let info = ProcessInspector.inspectForeground(pgidOrPID: pid), predicate(info) {
                    return info
                }
                try? await Task.sleep(for: .milliseconds(15))
            }
            return ProcessInspector.inspectForeground(pgidOrPID: pid)
        }

        func killTree(_ root: Process, extraPID: pid_t? = nil) {
            if let extraPID, extraPID != root.processIdentifier {
                kill(extraPID, SIGTERM)
            }
            for child in ProcessInspector.childPIDs(of: root.processIdentifier) {
                kill(child, SIGTERM)
            }
            if root.isRunning { root.terminate() }
        }

        // 1. Direct execution of fake claude.
        let direct = try spawn(fakeClaude.path, ["--session-id", "direct-1"], env: ["CLAUDE_CONFIG_DIR": customCfgSh])
        defer { killTree(direct) }
        let directInfo = try #require(await waitForInspection(pid: direct.processIdentifier) { $0.detectedAgent == .claude })
        #expect(directInfo.agentPID == direct.processIdentifier)
        #expect(directInfo.agentEnvironment?["CLAUDE_CONFIG_DIR"] == customCfgSh)
        #expect(directInfo.resumedSessionID == "direct-1")

        // 2. `sh -c` keeping parent alive (`; true` prevents implicit exec optimization in dash/sh).
        let shParent = try spawn(
            "/bin/sh",
            ["-c", "cd \"\(childWorkDir.path)\" && CLAUDE_CONFIG_DIR=\"\(customCfgSh)\" \"\(fakeClaude.path)\" -c; true"]
        )
        let shInfo = try #require(await waitForInspection(pid: shParent.processIdentifier) {
            $0.detectedAgent == .claude && $0.agentPID != shParent.processIdentifier
        })
        defer { killTree(shParent, extraPID: shInfo.agentPID) }
        #expect(shInfo.agentPID != shParent.processIdentifier)
        #expect(shInfo.agentEnvironment?["CLAUDE_CONFIG_DIR"] == customCfgSh)
        #expect(shInfo.workingDirectory.map { PathUtils.canonicalPath($0) } == PathUtils.canonicalPath(childWorkDir.path))
        #expect(shInfo.isResumingSession == true)

        // 3. `sh -c "exec ..."` replacing shell with real child.
        let execProc = try spawn(
            "/bin/sh",
            ["-c", "export CLAUDE_CONFIG_DIR=\"\(customCfgExec)\"; exec \"\(fakeClaude.path)\""]
        )
        defer { killTree(execProc) }
        let execInfo = try #require(await waitForInspection(pid: execProc.processIdentifier) {
            $0.detectedAgent == .claude && $0.agentEnvironment?["CLAUDE_CONFIG_DIR"] == customCfgExec
        })
        #expect(execInfo.agentPID == execProc.processIdentifier)
        #expect(execInfo.agentEnvironment?["CLAUDE_CONFIG_DIR"] == customCfgExec)

        // 4. `env` wrapper.
        let envProc = try spawn("/usr/bin/env", ["CLAUDE_CONFIG_DIR=\(customCfgEnv)", fakeClaude.path])
        defer { killTree(envProc) }
        let envInfo = try #require(await waitForInspection(pid: envProc.processIdentifier) {
            $0.detectedAgent == .claude && $0.agentEnvironment?["CLAUDE_CONFIG_DIR"] == customCfgEnv
        })
        #expect(envInfo.agentEnvironment?["CLAUDE_CONFIG_DIR"] == customCfgEnv)

        // 5. Local fake `npx` wrapper spawning child claude with its own CLAUDE_CONFIG_DIR (no network).
        let npxProc = try spawn(fakeNpx.path, ["-y", "@anthropic-ai/claude-code"])
        let npxInfo = try #require(await waitForInspection(pid: npxProc.processIdentifier) {
            $0.detectedAgent == .claude && $0.agentPID != npxProc.processIdentifier
        })
        defer { killTree(npxProc, extraPID: npxInfo.agentPID) }
        #expect(npxInfo.agentPID != npxProc.processIdentifier)
        #expect(npxInfo.agentEnvironment?["CLAUDE_CONFIG_DIR"] == customCfgNpx)

        // 5b. Real Node script running an agent path (`node_modules/@anthropic-ai/claude-code/cli.js`), if local node exists.
        if let nodePath = ["/opt/homebrew/bin/node", "/usr/local/bin/node"].first(where: { FileManager.default.isExecutableFile(atPath: $0) }) {
            let customCfgNode = tempDir.appendingPathComponent("cfg-node", isDirectory: true).path
            let cliScript = tempDir.appendingPathComponent("node_modules/@anthropic-ai/claude-code/cli.js")
            try FileManager.default.createDirectory(at: cliScript.deletingLastPathComponent(), withIntermediateDirectories: true)
            try "setInterval(() => {}, 60000);\n".write(to: cliScript, atomically: true, encoding: .utf8)
            let nodeProc = try spawn(nodePath, [cliScript.path, "--session-id", "node-sess"], env: ["CLAUDE_CONFIG_DIR": customCfgNode])
            defer { killTree(nodeProc) }
            let nodeInfo = try #require(await waitForInspection(pid: nodeProc.processIdentifier) { $0.detectedAgent == .claude })
            #expect(nodeInfo.agentPID == nodeProc.processIdentifier)
            #expect(nodeInfo.agentEnvironment?["CLAUDE_CONFIG_DIR"] == customCfgNode)
            #expect(nodeInfo.resumedSessionID == "node-sess")
        }

        // 7. `sh -c` mentioning `claude` only in grep arguments produces neither agent nor launchHint.
        let grepSh = try spawn("/bin/sh", ["-c", "grep claude /dev/null; sleep 10"])
        defer { killTree(grepSh) }
        let grepInfo = try #require(ProcessInspector.inspectForeground(pgidOrPID: grepSh.processIdentifier))
        #expect(grepInfo.detectedAgent == nil)
        #expect(grepInfo.agentPID == nil)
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

    @Test("A script named like an agent is none, and a shell wrapper only provides a launch hint")
    func scriptsAndShells() {
        // `python3 pi.py` must NOT be misclassified as `.pi` agent.
        let piScript = ProcessDescriptor(pid: 10, ppid: 1, executablePath: "/usr/bin/python3", processName: "python3", arguments: ["python3", "pi.py"])
        #expect(AgentClassifier.classifyProcess(piScript) == nil)

        // Outer shell `-c` wrappers provide launch hints rather than claiming to be the real agent process.
        let envInShell = ProcessDescriptor(pid: 11, ppid: 1, executablePath: "/bin/sh", processName: "sh", arguments: ["sh", "-c", "env -u FOO claude"])
        #expect(AgentClassifier.classify(process: envInShell) == nil)

        let chainedShell = ProcessDescriptor(pid: 12, ppid: 1, executablePath: "/bin/sh", processName: "sh", arguments: ["sh", "-c", "cd /repo && claude --resume abc"])
        #expect(AgentClassifier.classify(process: chainedShell) == nil)
        // Whitespace in resume query is rejected as a session ID.
        #expect(AgentClassifier.resumedSessionID(arguments: ["claude", "--resume", "fix login bug"]) == nil)
    }

    @Test("Distinguishes idle interactive login shells from shells running commands or scripts")
    func shellCommandDetection() throws {
        #expect(!AgentClassifier.isShellRunningCommand(arguments: ["-zsh"]))
        #expect(!AgentClassifier.isShellRunningCommand(arguments: ["/bin/zsh", "-l"]))
        #expect(!AgentClassifier.isShellRunningCommand(arguments: ["/bin/bash", "--login", "-i"]))
        #expect(!AgentClassifier.isShellRunningCommand(arguments: ["/bin/bash", "--rcfile", "/tmp/ghostty.bash"]))
        #expect(!AgentClassifier.isShellRunningCommand(arguments: ["/opt/homebrew/bin/fish", "-C", "source init.fish"]))

        #expect(AgentClassifier.isShellRunningCommand(arguments: ["/bin/sh", "-c", "sleep 60"]))
        #expect(AgentClassifier.isShellRunningCommand(arguments: ["/bin/zsh", "-lc", "read x"]))
        #expect(AgentClassifier.isShellRunningCommand(arguments: ["/bin/bash", "./deploy.sh"]))
        #expect(AgentClassifier.isShellRunningCommand(arguments: ["/bin/sh", "-o", "pipefail", "./build.sh"]))

        // Live shell running `-c` counts as an active foreground job until it exits.
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/bin/sh")
        proc.arguments = ["-c", "read line"]
        let pipe = Pipe()
        proc.standardInput = pipe
        try proc.run()
        defer { if proc.isRunning { proc.terminate() } }

        #expect(ProcessInspector.hasForegroundJob(proc.processIdentifier))
        try pipe.fileHandleForWriting.close()
        proc.waitUntilExit()
        #expect(!ProcessInspector.hasForegroundJob(proc.processIdentifier))
    }
}
