import Darwin
import Foundation

/// Snapshot of a single OS process obtained via Darwin `libproc` and `KERN_PROCARGS2`.
public struct ProcessDescriptor: Equatable, Sendable {
    public let pid: pid_t
    public let ppid: pid_t
    public let executablePath: String?
    public let processName: String?
    public let arguments: [String]
    public let workingDirectory: String?
    public let startTime: Date?

    public init(
        pid: pid_t,
        ppid: pid_t = 0,
        executablePath: String? = nil,
        processName: String? = nil,
        arguments: [String] = [],
        workingDirectory: String? = nil,
        startTime: Date? = nil
    ) {
        self.pid = pid
        self.ppid = ppid
        self.executablePath = executablePath
        self.processName = processName
        self.arguments = arguments
        self.workingDirectory = workingDirectory
        self.startTime = startTime
    }
}

/// Pure, syscall-free classifier identifying supported Coding Agents (`claude`, `pi`,
/// `agy`) from process metadata and deriving concise project labels for the tab rail.
public enum AgentClassifier {
    /// Canonical interactive shell binary names (without leading login `-`).
    public static let knownShells: Set<String> = [
        "sh", "dash", "bash", "zsh", "fish", "nu", "ksh", "csh", "tcsh",
    ]

    private static let scriptRuntimes: Set<String> = [
        "node", "nodejs", "bun", "deno", "tsx", "ts-node",
        "python", "python3",
    ]

    private static let ignoredHelpers: Set<String> = [
        "mewty",
    ]

    /// Runtime flags that consume the immediately following argument token.
    /// Inline evaluation flags (`-e`/`--eval`/`-p`/`--print`, and Python `-c`) are handled
    /// explicitly in `unwrapRuntimeArguments` to bail out rather than inspecting arbitrary code.
    private static let runtimeFlagsTakingValue: Set<String> = [
        "-r", "--require", "--import", "--loader", "--experimental-loader",
        "--preload", "--conditions", "-C", "--cwd", "--env-file",
        "--config", "-c", "--inspect", "--inspect-brk",
    ]

    private static let agents: [(kind: AgentKind, descriptor: AgentDescriptor)] =
        AgentKind.codingAgents.compactMap { kind in kind.descriptor.map { (kind, $0) } }

    private static let kindsByName: [String: AgentKind] = Dictionary(
        uniqueKeysWithValues: agents.flatMap { agent in agent.descriptor.names.map { ($0, agent.kind) } }
    )

    /// Parses the name of an agent as settings and recipes may spell it.
    public static func parseAgentAlias(_ raw: String) -> AgentKind? {
        let name = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return name == "shell" ? .shell : kindsByName[name.replacingOccurrences(of: "_", with: "-")]
    }

    /// Returns `true` when `name` refers to a known interactive shell (with or without leading `-`).
    public static func isKnownShell(_ name: String) -> Bool {
        let cleaned = stripLoginDash(name.trimmingCharacters(in: .whitespacesAndNewlines)).lowercased()
        return knownShells.contains(cleaned)
    }

    /// Returns `true` when a known shell invocation is running a command (`-c`) or script file
    /// rather than sitting as an interactive login shell.
    public static func isShellRunningCommand(arguments: [String]) -> Bool {
        guard arguments.count > 1 else { return false }
        let shellName = normalizedBasename(arguments[0]) ?? ""
        var idx = 1
        while idx < arguments.count {
            let arg = arguments[idx]
            if arg == "--" {
                return idx + 1 < arguments.count
            }
            if arg == "-o" || arg == "+o" || arg == "-O" || arg == "+O"
                || arg == "--rcfile" || arg == "--init-file"
                || arg == "--config" || arg == "--env-config"
                || (shellName == "fish" && (arg == "-C" || arg == "--init-command"))
            {
                idx += 2
                continue
            }
            if arg == "-c" || arg == "--command" {
                return true
            }
            if arg.hasPrefix("-") && !arg.hasPrefix("--") {
                if arg.dropFirst().contains("c") {
                    return true
                }
                idx += 1
                continue
            }
            if arg.hasPrefix("+") || arg.hasPrefix("--") {
                idx += 1
                continue
            }
            return true
        }
        return false
    }

