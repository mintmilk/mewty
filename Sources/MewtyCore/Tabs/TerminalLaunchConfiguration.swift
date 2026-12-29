import Darwin
import Foundation

/// Pure launch-command, working-directory, and surface-environment builder for terminal tabs.
public enum TerminalLaunchConfiguration {
    /// Foreign terminal environment variable prefixes/names that should not bleed into
    /// Mewty's process or spawned PTYs when launched from another terminal (e.g. Otty).
    private static let foreignTerminalEnvNames: [String] = [
        "CW_TERM",
    ]

    private static let foreignTerminalEnvPrefixes: [String] = [
        "OTTY_",
    ]

    /// Scrubs inherited foreign terminal integration variables (such as `OTTY_*`, `CW_TERM`,
    /// Otty's `TERMINFO_DIRS`, and temporary `otty-shell-*` `PATH` shims) from the current
    /// GUI process environment on startup so spawned PTYs never load another terminal's hooks.
    public static func scrubInheritedForeignTerminalEnvironment() {
        let env = ProcessInfo.processInfo.environment
        for key in env.keys {
            if foreignTerminalEnvNames.contains(key)
                || foreignTerminalEnvPrefixes.contains(where: { key.hasPrefix($0) })
            {
                unsetenv(key)
            }
        }

        if let terminfoDirs = env["TERMINFO_DIRS"], !terminfoDirs.isEmpty {
            let cleaned = terminfoDirs
                .split(separator: ":", omittingEmptySubsequences: true)
                .filter { !$0.localizedCaseInsensitiveContains("Otty.app") }
                .joined(separator: ":")
            if cleaned.isEmpty {
                unsetenv("TERMINFO_DIRS")
            } else if cleaned != terminfoDirs {
                setenv("TERMINFO_DIRS", cleaned, 1)
            }
        }

        if let path = env["PATH"], path.contains("otty-shell-") {
            let cleaned = path
                .split(separator: ":", omittingEmptySubsequences: true)
                .filter { !$0.contains("otty-shell-") }
                .joined(separator: ":")
            if !cleaned.isEmpty && cleaned != path {
                setenv("PATH", cleaned, 1)
            }
        }
    }

    /// Resolves the current user's login shell from POSIX `getpwuid`, falling back to `$SHELL` or `/bin/zsh`.
    public static func loginShellPath() -> String {
        if let pw = getpwuid(getuid()), let cShell = pw.pointee.pw_shell {
            let path = String(cString: cShell)
            if !path.isEmpty { return path }
        }
        return ProcessInfo.processInfo.environment["SHELL"] ?? "/bin/zsh"
    }

    /// Returns `nil` for default login shells so Ghostty `.exec` runs the user's shell
    /// with built-in shell integration (`OSC 7` / `OSC 133` / `OSC 2`).
    /// For direct Agent launches, wraps in a login shell compatible with the user's shell
    /// so PATH entries like `~/.local/bin` are available when launched from a GUI `.app`.
    public static func resolvedLaunchCommand(
        profile: TabLaunchProfile,
        settings: MewtySettingsValues
    ) -> String? {
        let rawCustomShell = settings.customShellPath.trimmingCharacters(in: .whitespacesAndNewlines)
        let customShell = rawCustomShell.isEmpty ? "" : PathUtils.expandTilde(rawCustomShell)
        let hasValidCustomShell = !customShell.isEmpty
            && CLIBinaryLocator.isExecutableRegularFile(atPath: customShell)

        let defaultShell = loginShellPath()
        let customMatchesLoginShell = hasValidCustomShell
            && PathUtils.canonicalPath(customShell) == PathUtils.canonicalPath(defaultShell)

        guard let rawCommand = profile.command?.trimmingCharacters(in: .whitespacesAndNewlines),
              !rawCommand.isEmpty
        else {
            if hasValidCustomShell && !customMatchesLoginShell {
                return "\(shellQuote(customShell)) -l"
            }
            return nil
        }

        let shell = hasValidCustomShell ? customShell : defaultShell
        let shellName = URL(fileURLWithPath: shell).lastPathComponent.lowercased()
        let inner = shouldPrependExec(to: rawCommand) ? "exec \(rawCommand)" : rawCommand

        switch shellName {
        case "nu", "nushell":
            return "\(shellQuote(shell)) -l -c \(doubleQuoteForNushell(rawCommand))"
        case "csh", "tcsh":
            return "\(shellQuote(shell)) -lc \(shellQuote(inner))"
        default:
            return "\(shellQuote(shell)) -lic \(shellQuote(inner))"
        }
    }

    /// POSIX single-quote escaping safe for embedding arbitrary paths or commands in shell invocations.
    public static func shellQuote(_ value: String) -> String {
        "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    /// Builds environment variables for each Ghostty terminal surface without clobbering
    /// user Ghostty `term` config. Locale (`LANG`/`LANGUAGE`) is handled natively by
    /// `GhosttyTerminal.TerminalLocaleEnvironment`.
    public static func surfaceEnvironment(
        settings: MewtySettingsValues,
        respectingUserGhosttyConfig: Bool = false
    ) -> [String: String] {
        var env: [String: String] = [
            "COLORTERM": "truecolor",
            "TERM_PROGRAM": "Mewty",
        ]

        let shouldEmitTerm = !respectingUserGhosttyConfig
            || settings.customizedGhosttyKeys.contains(MewtySettingsValues.GhosttyOverrideKey.termValue)
        if shouldEmitTerm {
            let term = settings.termValue.trimmingCharacters(in: .whitespacesAndNewlines)
            env["TERM"] = term.isEmpty ? "xterm-ghostty" : term
        }

        let claudeDir = settings.claudeConfigDir.trimmingCharacters(in: .whitespacesAndNewlines)
        if !claudeDir.isEmpty {
            env["CLAUDE_CONFIG_DIR"] = PathUtils.expandTilde(claudeDir)
        }
        let codexDir = settings.codexHomeDir.trimmingCharacters(in: .whitespacesAndNewlines)
        if !codexDir.isEmpty {
            env["CODEX_HOME"] = PathUtils.expandTilde(codexDir)
        }
        return env
    }

    /// Returns `true` when `path` is an existing absolute directory on disk.
    public static func isUsableDirectory(_ path: String) -> Bool {
        guard !path.isEmpty, path.hasPrefix("/") else { return false }
        var isDir: ObjCBool = false
        return FileManager.default.fileExists(atPath: path, isDirectory: &isDir) && isDir.boolValue
    }

    /// Resolves an initial launch working directory (expanding leading `~`), falling back to `NSHomeDirectory()`.
    public static func resolveInitialDirectory(_ candidate: String?) -> String {
        if let candidate, !candidate.isEmpty {
            let expanded = PathUtils.expandTilde(candidate)
            if isUsableDirectory(expanded) {
                return expanded
            }
        }
        return NSHomeDirectory()
    }

    private static func shouldPrependExec(to command: String) -> Bool {
        // Avoid breaking compound commands (`a && b`, `a; b`, `a | b`) or leading env assignments (`FOO=1 cmd`).
        if command.contains("&&") || command.contains("||") || command.contains(";") || command.contains("|") || command.contains("\n") {
            return false
        }
        if let firstToken = command.split(whereSeparator: \.isWhitespace).first,
           firstToken.contains("=")
        {
            return false
        }
        return true
    }

    private static func doubleQuoteForNushell(_ value: String) -> String {
        let escaped = value
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
        return "\"\(escaped)\""
    }
}
