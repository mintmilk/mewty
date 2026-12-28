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
        "mewty", "mewty-hook",
    ]

    /// Runtime flags that consume the immediately following argument token.
    private static let runtimeFlagsTakingValue: Set<String> = [
        "-r", "--require", "--import", "--loader", "--experimental-loader",
        "--preload", "--conditions", "-C", "--cwd", "--env-file",
        "--config", "-c", "--inspect", "--inspect-brk",
        "-e", "--eval", "-p", "--print",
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

    /// Parses canonical or alias agent names (used by Hook decoding and CLI tools).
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

    /// Agent CLI flags that consume a value argument (so e.g. `claude -p "resume"` is not
    /// misclassified as the `resume` subcommand).
    private static let nonResumeFlagsTakingValue: Set<String> = [
        "-p", "--print", "--prompt", "-m", "--model",
        "--profile", "--cwd", "-C", "--workdir", "--dir",
        "--output-format", "--input-format", "--permission-mode",
        "--max-turns", "--system-prompt", "--append-system-prompt",
    ]

    /// Returns `true` if a coding agent's CLI `arguments` explicitly resume or continue an older
    /// session (`--resume`, `-r`, `--continue`, `-c`, `resume`, `--conversation`, `--session-id`).
    /// Properly unwraps shell (`sh -c "..."`), `env`, and runtime (`node ...`) launchers so a
    /// wrapper's own `-c` or `-r` flag never causes a false positive.
    public static func isResumingSession(arguments: [String]) -> Bool {
        isResumingSession(arguments: arguments, depth: 0)
    }

    private static func isResumingSession(arguments: [String], depth: Int) -> Bool {
        guard !arguments.isEmpty, depth < maxRecursionDepth else { return false }

        // Unwrap leading shell / env / script runtime wrappers before inspecting agent flags.
        if let first = arguments.first, !first.hasPrefix("-"), let base = normalizedBasename(first) {
            if base == "env" {
                var idx = 1
                while idx < arguments.count {
                    let arg = arguments[idx]
                    if arg == "--" { idx += 1; break }
                    if arg == "-u" || arg == "--unset" || arg == "-C" || arg == "--chdir" || arg == "-S" {
                        idx += 2; continue
                    }
                    if arg.hasPrefix("-") { idx += 1; continue }
                    if arg.contains("=") && !arg.hasPrefix("/") && !arg.hasPrefix(".") {
                        idx += 1; continue
                    }
                    break
                }
                guard idx < arguments.count else { return false }
                return isResumingSession(arguments: Array(arguments.dropFirst(idx)), depth: depth + 1)
            }

            if knownShells.contains(base) {
                var idx = 1
                while idx < arguments.count {
                    let arg = arguments[idx]
                    if arg == "--" { idx += 1; break }
                    if arg == "-o" || arg == "+o" || arg == "-O" || arg == "+O" {
                        idx += 2; continue
                    }
                    if arg == "-c" || (arg.hasPrefix("-") && !arg.hasPrefix("--") && arg.contains("c")) {
                        guard idx + 1 < arguments.count else { return false }
                        let tokens = tokenizeShellCommand(arguments[idx + 1])
                        var innerIdx = 0
                        while innerIdx < tokens.count {
                            let tok = tokens[innerIdx]
                            if tok == "exec" || tok == "command" { innerIdx += 1; continue }
                            if tok.contains("=") && !tok.hasPrefix("/") && !tok.hasPrefix(".") {
                                innerIdx += 1; continue
                            }
                            break
                        }
                        guard innerIdx < tokens.count else { return false }
                        return isResumingSession(
                            arguments: Array(tokens.dropFirst(innerIdx)),
                            depth: depth + 1
                        )
                    }
                    if arg.hasPrefix("-") || arg.hasPrefix("+") {
                        idx += 1; continue
                    }
                    // Shell running a script file: inspect arguments passed AFTER the script path.
                    return isResumingSession(
                        arguments: Array(arguments.dropFirst(idx + 1)),
                        depth: depth + 1
                    )
                }
                return false
            }

            if scriptRuntimes.contains(base) {
                var idx = 1
                if (base == "bun" || base == "deno"), idx < arguments.count, arguments[idx] == "run" {
                    idx += 1
                }
                while idx < arguments.count {
                    let arg = arguments[idx]
                    if arg == "--" { idx += 1; break }
                    if arg == "-e" || arg == "--eval" || arg == "-p" || arg == "--print" {
                        return false
                    }
                    if runtimeFlagsTakingValue.contains(arg) { idx += 2; continue }
                    if arg.hasPrefix("-") { idx += 1; continue }
                    // Found script entry point; inspect arguments passed to the script.
                    return isResumingSession(
                        arguments: Array(arguments.dropFirst(idx + 1)),
                        depth: depth + 1
                    )
                }
                return false
            }

            if packageRunners.contains(base) {
                var idx = 1
                while idx < arguments.count {
                    let arg = arguments[idx]
                    if arg == "--" { idx += 1; break }
                    if packageSpecFlags.contains(arg) || runnerFlagsTakingNonPackageValue.contains(arg) {
                        idx += 2; continue
                    }
                    if arg.hasPrefix("-") { idx += 1; continue }
                    // Skip the package/command token itself and inspect its trailing arguments.
                    return isResumingSession(
                        arguments: Array(arguments.dropFirst(idx + 1)),
                        depth: depth + 1
                    )
                }
                guard idx < arguments.count else { return false }
                return isResumingSession(
                    arguments: Array(arguments.dropFirst(idx + 1)),
                    depth: depth + 1
                )
            }

            if subcommandRunners.contains(base) {
                var idx = 1
                while idx < arguments.count {
                    let arg = arguments[idx]
                    if runnerFlagsTakingNonPackageValue.contains(arg) {
                        idx += 2; continue
                    }
                    if arg.hasPrefix("-") { idx += 1; continue }
                    break
                }
                guard idx < arguments.count else { return false }
                let sub = arguments[idx].lowercased()
                let nextIdx: Int
                if sub == "tool", idx + 1 < arguments.count, arguments[idx + 1].lowercased() == "run" {
                    nextIdx = idx + 2
                } else if sub == "exec" || sub == "dlx" || sub == "run" {
                    nextIdx = idx + 1
                } else {
                    return false
                }
                guard nextIdx < arguments.count else { return false }
                return isResumingSession(
                    arguments: ["npx"] + Array(arguments.dropFirst(nextIdx)),
                    depth: depth + 1
                )
            }
        }

        // Determine where agent CLI arguments begin (skip argv[0] when it's a binary/path rather
        // than a flag or the literal `resume` subcommand).
        var idx = 0
        if let first = arguments.first,
           !first.hasPrefix("-"),
           first.lowercased() != "resume"
        {
            idx = 1
        }

        var sawPositional = false
        while idx < arguments.count {
            let arg = arguments[idx]
            if arg == "--" {
                break
            }
            let lower = arg.lowercased()
            if resumeFlags.contains(lower) {
                return true
            }
            if resumeEqualsPrefixes.contains(where: { lower.hasPrefix($0) }) {
                return true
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
                    return true
                }
            }
            idx += 1
        }
        return false
    }

    /// Returns `true` if the executable/comm refers to Mewty's own binaries or hook helper.
    internal static func isIgnoredHelper(executablePath: String?, processName: String?) -> Bool {
        if let execBase = normalizedBasename(executablePath), ignoredHelpers.contains(execBase) {
            return true
        }
        if let comm = processName.map({ stripLoginDash($0).lowercased() }), ignoredHelpers.contains(comm) {
            return true
        }
        return false
    }

    /// Classifies a single process descriptor as a known coding agent, or returns `nil`
    /// for plain shells and unrelated CLI tools (e.g. `git`, `vim`, `rg`).
    public static func classify(process: ProcessDescriptor) -> AgentKind? {
        let execBasename = normalizedBasename(process.executablePath)
        let arg0Basename = normalizedBasename(process.arguments.first)
        let commName = process.processName.map { stripLoginDash($0).lowercased() }

        // Never misclassify Mewty's own binaries or hook helper.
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
        return classifyLauncherInvocation(launcher: launcher, arguments: remainingArgs, depth: 0)
    }

    /// Walks candidate processes in priority order and returns the first recognized agent.
    public static func classifyFirstMatch(in processes: [ProcessDescriptor]) -> (kind: AgentKind, process: ProcessDescriptor)? {
        for process in processes {
            if let kind = classify(process: process) {
                return (kind, process)
            }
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

    /// Convenience forwarder to `GitInfoReader.findGitRoot(for:fileExists:)`.
    public static func defaultGitRoot(
        for workingDirectory: String,
        fileExists: (String) -> Bool = { FileManager.default.fileExists(atPath: $0) }
    ) -> String? {
        GitInfoReader.findGitRoot(for: workingDirectory, fileExists: fileExists)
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

    // MARK: - Launcher Inspection Helpers

    private static func classifyLauncherInvocation(
        launcher: String,
        arguments: [String],
        depth: Int
    ) -> AgentKind? {
        guard depth < maxRecursionDepth else { return nil }

        if launcher == "env" {
            return classifyEnvArguments(arguments, depth: depth + 1)
        }
        if scriptRuntimes.contains(launcher) {
            return classifyRuntimeArguments(launcher: launcher, arguments: arguments)
        }
        if packageRunners.contains(launcher) {
            return classifyPackageRunnerArguments(arguments)
        }
        if subcommandRunners.contains(launcher) {
            return classifySubcommandRunnerArguments(arguments)
        }
        if knownShells.contains(launcher) {
            return classifyShellArguments(arguments, depth: depth + 1)
        }
        return nil
    }

    private static func classifyEnvArguments(_ arguments: [String], depth: Int) -> AgentKind? {
        guard depth < maxRecursionDepth else { return nil }

        var idx = 0
        while idx < arguments.count {
            let arg = arguments[idx]
            if arg == "--" {
                idx += 1
                break
            }
            if arg == "-u" || arg == "--unset" || arg == "-C" || arg == "--chdir" || arg == "-S" {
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
            return match
        }
        if let targetBase = normalizedBasename(target) {
            return classifyLauncherInvocation(launcher: targetBase, arguments: rest, depth: depth + 1)
        }
        return nil
    }

    private static func classifyRuntimeArguments(launcher: String, arguments: [String]) -> AgentKind? {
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
            if arg == "-e" || arg == "--eval" || arg == "-p" || arg == "--print" {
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
            // First positional argument is the script path / module entry point.
            return matchScriptArgument(arg)
        }

        if idx < arguments.count {
            return matchScriptArgument(arguments[idx])
        }
        return nil
    }

    private static func classifyPackageRunnerArguments(_ arguments: [String]) -> AgentKind? {
        var idx = 0
        while idx < arguments.count {
            let arg = arguments[idx]
            if arg == "--" {
                idx += 1
                break
            }
            if packageSpecFlags.contains(arg) {
                if idx + 1 < arguments.count, let match = matchPackageOrCommand(arguments[idx + 1]) {
                    return match
                }
                idx += 2
                continue
            }
            if let equalsPrefix = packageSpecEqualsPrefixes.first(where: { arg.hasPrefix($0) }) {
                let value = String(arg.dropFirst(equalsPrefix.count))
                if let match = matchPackageOrCommand(value) {
                    return match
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
            return matchPackageOrCommand(arg)
        }
        if idx < arguments.count {
            return matchPackageOrCommand(arguments[idx])
        }
        return nil
    }

    private static func classifySubcommandRunnerArguments(_ arguments: [String]) -> AgentKind? {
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
            return classifyPackageRunnerArguments(Array(arguments.dropFirst(idx + 2)))
        }
        guard subcommand == "exec" || subcommand == "dlx" || subcommand == "run" else {
            return nil
        }
        return classifyPackageRunnerArguments(Array(arguments.dropFirst(idx + 1)))
    }

    private static func classifyShellArguments(_ arguments: [String], depth: Int) -> AgentKind? {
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
                return classifyShellCommandString(arguments[idx + 1], depth: depth + 1)
            }
            if arg.hasPrefix("-") || arg.hasPrefix("+") {
                idx += 1
                continue
            }
            // Non-`-c` invocation: first positional argument is the shell script path
            // (e.g. `/bin/sh /Users/.../.pi/agent/bin/pi`).
            return matchScriptArgument(arg)
        }
        if idx < arguments.count {
            return matchScriptArgument(arguments[idx])
        }
        return nil
    }

    /// Inspects only the leading command token of a `sh -c "..."` string (skipping `exec`
    /// and leading `KEY=VAL` env assignments) so `sh -c "grep claude README.md"` returns `nil`,
    /// while `sh -c "env -u FOO claude"` routes `"env"` properly through `classifyEnvArguments`.
    private static func classifyShellCommandString(_ command: String, depth: Int) -> AgentKind? {
        guard depth < maxRecursionDepth else { return nil }

        let tokens = tokenizeShellCommand(command)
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
        guard idx < tokens.count else { return nil }
        let first = tokens[idx]
        if let match = matchCommandToken(first) {
            return match
        }
        if let base = normalizedBasename(first), idx + 1 < tokens.count {
            return classifyLauncherInvocation(
                launcher: base,
                arguments: Array(tokens.dropFirst(idx + 1)),
                depth: depth + 1
            )
        }
        return nil
    }

    private static func tokenizeShellCommand(_ command: String) -> [String] {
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
            } else if ch.isWhitespace {
                if !current.isEmpty {
                    tokens.append(current)
                    current = ""
                }
            } else if ch == ";" || ch == "|" || ch == "&" {
                // Only inspect the very first simple command in a pipeline/list.
                if !current.isEmpty {
                    tokens.append(current)
                }
                return tokens
            } else {
                current.append(ch)
            }
            idx = nextIdx
        }
        if !current.isEmpty {
            tokens.append(current)
        }
        return tokens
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
            || lower.contains("/pi-coding-agent/")
            || lower.contains("/node_modules/.bin/pi") {
            return .pi
        }
        if lower.contains("/antigravity-cli/")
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