    /// Result of classifying a single process descriptor.
    public enum ProcessClassification: Equatable, Sendable {
        /// The process itself is a direct agent binary or a script runtime (Node/Bun/etc.)
        /// executing a real agent script.
        case agent(AgentKind)
        /// A shell directly running an executable agent script file (e.g. `#!/bin/sh` shim,
        /// never `sh -c`). Lower priority than `.agent` so any real binary/runtime child wins.
        case scriptWrapper(AgentKind)
    }

    /// Result of parsing a coding agent invocation's resume/continue flags in a single pass.
    /// `sessionID` is only populated for confirmed exact identifiers (`--session-id`, `--session`,
    /// `--conversation`, `--conversation-id`, or a UUID passed to `--resume`/`-r`), never search terms.
    public struct ResumeInvocationInfo: Equatable, Sendable {
        public let isResuming: Bool
        public let sessionID: String?
        public let sessionPath: String?
        /// `true` when the CLI explicitly targeted a specific session (`--session`, `--session-id`,
        /// `--conversation`, `--conversation-id`, or a UUID passed to `--resume`/`-r`). When `true`,
        /// transcript discovery must never fall back to guessing an unrelated recent log.
        public let hasExplicitSessionTarget: Bool

        public init(
            isResuming: Bool,
            sessionID: String?,
            sessionPath: String? = nil,
            hasExplicitSessionTarget: Bool? = nil
        ) {
            self.isResuming = isResuming
            self.sessionID = sessionID
            self.sessionPath = sessionPath
            self.hasExplicitSessionTarget = hasExplicitSessionTarget ?? (sessionID != nil || sessionPath != nil)
        }
    }

    /// What a flag says about the session an agent is started with.
    private struct SessionFlag {
        /// Goes on with an older session rather than starting a new one.
        let resumes: Bool
        /// May be followed by an ID (also as `--flag=<id>`).
        let takesID: Bool
        /// `true` when any valid single-token value is unambiguously an exact session ID;
        /// `false` when the value may be a search term unless it has UUID form (e.g. `--resume`).
        let alwaysExactID: Bool
    }

    /// The flags of all agents together: none gives another one's flag a different meaning.
    private static let sessionFlags: [String: SessionFlag] = [
        "--resume": SessionFlag(resumes: true, takesID: true, alwaysExactID: false),
        "-r": SessionFlag(resumes: true, takesID: true, alwaysExactID: false),
        "--session": SessionFlag(resumes: true, takesID: true, alwaysExactID: true),
        "--conversation": SessionFlag(resumes: true, takesID: true, alwaysExactID: true),
        "--conversation-id": SessionFlag(resumes: true, takesID: true, alwaysExactID: true),
        "--continue": SessionFlag(resumes: true, takesID: false, alwaysExactID: false),
        "-c": SessionFlag(resumes: true, takesID: false, alwaysExactID: false),
        // Names the session to write, which the agent creates unless it exists.
        "--session-id": SessionFlag(resumes: false, takesID: true, alwaysExactID: true),
    ]

    /// Agent CLI flags that consume a value argument (so e.g. `claude -p "--resume"` is not
    /// taken to resume a session).
    private static let nonResumeFlagsTakingValue: Set<String> = [
        "-p", "--print", "--prompt", "-m", "--model",
        "--cwd", "--workdir", "--dir",
        "--output-format", "--input-format", "--permission-mode",
        "--max-turns", "--system-prompt", "--append-system-prompt",
        "--agent", "--agents", "--mcp-config", "--add-dir",
        "--provider", "--tools", "--allowedtools", "--disallowedtools",
        "--session-dir",
    ]

    private struct UnwrappedInvocation {
        let classification: ProcessClassification?
        let agentArguments: [String]
    }

