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

/// Pure, syscall-free classifier identifying supported Coding Agents (`claude`, `codex`,
/// `pi`, `agy`) from process metadata and deriving concise project labels for the tab rail.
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

    /// Parses canonical or alias agent names.
    public static func parseAgentAlias(_ raw: String) -> AgentKind? {
        switch raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "shell":
            return .shell
        case "claude", "claude-code", "claude_code":
            return .claude
        case "codex", "codex-cli", "codex_cli":
            return .codex
        case "pi", "pi-coding-agent", "pi_coding_agent":
            return .pi
        case "agy", "antigravity", "antigravity-cli", "antigravity_cli":
            return .agy
        default:
            return nil
        }
    }

    /// Returns `true` when `name` refers to a known interactive shell (with or without leading `-`).
    public static func isKnownShell(_ name: String) -> Bool {
        let cleaned = stripLoginDash(name.trimmingCharacters(in: .whitespacesAndNewlines)).lowercased()
        return knownShells.contains(cleaned)
    }

    private static let resumeFlags: Set<String> = [
        "--resume", "-r", "--continue", "-c",
        "--conversation", "--conversation-id",
        "--session-id", "--session",
        "--thread-id", "--thread",
    ]

    private static let resumeEqualsPrefixes: [String] = [
        "--resume=", "--continue=",
        "--conversation=", "--conversation-id=",
        "--session-id=", "--session=",
        "--thread-id=", "--thread=",
    ]

    /// Agent CLI flags that consume a value argument (so e.g. `claude -p "resume"` or
    /// `claude --agent resume` is not misclassified as the `resume` subcommand).
    private static let nonResumeFlagsTakingValue: Set<String> = [
        "-p", "--print", "--prompt", "-m", "--model",
        "--profile", "--cwd", "-C", "--workdir", "--dir",
        "--output-format", "--input-format", "--permission-mode",
        "--max-turns", "--system-prompt", "--append-system-prompt",
        "--agent", "--agents", "-s", "--sandbox",
        "-a", "--ask-for-approval", "--mcp-config", "--add-dir",
        "--config", "--provider", "--tools", "--allowedtools", "--disallowedtools",
    ]

    /// Result of parsing a coding agent invocation's resume/continue flags in a single pass.
    public struct ResumeInvocationInfo: Equatable, Sendable {
        public let isResuming: Bool
        public let sessionID: String?

        public init(isResuming: Bool, sessionID: String?) {
            self.isResuming = isResuming
            self.sessionID = sessionID
        }
    }

    private struct UnwrappedInvocation {
        let inferredKind: AgentKind?
        let agentArguments: [String]
    }

    private static let resumeIDValueFlags: Set<String> = [
        "--resume", "-r",
        "--conversation", "--conversation-id",
        "--session-id", "--session",
        "--thread-id", "--thread",
    ]

    private static let resumeIDEqualsPrefixes: [String] = [
        "--resume=",
        "--conversation=", "--conversation-id=",
        "--session-id=", "--session=",
        "--thread-id=", "--thread=",
    ]

    /// Parses both whether an agent invocation explicitly resumes/continues an older session
    /// and any explicit conversation/session/thread ID in one unified pass.
    /// Properly unwraps login shells (`-zsh -c "..."`), `sh -c "..."`, `env`, package runners,
    /// and script runtimes, and treats `-c` as `--config` for Codex.
    public static func parseResumeInfo(
        arguments: [String],
        agentKind: AgentKind? = nil
    ) -> ResumeInvocationInfo {
        guard !arguments.isEmpty else {
            return ResumeInvocationInfo(isResuming: false, sessionID: nil)
        }

        let effectiveKind: AgentKind?
        let agentArgs: [String]
        let first = arguments[0]
        if (!isKnownShell(first) && first.hasPrefix("-")) || first.lowercased() == "resume" {
            effectiveKind = agentKind
            agentArgs = arguments
        } else if let base = normalizedBasename(first),
                  let unwrapped = unwrapLauncher(
                      launcher: base,
                      arguments: Array(arguments.dropFirst()),
                      depth: 0
                  )
        {
            effectiveKind = agentKind ?? unwrapped.inferredKind
            agentArgs = unwrapped.agentArguments
        } else {
            effectiveKind = agentKind ?? matchCommandToken(first)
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
        var idx = 0
        var sawPositional = false

        while idx < agentArgs.count {
            let arg = agentArgs[idx]
            if arg == "--" {
                break
            }
            let lower = arg.lowercased()
            // In Codex CLI, `-c <key=val>` is `--config`, not `--continue`.
            if lower == "-c", effectiveKind == .codex {
                idx += 2
                continue
            }
            if resumeIDValueFlags.contains(lower) {
                isResuming = true
                if extractedID == nil,
                   idx + 1 < agentArgs.count,
                   let id = validSessionID(agentArgs[idx + 1])
                {
                    extractedID = id
                    idx += 2
                    continue
                }
                idx += 1
                continue
            }
            if resumeFlags.contains(lower) {
                isResuming = true
                idx += 1
                continue
            }
            if let prefix = resumeIDEqualsPrefixes.first(where: { lower.hasPrefix($0) }) {
                isResuming = true
                if extractedID == nil {
                    let rawValue = String(arg.dropFirst(prefix.count))
                    extractedID = validSessionID(rawValue)
                }
                idx += 1
                continue
            }
            if resumeEqualsPrefixes.contains(where: { lower.hasPrefix($0) }) {
                isResuming = true
                idx += 1
                continue
            }
            if nonResumeFlagsTakingValue.contains(lower) {
                idx += 2
                continue
            }
            if arg.hasPrefix("-") {
                idx += 1
                continue
            }
            if !sawPositional {
                sawPositional = true
                if lower == "resume" {
                    isResuming = true
                    if extractedID == nil,
                       idx + 1 < agentArgs.count,
                       let id = validSessionID(agentArgs[idx + 1])
                    {
                        extractedID = id
                        idx += 2
                        continue
                    }
                }
            }
            idx += 1
        }
        return ResumeInvocationInfo(isResuming: isResuming, sessionID: extractedID)
    }

    /// Returns `true` if a coding agent's CLI `arguments` explicitly resume or continue an older
    /// session (`--resume`, `-r`, `--continue`, `-c`, `resume`, `--conversation`, `--session-id`).
    public static func isResumingSession(
        arguments: [String],
        agentKind: AgentKind? = nil
    ) -> Bool {
        parseResumeInfo(arguments: arguments, agentKind: agentKind).isResuming
    }

    /// Extracts an explicitly resumed conversation/session/thread ID from agent CLI arguments
    /// (e.g. `agy -r <cid>`, `agy --conversation=<cid>`, `claude --resume <sid>`, `codex resume <tid>`).
    public static func resumedSessionID(
        arguments: [String],
        agentKind: AgentKind? = nil
    ) -> String? {
        parseResumeInfo(arguments: arguments, agentKind: agentKind).sessionID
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

    /// Returns `true` when inspecting `argv` (`KERN_PROCARGS2`) could plausibly uncover a wrapped
    /// coding agent (i.e. shells, script runtimes, package runners, `env`, or unknown binary name).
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

    /// Classifies a single process descriptor as a known coding agent, or returns `nil`
    /// for plain shells and unrelated CLI tools (e.g. `git`, `vim`, `rg`).
    public static func classify(process: ProcessDescriptor) -> AgentKind? {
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
            return match
        }
        if let execPath = process.executablePath, let match = matchManagedPath(execPath) {
            return match
        }

        // 2. argv[0] basename or managed path.
        if let arg0Basename, let match = matchDirectBinaryName(arg0Basename) {
            return match
        }
        if let arg0 = process.arguments.first, let match = matchManagedPath(arg0) {
            return match
        }

        // 3. Kernel comm / process name fallback (16-32 char BSD process name).
        if let commName, let match = matchDirectBinaryName(commName) {
            return match
        }

        // 4. Inspect script/runtime/wrapper launchers (`node`, `bun`, `sh`, `env`, `npx`, ...).
        let launcher = execBasename ?? arg0Basename ?? commName
        guard let launcher, process.arguments.count > 1 else {
            return nil
        }

        let remainingArgs = Array(process.arguments.dropFirst())
        return unwrapLauncher(launcher: launcher, arguments: remainingArgs, depth: 0)?.inferredKind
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

    private static func unwrapLauncher(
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
        if knownShells.contains(launcher) {
            return unwrapShellArguments(arguments, depth: depth + 1)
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
                return unwrapShellCommandString(arguments[idx + 1], depth: depth + 1)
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
            return UnwrappedInvocation(inferredKind: match, agentArguments: rest)
        }
        if let targetBase = normalizedBasename(target),
           let nested = unwrapLauncher(launcher: targetBase, arguments: rest, depth: depth + 1)
        {
            return nested
        }
        return UnwrappedInvocation(inferredKind: nil, agentArguments: rest)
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
        return UnwrappedInvocation(inferredKind: matchScriptArgument(script), agentArguments: rest)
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
            return UnwrappedInvocation(inferredKind: kind, agentArguments: rest)
        }
        if let matchedFromSpec {
            return UnwrappedInvocation(inferredKind: matchedFromSpec, agentArguments: [])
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

    private static func unwrapShellArguments(_ arguments: [String], depth: Int) -> UnwrappedInvocation? {
        guard depth < maxRecursionDepth else { return nil }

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
                guard idx + 1 < arguments.count else { return nil }
                return unwrapShellCommandString(arguments[idx + 1], depth: depth + 1)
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
        return UnwrappedInvocation(inferredKind: matchScriptArgument(script), agentArguments: rest)
    }

    /// Inspects simple commands inside a `sh -c "..."` string (supporting chained commands like
    /// `cd /repo && claude --resume abc`, skipping `exec`, `command`, and leading `KEY=VAL` env
    /// assignments) while ensuring arguments to non-agent commands (`sh -c "grep claude README.md"`)
    /// never trigger a false match.
    private static func unwrapShellCommandString(_ command: String, depth: Int) -> UnwrappedInvocation? {
        guard depth < maxRecursionDepth else { return nil }

        let segments = splitShellSimpleCommands(command)
        var fallbackArgs: [String]?

        for tokens in segments {
            var idx = 0
            while idx < tokens.count {
                let token = tokens[idx]
                if token == "exec" || token == "command" {
                    idx += 1
                    continue
                }
                if token.contains("=") && !token.hasPrefix("/") && !token.hasPrefix(".") {
                    idx += 1
                    continue
                }
                break
            }
            guard idx < tokens.count else { continue }
            let first = tokens[idx]
            let rest = Array(tokens.dropFirst(idx + 1))
            if fallbackArgs == nil {
                fallbackArgs = rest
            }
            if let match = matchCommandToken(first) {
                return UnwrappedInvocation(inferredKind: match, agentArguments: rest)
            }
            if let base = normalizedBasename(first),
               let nested = unwrapLauncher(launcher: base, arguments: rest, depth: depth + 1),
               nested.inferredKind != nil
            {
                return nested
            }
        }
        return fallbackArgs.map { UnwrappedInvocation(inferredKind: nil, agentArguments: $0) }
    }

    /// Splits a shell command string into simple command token lists separated by unquoted
    /// control operators (`;`, `|`, `||`, `&&`, `&`).
    private static func splitShellSimpleCommands(_ command: String) -> [[String]] {
        var segments: [[String]] = []
        var tokens: [String] = []
        var current = ""
        var quote: Character?
        var idx = command.startIndex

        while idx < command.endIndex {
            let ch = command[idx]
            let nextIdx = command.index(after: idx)

            if let activeQuote = quote {
                if activeQuote == "\"", ch == "\\", nextIdx < command.endIndex {
                    let escaped = command[nextIdx]
                    if escaped == "\"" || escaped == "\\" || escaped == "$" || escaped == "`" {
                        current.append(escaped)
                    } else {
                        current.append(ch)
                        current.append(escaped)
                    }
                    idx = command.index(after: nextIdx)
                    continue
                }
                if ch == activeQuote {
                    quote = nil
                } else {
                    current.append(ch)
                }
            } else if ch == "\\", nextIdx < command.endIndex {
                current.append(command[nextIdx])
                idx = command.index(after: nextIdx)
                continue
            } else if ch == "'" || ch == "\"" {
                quote = ch
            } else if ch == "\n" || ch == "\r" || ch == ";" || ch == "|" || ch == "&" {
                if !current.isEmpty {
                    tokens.append(current)
                    current.removeAll(keepingCapacity: true)
                }
                if !tokens.isEmpty {
                    segments.append(tokens)
                    tokens.removeAll(keepingCapacity: true)
                }
                if (ch == "|" || ch == "&"), nextIdx < command.endIndex, command[nextIdx] == ch {
                    idx = command.index(after: nextIdx)
                    continue
                }
            } else if ch.isWhitespace {
                if !current.isEmpty {
                    tokens.append(current)
                    current.removeAll(keepingCapacity: true)
                }
            } else {
                current.append(ch)
            }
            idx = nextIdx
        }
        if !current.isEmpty {
            tokens.append(current)
        }
        if !tokens.isEmpty {
            segments.append(tokens)
        }
        return segments
    }

    // MARK: - Token & Path Matchers

    private static func matchDirectBinaryName(_ name: String) -> AgentKind? {
        switch name {
        case "claude", "claude-code":
            return .claude
        case "codex", "codex-cli":
            return .codex
        case "pi", "pi-coding-agent":
            return .pi
        case "agy", "antigravity", "antigravity-cli":
            return .agy
        default:
            // Platform-suffixed native builds (e.g. `codex-aarch64-apple-darwin`, `claude-darwin-arm64`).
            if name.hasPrefix("codex-") && isPlatformBinarySuffix(name) {
                return .codex
            }
            if name.hasPrefix("claude-") && isPlatformBinarySuffix(name) {
                return .claude
            }
            return nil
        }
    }

    private static func isPlatformBinarySuffix(_ name: String) -> Bool {
        name.contains("darwin") || name.contains("arm64") || name.contains("aarch64") || name.contains("x86_64")
    }

    private static func matchManagedPath(_ rawPath: String) -> AgentKind? {
        let lower = rawPath.lowercased()
        if lower.contains("/claude/versions/")
            || lower.contains("/@anthropic-ai/claude-code/")
            || lower.contains("/claude-code/cli.")
            || lower.contains("/node_modules/.bin/claude") {
            return .claude
        }
        if lower.contains("/@openai/codex/")
            || lower.contains("/codex/versions/")
            || lower.contains("/node_modules/.bin/codex") {
            return .codex
        }
        if lower.contains("/.pi/agent/")
            || (lower.contains("/node_modules/") && lower.contains("/pi-coding-agent/"))
            || lower.contains("/node_modules/.bin/pi") {
            return .pi
        }
        if lower.contains("/.gemini/antigravity-cli/")
            || (lower.contains("/node_modules/") && lower.contains("/antigravity-cli/"))
            || lower.contains("/node_modules/.bin/agy") {
            return .agy
        }
        return nil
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

        // Strip version suffix like `@openai/codex@latest` or `@anthropic-ai/claude-code@1.2.3`,
        // ensuring `@` appears after any `/` scope separator.
        let lower = rawToken.lowercased()
        let withoutVersion: String
        if let atIndex = lower.lastIndex(of: "@"), atIndex > lower.startIndex {
            let lastSlash = lower.lastIndex(of: "/")
            if lastSlash == nil || atIndex > lastSlash! {
                withoutVersion = String(lower[..<atIndex])
            } else {
                withoutVersion = lower
            }
        } else {
            withoutVersion = lower
        }

        if withoutVersion == "@anthropic-ai/claude-code" || withoutVersion == "claude-code" || withoutVersion == "claude" {
            return .claude
        }
        if withoutVersion == "@openai/codex" || withoutVersion == "codex" || withoutVersion == "codex-cli" {
            return .codex
        }
        if withoutVersion.hasSuffix("/pi-coding-agent") || withoutVersion == "pi-coding-agent" || withoutVersion == "pi" {
            return .pi
        }
        if withoutVersion == "agy" || withoutVersion == "antigravity" || withoutVersion == "antigravity-cli" {
            return .agy
        }
        return matchCommandToken(rawToken)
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
