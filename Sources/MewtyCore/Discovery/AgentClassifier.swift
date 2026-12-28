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

    public init(
        pid: pid_t,
        ppid: pid_t = 0,
        executablePath: String? = nil,
        processName: String? = nil,
        arguments: [String] = [],
        workingDirectory: String? = nil
    ) {
        self.pid = pid
        self.ppid = ppid
        self.executablePath = executablePath
        self.processName = processName
        self.arguments = arguments
        self.workingDirectory = workingDirectory
    }
}

/// Pure, syscall-free classifier identifying supported Coding Agents (`claude`, `codex`,
/// `pi`, `agy`) from process metadata and deriving concise Otty-style project labels.
public enum AgentClassifier {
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

    private static let shells: Set<String> = [
        "sh", "dash", "bash", "zsh", "fish",
    ]

    private static let ignoredHelpers: Set<String> = [
        "mewty", "mewty", "mewty-hook",
    ]

    /// Runtime flags that consume the immediately following argument token.
    private static let runtimeFlagsTakingValue: Set<String> = [
        "-r", "--require", "--import", "--loader", "--experimental-loader",
        "--preload", "--conditions", "-C", "--cwd", "--env-file",
        "--config", "-c", "--inspect", "--inspect-brk",
        "-e", "--eval", "-p", "--print",
    ]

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
        return classifyLauncherInvocation(launcher: launcher, arguments: remainingArgs)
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

    /// Computes the concise project label displayed in the Otty tab rail:
    /// Git repository root basename when inside a repo, `~` for home, or directory basename.
    public static func projectName(
        for workingDirectory: String,
        homeDirectory: String = NSHomeDirectory(),
        gitRootResolver: (String) -> String? = { defaultGitRoot(for: $0) }
    ) -> String {
        let normalizedDir = normalizePath(workingDirectory)
        let normalizedHome = normalizePath(homeDirectory)

        if let rawGitRoot = gitRootResolver(normalizedDir) {
            let gitRoot = normalizePath(rawGitRoot)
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

    /// Walks parent directories from `workingDirectory` to find the nearest `.git` directory
    /// or worktree `.git` file without spawning a `git` subprocess.
    public static func defaultGitRoot(
        for workingDirectory: String,
        fileExists: (String) -> Bool = { FileManager.default.fileExists(atPath: $0) }
    ) -> String? {
        var current = normalizePath(workingDirectory)
        guard current.hasPrefix("/") else { return nil }

        for _ in 0 ..< 32 {
            if current == "/" || current.isEmpty {
                return nil
            }
            let gitMarker = current == "/" ? "/.git" : current + "/.git"
            if fileExists(gitMarker) {
                return current
            }
            let parent = (current as NSString).deletingLastPathComponent
            if parent.isEmpty || parent == current {
                return nil
            }
            current = parent
        }
        return nil
    }

    // MARK: - Launcher Inspection Helpers

    private static func classifyLauncherInvocation(launcher: String, arguments: [String]) -> AgentKind? {
        if launcher == "env" {
            return classifyEnvArguments(arguments)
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
        if shells.contains(launcher) {
            return classifyShellArguments(arguments)
        }
        return nil
    }

    private static func classifyEnvArguments(_ arguments: [String]) -> AgentKind? {
        var idx = 0
        while idx < arguments.count {
            let arg = arguments[idx]
            if arg == "--" {
                idx += 1
                break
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
            return match
        }
        if let targetBase = normalizedBasename(target) {
            return classifyLauncherInvocation(launcher: targetBase, arguments: rest)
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
            if arg == "-p" || arg == "--package" || arg == "--from" || arg == "--with" {
                if idx + 1 < arguments.count, let match = matchPackageOrCommand(arguments[idx + 1]) {
                    return match
                }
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
        while idx < arguments.count && arguments[idx].hasPrefix("-") {
            idx += 1
        }
        guard idx < arguments.count else { return nil }
        let subcommand = arguments[idx].lowercased()
        guard subcommand == "exec" || subcommand == "dlx" || subcommand == "run" else {
            return nil
        }
        return classifyPackageRunnerArguments(Array(arguments.dropFirst(idx + 1)))
    }

    private static func classifyShellArguments(_ arguments: [String]) -> AgentKind? {
        var idx = 0
        while idx < arguments.count {
            let arg = arguments[idx]
            if arg == "--" {
                idx += 1
                break
            }
            if arg == "-c" || (arg.hasPrefix("-") && !arg.hasPrefix("--") && arg.contains("c")) {
                guard idx + 1 < arguments.count else { return nil }
                return classifyShellCommandString(arguments[idx + 1])
            }
            if arg.hasPrefix("-") {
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
    /// and leading `KEY=VAL` env assignments) so `sh -c "grep claude README.md"` returns `nil`.
    private static func classifyShellCommandString(_ command: String) -> AgentKind? {
        let tokens = tokenizeShellCommand(command)
        var idx = 0
        while idx < tokens.count {
            let token = tokens[idx]
            if token == "exec" || token == "command" || token == "env" {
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
            return classifyLauncherInvocation(launcher: base, arguments: Array(tokens.dropFirst(idx + 1)))
        }
        return nil
    }

    private static func tokenizeShellCommand(_ command: String) -> [String] {
        var tokens: [String] = []
        var current = ""
        var quote: Character?

        for ch in command {
            if let activeQuote = quote {
                if ch == activeQuote {
                    quote = nil
                } else {
                    current.append(ch)
                }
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
        // Strip version suffix like `@openai/codex@latest` or `@anthropic-ai/claude-code@1.2.3`.
        let lower = rawToken.lowercased()
        let withoutVersion: String
        if let atIndex = lower.lastIndex(of: "@"), atIndex > lower.startIndex {
            withoutVersion = String(lower[..<atIndex])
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

    private static func normalizePath(_ path: String) -> String {
        var result = path
        while result.count > 1 && result.hasSuffix("/") {
            result.removeLast()
        }
        return result
    }
}