    /// Returns `true` for canonical RFC 4122 UUID strings (`8-4-4-4-12` hex digits).
    public static func isUUID(_ raw: String) -> Bool {
        let bytes = Array(raw.utf8)
        guard bytes.count == 36 else { return false }
        for index in 0 ..< 36 {
            let byte = bytes[index]
            if index == 8 || index == 13 || index == 18 || index == 23 {
                guard byte == 0x2D else { return false } // '-'
            } else {
                let isDigit = (byte >= 0x30 && byte <= 0x39)
                let isUpperHex = (byte >= 0x41 && byte <= 0x46)
                let isLowerHex = (byte >= 0x61 && byte <= 0x66)
                guard isDigit || isUpperHex || isLowerHex else { return false }
            }
        }
        return true
    }

    /// Parses both whether an agent invocation explicitly resumes/continues an older session
    /// and any explicit exact conversation/session ID in one unified pass. An ID given with
    /// `--session-id` does not count as resuming.
    ///
    /// Distinguishes shell `-c` from an agent's `-c` (`--continue`), honors `--` to stop flag
    /// parsing, and refuses to treat arbitrary non-UUID `--resume` words as exact UUIDs.
    public static func parseResumeInfo(arguments: [String]) -> ResumeInvocationInfo {
        guard !arguments.isEmpty else {
            return ResumeInvocationInfo(isResuming: false, sessionID: nil)
        }

        let agentArgs: [String]
        let first = arguments[0]
        if !isKnownShell(first), first.hasPrefix("-") {
            agentArgs = arguments
        } else if let base = normalizedBasename(first) {
            if knownShells.contains(base) {
                // Direct script invocation (`/bin/sh /path/to/pi -c`) forwards script arguments;
                // shell `-c` wrappers do not expose real agent flags (the child process carries them).
                guard let scriptInvocation = unwrapDirectShellScript(Array(arguments.dropFirst())) else {
                    return ResumeInvocationInfo(isResuming: false, sessionID: nil)
                }
                agentArgs = scriptInvocation.agentArguments
            } else if scriptRuntimes.contains(base),
                      let unwrapped = unwrapRuntimeArguments(launcher: base, arguments: Array(arguments.dropFirst()))
            {
                agentArgs = unwrapped.agentArguments
            } else {
                agentArgs = Array(arguments.dropFirst())
            }
        } else {
            agentArgs = Array(arguments.dropFirst())
        }

        func validSessionID(_ raw: String) -> String? {
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty,
                  !trimmed.hasPrefix("-"),
                  !trimmed.contains("/"),
                  !trimmed.contains(".."),
                  !trimmed.contains(where: \.isWhitespace)
            else { return nil }
            return trimmed
        }

        var isResuming = false
        var extractedID: String?
        var sessionPath: String?
        var hasExplicitTarget = false

        func readTarget(_ candidate: String, flag: SessionFlag, name: String) {
            if flag.alwaysExactID {
                hasExplicitTarget = true
            }
            guard extractedID == nil, sessionPath == nil else { return }
            if name == "--session",
               candidate.contains("/") || candidate.contains("\\") || candidate.lowercased().hasSuffix(".jsonl")
            {
                sessionPath = candidate
                hasExplicitTarget = true
            } else if let id = validSessionID(candidate), flag.alwaysExactID || isUUID(id) {
                extractedID = id
                hasExplicitTarget = true
            }
        }

        var idx = 0

        while idx < agentArgs.count {
            let arg = agentArgs[idx]
            if arg == "--" {
                break
            }
            let lower = arg.lowercased()
            if let flag = sessionFlags[lower] {
                isResuming = isResuming || flag.resumes
                if flag.alwaysExactID {
                    hasExplicitTarget = true
                }
                idx += 1
                if flag.takesID, idx < agentArgs.count {
                    let candidate = agentArgs[idx]
                    if !candidate.hasPrefix("-") {
                        readTarget(candidate, flag: flag, name: lower)
                        idx += 1
                    }
                }
                continue
            }
            if lower.hasPrefix("--"), let equals = arg.firstIndex(of: "="),
               let flag = sessionFlags[arg[..<equals].lowercased()]
            {
                isResuming = isResuming || flag.resumes
                if flag.alwaysExactID {
                    hasExplicitTarget = true
                }
                if flag.takesID {
                    let value = String(arg[arg.index(after: equals)...])
                    readTarget(value, flag: flag, name: arg[..<equals].lowercased())
                }
                idx += 1
                continue
            }
            if nonResumeFlagsTakingValue.contains(lower) {
                idx += 2
                continue
            }
            idx += 1
        }
        return ResumeInvocationInfo(
            isResuming: isResuming,
            sessionID: extractedID,
            sessionPath: sessionPath,
            hasExplicitSessionTarget: hasExplicitTarget
        )
    }

