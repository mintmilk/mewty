import Darwin
import Foundation

/// Pure launch-command, working-directory, and surface-environment builder for terminal tabs.
public enum TerminalLaunchConfiguration {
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

        guard let rawCommand = profile.command?.trimmingCharacters(in: .whitespacesAndNewlines),
              !rawCommand.isEmpty
        else {
            if hasValidCustomShell {
                return "\(shellQuote(customShell)) -l"
            }
            return nil
        }

        let shell = hasValidCustomShell ? customShell : loginShellPath()
        let shellName = URL(fileURLWithPath: shell).lastPathComponent.lowercased()
        let inner = "exec \(rawCommand)"

        switch shellName {
        case "nu", "nushell":
            return "\(shellQuote(shell)) -l -c \(shellQuote(inner))"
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

    /// Builds environment variables for each Ghostty terminal surface without injecting
    /// intrusive agent hook variables or clobbering user Ghostty `term` config.
    public static func surfaceEnvironment(
        settings: MewtySettingsValues,
        respectingUserGhosttyConfig: Bool = false,
        environment: [String: String] = ProcessInfo.processInfo.environment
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
        if environment["LANG"] == nil && environment["LC_ALL"] == nil && environment["LC_CTYPE"] == nil {
            env["LANG"] = resolvedFallbackUTF8Locale()
        }
        return env
    }

    /// Derives a valid macOS POSIX UTF-8 locale from the user's current locale, falling back to `en_US.UTF-8`.
    private static func resolvedFallbackUTF8Locale() -> String {
        let identifier = Locale.current.identifier.replacingOccurrences(of: "-", with: "_")
        if !identifier.isEmpty {
            let candidate = "\(identifier).UTF-8"
            if FileManager.default.fileExists(atPath: "/usr/share/locale/\(candidate)") {
                return candidate
            }
        }
        return "en_US.UTF-8"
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
}
