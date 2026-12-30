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

    private static let maxRecursionDepth = 8

    private static let scriptRuntimes: Set<String> = [
        "node", "nodejs", "bun", "deno", "tsx", "ts-node",
        "python", "python3",
    ]

    private static let packageRunners: Set<String> = [
        "npx", "pnpx", "uvx",
    ]

    private static let subcommandRunners: Set<String> = [
        "pnpm", "yarn", "npm", "uv",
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

    /// Flags accepted by package runners (`npx`, `pnpx`, `uvx`) whose value is a package spec.
    private static let packageSpecFlags: Set<String> = [
        "-p", "--package", "--from", "--with",
    ]

    private static let packageSpecEqualsPrefixes: [String] = [
        "--package=", "--from=", "--with=",
    ]

    /// Flags accepted by package/subcommand runners whose value is NOT the command to run.
    private static let runnerFlagsTakingNonPackageValue: Set<String> = [
        "-C", "--dir", "--directory", "--cwd", "--prefix", "--project",
        "--python", "--python-preference", "--index-url", "--extra-index-url",
        "--config-file", "--cache-dir", "--env-file", "--registry",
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

    /// Result of classifying a single process descriptor.
    public enum ProcessClassification: Equatable, Sendable {
        /// The process itself is a direct agent binary or a script runtime (Node/Bun/etc.)
        /// executing a real agent script.
        case agent(AgentKind)
        /// A shell directly running an executable agent script file (e.g. `#!/bin/sh` shim,
        /// never `sh -c`). Lower priority than `.agent` so any real binary/runtime child wins.
        case scriptWrapper(AgentKind)
        /// An outer launcher (`sh -c`, `env`, `npx`/`pnpm`/`uvx`) that only provides a launch hint;
        /// never bind PID, environment, CWD, or exit-watching to this process.
        case launchHint(AgentKind)

        public var kind: AgentKind {
            switch self {
            case let .agent(kind), let .scriptWrapper(kind), let .launchHint(kind):
                kind
            }
        }
    }

    /// Result of parsing a coding agent invocation's resume/continue flags in a single pass.
    public struct ResumeInvocationInfo: Equatable, Sendable {
        public let isResuming: Bool
        public let sessionID: String?
        /// `true` when `sessionID` is a confirmed exact identifier (`--session-id`, `--session`,
        /// `--conversation`, `--conversation-id`, or a UUID passed to `--resume`/`-r`) rather than
        /// a search term.
        public let isExactSessionID: Bool

        public init(isResuming: Bool, sessionID: String?, isExactSessionID: Bool? = nil) {
            self.isResuming = isResuming
            self.sessionID = sessionID
            self.isExactSessionID = isExactSessionID ?? (sessionID != nil)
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
            return ResumeInvocationInfo(isResuming: false, sessionID: nil, isExactSessionID: false)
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
                    return ResumeInvocationInfo(isResuming: false, sessionID: nil, isExactSessionID: false)
                }
                agentArgs = scriptInvocation.agentArguments
            } else if let unwrapped = unwrapNonShellLauncher(
                launcher: base,
                arguments: Array(arguments.dropFirst()),
                depth: 0
            ) {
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
        var isExactID = false
        var idx = 0

        while idx < agentArgs.count {
            let arg = agentArgs[idx]
            if arg == "--" {
                break
            }
            let lower = arg.lowercased()
            if let flag = sessionFlags[lower] {
                isResuming = isResuming || flag.resumes
                idx += 1
                if flag.takesID, idx < agentArgs.count {
                    let candidate = agentArgs[idx]
                    if !candidate.hasPrefix("-") {
                        if extractedID == nil, let id = validSessionID(candidate),
                           flag.alwaysExactID || isUUID(id)
                        {
                            extractedID = id
                            isExactID = true
                        }
                        idx += 1
                    }
                }
                continue
            }
            if lower.hasPrefix("--"), let equals = arg.firstIndex(of: "="),
               let flag = sessionFlags[arg[..<equals].lowercased()]
            {
                isResuming = isResuming || flag.resumes
                if flag.takesID, extractedID == nil {
                    let value = String(arg[arg.index(after: equals)...])
                    if let id = validSessionID(value), flag.alwaysExactID || isUUID(id) {
                        extractedID = id
                        isExactID = true
                    }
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
        return ResumeInvocationInfo(isResuming: isResuming, sessionID: extractedID, isExactSessionID: isExactID)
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
        return launcher == "env"
            || scriptRuntimes.contains(launcher)
            || packageRunners.contains(launcher)
            || subcommandRunners.contains(launcher)
            || knownShells.contains(launcher)
    }

    /// Classifies a process descriptor, distinguishing real agent processes (direct binaries,
    /// script runtimes running real agent scripts, and direct executable script shims) from outer
    /// launchers (`sh -c`, `env`, `npx`, etc.) that only provide launch hints.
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
            return classifyShellArguments(remainingArgs)
        }
        return unwrapNonShellLauncher(launcher: launcher, arguments: remainingArgs, depth: 0)?.classification
    }

    /// Classifies a single process descriptor as a real running coding agent, or returns `nil`
    /// for plain shells, outer wrappers (`sh -c`, `env`, `npx`), and unrelated CLI tools.
    public static func classify(process: ProcessDescriptor) -> AgentKind? {
        switch classifyProcess(process) {
        case let .agent(kind), let .scriptWrapper(kind):
            kind
        case .launchHint, nil:
            nil
        }
    }

    /// Returns the agent kind hinted by an outer launcher process (`sh -c`, `env`, `npx`, etc.),
    /// or `nil` for real agent processes and unrelated commands.
    public static func launchHint(for process: ProcessDescriptor) -> AgentKind? {
        if case let .launchHint(kind) = classifyProcess(process) {
            return kind
        }
        return nil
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

    private static func unwrapNonShellLauncher(
        launcher: String,
        arguments: [String],
        depth: Int
    ) -> UnwrappedInvocation? {
        guard depth < maxRecursionDepth else { return nil }

        if launcher == "env" {
            return unwrapEnvArguments(arguments, depth: depth + 1)
        }
        if scriptRuntimes.contains(launcher) {
            return unwrapRuntimeArguments(launcher: launcher, arguments: arguments)
        }
        if packageRunners.contains(launcher) {
            return unwrapPackageRunnerArguments(arguments)
        }
        if subcommandRunners.contains(launcher) {
            return unwrapSubcommandRunnerArguments(arguments)
        }
        return nil
    }

    private static func unwrapEnvArguments(_ arguments: [String], depth: Int) -> UnwrappedInvocation? {
        guard depth < maxRecursionDepth else { return nil }

        var idx = 0
        while idx < arguments.count {
            let arg = arguments[idx]
            if arg == "--" {
                idx += 1
                break
            }
            if arg == "-S" {
                guard idx + 1 < arguments.count else { return nil }
                let hint = launchHintFromShellCommand(arguments[idx + 1])
                return UnwrappedInvocation(
                    classification: hint.map(ProcessClassification.launchHint),
                    agentArguments: []
                )
            }
            if arg == "-u" || arg == "--unset" || arg == "-C" || arg == "--chdir" {
                idx += 2
                continue
            }
            if arg.hasPrefix("-") {
                idx += 1
                continue
            }
            if arg.contains("=") && !arg.hasPrefix("/") && !arg.hasPrefix(".") {
                idx += 1
                continue
            }
            break
        }
        guard idx < arguments.count else { return nil }
        let target = arguments[idx]
        let rest = Array(arguments.dropFirst(idx + 1))
        if let match = matchCommandToken(target) {
            return UnwrappedInvocation(classification: .launchHint(match), agentArguments: rest)
        }
        if let targetBase = normalizedBasename(target) {
            if knownShells.contains(targetBase) {
                let kind = classifyShellArguments(rest)?.kind
                return UnwrappedInvocation(
                    classification: kind.map(ProcessClassification.launchHint),
                    agentArguments: []
                )
            }
            if let nested = unwrapNonShellLauncher(launcher: targetBase, arguments: rest, depth: depth + 1) {
                return UnwrappedInvocation(
                    classification: nested.classification.map { .launchHint($0.kind) },
                    agentArguments: nested.agentArguments
                )
            }
        }
        return UnwrappedInvocation(classification: nil, agentArguments: rest)
    }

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

    private static func unwrapPackageRunnerArguments(_ arguments: [String]) -> UnwrappedInvocation? {
        var idx = 0
        var matchedFromSpec: AgentKind?

        while idx < arguments.count {
            let arg = arguments[idx]
            if arg == "--" {
                idx += 1
                break
            }
            if packageSpecFlags.contains(arg) {
                if idx + 1 < arguments.count, matchedFromSpec == nil {
                    matchedFromSpec = matchPackageOrCommand(arguments[idx + 1])
                }
                idx += 2
                continue
            }
            if let equalsPrefix = packageSpecEqualsPrefixes.first(where: { arg.hasPrefix($0) }) {
                let value = String(arg.dropFirst(equalsPrefix.count))
                if matchedFromSpec == nil {
                    matchedFromSpec = matchPackageOrCommand(value)
                }
                idx += 1
                continue
            }
            if runnerFlagsTakingNonPackageValue.contains(arg) {
                idx += 2
                continue
            }
            if arg.hasPrefix("-") {
                idx += 1
                continue
            }
            break
        }

        if idx < arguments.count {
            let target = arguments[idx]
            let rest = Array(arguments.dropFirst(idx + 1))
            let kind = matchedFromSpec ?? matchPackageOrCommand(target)
            return UnwrappedInvocation(
                classification: kind.map(ProcessClassification.launchHint),
                agentArguments: rest
            )
        }
        if let matchedFromSpec {
            return UnwrappedInvocation(classification: .launchHint(matchedFromSpec), agentArguments: [])
        }
        return nil
    }

    private static func unwrapSubcommandRunnerArguments(_ arguments: [String]) -> UnwrappedInvocation? {
        var idx = 0
        while idx < arguments.count {
            let arg = arguments[idx]
            if runnerFlagsTakingNonPackageValue.contains(arg) {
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
        let subcommand = arguments[idx].lowercased()
        if subcommand == "tool", idx + 1 < arguments.count, arguments[idx + 1].lowercased() == "run" {
            return unwrapPackageRunnerArguments(Array(arguments.dropFirst(idx + 2)))
        }
        guard subcommand == "exec" || subcommand == "dlx" || subcommand == "run" else {
            return nil
        }
        return unwrapPackageRunnerArguments(Array(arguments.dropFirst(idx + 1)))
    }

    /// Distinguishes a direct executable script (`/bin/sh /path/to/pi ...`, returned as
    /// `.scriptWrapper`) from a `sh -c "..."` wrapper (only a `.launchHint`).
    private static func classifyShellArguments(_ arguments: [String]) -> ProcessClassification? {
        if let directScript = unwrapDirectShellScript(arguments) {
            return directScript.classification
        }
        var idx = 0
        while idx < arguments.count {
            let arg = arguments[idx]
            if arg == "--" {
                break
            }
            if arg == "-o" || arg == "+o" || arg == "-O" || arg == "+O" {
                idx += 2
                continue
            }
            if arg == "-c" || (arg.hasPrefix("-") && !arg.hasPrefix("--") && arg.contains("c")) {
                guard idx + 1 < arguments.count else { return nil }
                return launchHintFromShellCommand(arguments[idx + 1]).map(ProcessClassification.launchHint)
            }
            if arg.hasPrefix("-") || arg.hasPrefix("+") {
                idx += 1
                continue
            }
            break
        }
        return nil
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

    /// Lightweight launch-hint check for `sh -c "<command>"` / `env -S "<command>"`:
    /// inspects command-position words without full shell syntax parsing, so arguments to
    /// unrelated tools (`sh -c "grep claude README.md"`) never match.
    private static func launchHintFromShellCommand(_ command: String) -> AgentKind? {
        let separators = CharacterSet(charactersIn: ";|&\n\r")
        let quoteChars = CharacterSet(charactersIn: "\"'")
        for segment in command.components(separatedBy: separators) {
            let tokens = segment
                .split(whereSeparator: \.isWhitespace)
                .map { String($0).trimmingCharacters(in: quoteChars) }
                .filter { !$0.isEmpty }
            var idx = 0
            while idx < tokens.count {
                let token = tokens[idx]
                if token == "exec" || token == "command"
                    || (token.contains("=") && !token.hasPrefix("/") && !token.hasPrefix("."))
                {
                    idx += 1
                    continue
                }
                break
            }
            guard idx < tokens.count else { continue }
            let head = tokens[idx]
            let rest = Array(tokens.dropFirst(idx + 1))
            if let match = matchCommandToken(head) {
                return match
            }
            if let base = normalizedBasename(head),
               let nested = unwrapNonShellLauncher(launcher: base, arguments: rest, depth: 1)?.classification
            {
                return nested.kind
            }
        }
        return nil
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

    private static func matchCommandToken(_ token: String) -> AgentKind? {
        if let match = matchManagedPath(token) {
            return match
        }
        if let base = normalizedBasename(token), let match = matchDirectBinaryName(base) {
            return match
        }
        return nil
    }

    private static func matchPackageOrCommand(_ rawToken: String) -> AgentKind? {
        // Protect `@` inside filesystem paths (e.g. `/Users/me/work@2/script`).
        if rawToken.hasPrefix("/") || rawToken.hasPrefix("./") || rawToken.hasPrefix("../") || rawToken.hasPrefix("~/") {
            return matchCommandToken(rawToken)
        }

        // Strip version suffix like `@anthropic-ai/claude-code@1.2.3`,
        // ensuring `@` appears after any `/` scope separator.
        var package = rawToken[...]
        if let version = package.lastIndex(of: "@"), version > package.startIndex,
           !package[version...].contains("/")
        {
            package = package[..<version]
        }
        return matchCommandToken(String(package))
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