    /// Returns `true` if a coding agent's CLI `arguments` explicitly resume or continue an older
    /// session (`--resume`, `-r`, `--continue`, `-c`, `--conversation`, `--session`).
    public static func isResumingSession(arguments: [String]) -> Bool {
        parseResumeInfo(arguments: arguments).isResuming
    }

    /// Extracts the exact conversation/session ID named in agent CLI arguments
    /// (e.g. `agy -r <uuid>`, `agy --conversation=<cid>`, `claude --resume <uuid>`, `pi --session <sid>`).
    public static func resumedSessionID(arguments: [String]) -> String? {
        parseResumeInfo(arguments: arguments).sessionID
    }

    /// Returns `true` if the executable/comm refers to Mewty's own binary.
    internal static func isIgnoredHelper(executablePath: String?, processName: String?) -> Bool {
        if let execBase = normalizedBasename(executablePath), ignoredHelpers.contains(execBase) {
            return true
        }
        if let comm = processName.map({ stripLoginDash($0).lowercased() }), ignoredHelpers.contains(comm) {
            return true
        }
        return false
    }

    /// Returns `true` when inspecting `argv` (`KERN_PROCARGS2`) could plausibly uncover a script
    /// runtime agent or a launcher hint (shells, runtimes, package runners, `env`, or unknown binary).
    /// Allows `ProcessInspector` to skip expensive `KERN_PROCARGS2` syscalls on leaf child tools
    /// like `git`, `rg`, `swiftc`, or MCP/LSP helper binaries.
    internal static func needsArgumentsForClassification(
        executablePath: String?,
        processName: String?
    ) -> Bool {
        guard let launcher = normalizedBasename(executablePath)
            ?? processName.map({ stripLoginDash($0).lowercased() })
        else {
            return true
        }
        return scriptRuntimes.contains(launcher) || knownShells.contains(launcher)
    }

    /// Classifies a process descriptor, distinguishing real agent processes (direct binaries,
    /// script runtimes running real agent scripts, and direct executable script shims) from outer
    /// launchers (`sh -c`, `env`, `npx`, etc.), which are not agents.
    public static func classifyProcess(_ process: ProcessDescriptor) -> ProcessClassification? {
        let execBasename = normalizedBasename(process.executablePath)
        let arg0Basename = normalizedBasename(process.arguments.first)
        let commName = process.processName.map { stripLoginDash($0).lowercased() }

        // Never misclassify Mewty's own binary.
        if let execBasename, ignoredHelpers.contains(execBasename) { return nil }
        if let arg0Basename, ignoredHelpers.contains(arg0Basename) { return nil }
        if let commName, ignoredHelpers.contains(commName) { return nil }

        // 1. Direct executable basename or managed install path (handles symlinks like
        //    `~/.local/bin/claude -> ~/.local/share/claude/versions/2.1.x`).
        if let execBasename, let match = matchDirectBinaryName(execBasename) {
            return .agent(match)
        }
        if let execPath = process.executablePath, let match = matchManagedPath(execPath) {
            return .agent(match)
        }

        // 2. argv[0] basename or managed path.
        if let arg0Basename, let match = matchDirectBinaryName(arg0Basename) {
            return .agent(match)
        }
        if let arg0 = process.arguments.first, let match = matchManagedPath(arg0) {
            return .agent(match)
        }

        // 3. Kernel comm / process name fallback (16-32 char BSD process name).
        if let commName, let match = matchDirectBinaryName(commName) {
            return .agent(match)
        }

        // 4. Inspect script runtimes (`node`, `bun`, ...), direct executable shell scripts,
        //    and outer wrappers (`sh -c`, `env`, `npx`, ...).
        let launcher = execBasename ?? arg0Basename ?? commName
        guard let launcher, process.arguments.count > 1 else {
            return nil
        }

        let remainingArgs = Array(process.arguments.dropFirst())
        if knownShells.contains(launcher) {
            return unwrapDirectShellScript(remainingArgs)?.classification
        }
        guard scriptRuntimes.contains(launcher) else { return nil }
        return unwrapRuntimeArguments(launcher: launcher, arguments: remainingArgs)?.classification
    }

    /// Classifies a single process descriptor as a real running coding agent, or returns `nil`
    /// for plain shells, outer wrappers (`sh -c`, `env`, `npx`), and unrelated CLI tools.
    public static func classify(process: ProcessDescriptor) -> AgentKind? {
        switch classifyProcess(process) {
        case let .agent(kind), let .scriptWrapper(kind):
            kind
        case nil:
            nil
        }
    }

    /// Computes the concise project label displayed in the tab rail:
    /// Git repository root basename when inside a repo, `~` for home, or directory basename.
    ///
    /// Pass a pre-resolved `gitRoot` (from `GitInfoReader.read(for:)`) to avoid walking `.git`
    /// directories twice; when `gitRoot` is `nil`, resolves via `GitInfoReader.findGitRoot(for:)`.
    public static func projectName(
        for workingDirectory: String,
        gitRoot: String? = nil,
        homeDirectory: String = NSHomeDirectory()
    ) -> String {
        let normalizedDir = PathUtils.normalize(workingDirectory)
        let resolvedRoot: String?
        if let gitRoot {
            resolvedRoot = gitRoot.isEmpty ? nil : gitRoot
        } else {
            resolvedRoot = GitInfoReader.findGitRoot(for: normalizedDir)
        }
        return deriveProjectName(
            normalizedDir: normalizedDir,
            rawGitRoot: resolvedRoot,
            homeDirectory: homeDirectory
        )
    }

    /// Overload accepting a custom `gitRootResolver` closure (useful for deterministic unit tests).
    public static func projectName(
        for workingDirectory: String,
        homeDirectory: String = NSHomeDirectory(),
        gitRootResolver: (String) -> String?
    ) -> String {
        let normalizedDir = PathUtils.normalize(workingDirectory)
        return deriveProjectName(
            normalizedDir: normalizedDir,
            rawGitRoot: gitRootResolver(normalizedDir),
            homeDirectory: homeDirectory
        )
    }

    private static func deriveProjectName(
        normalizedDir: String,
        rawGitRoot: String?,
        homeDirectory: String
    ) -> String {
        let normalizedHome = PathUtils.normalize(homeDirectory)

        if let rawGitRoot {
            let gitRoot = PathUtils.normalize(rawGitRoot)
            if gitRoot != "/" && (gitRoot != normalizedHome || normalizedDir == normalizedHome) {
                if gitRoot == normalizedHome {
                    return "~"
                }
                let rootName = (gitRoot as NSString).lastPathComponent
                if !rootName.isEmpty {
                    return rootName
                }
            }
        }

        if normalizedDir == normalizedHome {
            return "~"
        }
        if normalizedDir == "/" {
            return "/"
        }
        let last = (normalizedDir as NSString).lastPathComponent
        return last.isEmpty ? normalizedDir : last
    }

    // MARK: - Unified Launcher Unwrapping Helpers

    private static func unwrapRuntimeArguments(launcher: String, arguments: [String]) -> UnwrappedInvocation? {
        var idx = 0
        // `bun run <script>` or `deno run <script>`
        if (launcher == "bun" || launcher == "deno"), let first = arguments.first, first == "run" {
            idx = 1
        }

        while idx < arguments.count {
            let arg = arguments[idx]
            if arg == "--" {
                idx += 1
                break
            }
            if arg == "-e" || arg == "--eval" || arg == "-p" || arg == "--print"
                || ((launcher == "python" || launcher == "python3") && arg == "-c")
            {
                // Inline eval code is not a script file target; do not guess from arbitrary code.
                return nil
            }
            if runtimeFlagsTakingValue.contains(arg) {
                idx += 2
                continue
            }
            if arg.hasPrefix("-") {
                idx += 1
                continue
            }
            break
        }

        guard idx < arguments.count else { return nil }
        let script = arguments[idx]
        let rest = Array(arguments.dropFirst(idx + 1))
        return UnwrappedInvocation(
            classification: matchScriptArgument(script).map(ProcessClassification.agent),
            agentArguments: rest
        )
    }

    /// Parses `/bin/sh [flags] <script-path> [script-args...]` (excluding `-c` command strings).
    private static func unwrapDirectShellScript(_ arguments: [String]) -> UnwrappedInvocation? {
        var idx = 0
        while idx < arguments.count {
            let arg = arguments[idx]
            if arg == "--" {
                idx += 1
                break
            }
            if arg == "-o" || arg == "+o" || arg == "-O" || arg == "+O" {
                idx += 2
                continue
            }
            if arg == "-c" || (arg.hasPrefix("-") && !arg.hasPrefix("--") && arg.contains("c")) {
                return nil
            }
            if arg.hasPrefix("-") || arg.hasPrefix("+") {
                idx += 1
                continue
            }
            break
        }
        guard idx < arguments.count else { return nil }
        let script = arguments[idx]
        let rest = Array(arguments.dropFirst(idx + 1))
        return UnwrappedInvocation(
            classification: matchScriptArgument(script).map(ProcessClassification.scriptWrapper),
            agentArguments: rest
        )
    }

    // MARK: - Token & Path Matchers

    private static func matchDirectBinaryName(_ name: String) -> AgentKind? {
        if let kind = kindsByName[name] { return kind }
        guard isPlatformBinarySuffix(name) else { return nil }
        return agents.first { $0.descriptor.platformBuildPrefix.map(name.hasPrefix) == true }?.kind
    }

    private static func isPlatformBinarySuffix(_ name: String) -> Bool {
        name.contains("darwin") || name.contains("arm64") || name.contains("aarch64") || name.contains("x86_64")
    }

    private static func matchManagedPath(_ rawPath: String) -> AgentKind? {
        let lower = rawPath.lowercased()
        return agents.first { agent in
            agent.descriptor.installationPaths.contains { $0.allSatisfy(lower.contains) }
        }?.kind
    }

    private static func matchScriptArgument(_ arg: String) -> AgentKind? {
        if let match = matchManagedPath(arg) {
            return match
        }
        if let base = normalizedBasename(arg) {
            let stem = stripScriptExtension(base)
            // Do not match ultra-short `.pi` from stripped generic script names like `pi.py` or `pi.js`.
            if stem != base && stem == "pi" {
                return nil
            }
            if let match = matchDirectBinaryName(stem) {
                return match
            }
        }
        return nil
    }

    private static func normalizedBasename(_ path: String?) -> String? {
        guard let path, !path.isEmpty else { return nil }
        let last = (path as NSString).lastPathComponent
        let cleaned = stripLoginDash(last).lowercased()
        return cleaned.isEmpty ? nil : cleaned
    }

    private static func stripLoginDash(_ name: String) -> String {
        name.hasPrefix("-") ? String(name.dropFirst()) : name
    }

    private static func stripScriptExtension(_ filename: String) -> String {
        for ext in [".mjs", ".cjs", ".js", ".ts", ".sh", ".py"] where filename.hasSuffix(ext) {
            return String(filename.dropLast(ext.count))
        }
        return filename
    }
}
