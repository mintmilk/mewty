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
    /// For direct Agent launches, wraps in an interactive login shell so user PATH
    /// entries like `~/.local/bin` are available when launched from a GUI `.app`.
    public static func resolvedLaunchCommand(
        profile: TabLaunchProfile,
        settings: MewtySettingsValues
    ) -> String? {
        let rawCustomShell = settings.customShellPath.trimmingCharacters(in: .whitespacesAndNewlines)
        let customShell = rawCustomShell.isEmpty ? "" : PathUtils.expandTilde(rawCustomShell)

        guard let rawCommand = profile.command?.trimmingCharacters(in: .whitespacesAndNewlines),
              !rawCommand.isEmpty
        else {
            if !customShell.isEmpty, FileManager.default.isExecutableFile(atPath: customShell) {
                return "\(shellQuote(customShell)) -l"
            }
            return nil
        }

        let shell = (!customShell.isEmpty && FileManager.default.isExecutableFile(atPath: customShell))
            ? customShell
            : loginShellPath()
        let inner = "exec \(rawCommand)"
        return "\(shellQuote(shell)) -lic \(shellQuote(inner))"
    }

    /// POSIX single-quote escaping safe for embedding arbitrary paths or commands in shell invocations.
    public static func shellQuote(_ value: String) -> String {
        "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    /// Resolves `mewty-hook` inside `Mewty.app/Contents/Helpers/mewty-hook` (or adjacent
    /// to the executable in SwiftPM dev builds) if present.
    public static func bundledHookBinaryPath() -> String? {
        let fm = FileManager.default
        let bundleHelper = Bundle.main.bundleURL
            .appendingPathComponent("Contents/Helpers/mewty-hook")
            .path
        if fm.isExecutableFile(atPath: bundleHelper) {
            return bundleHelper
        }
        if let execDir = Bundle.main.executableURL?.deletingLastPathComponent() {
            let sibling = execDir.appendingPathComponent("mewty-hook").path
            if fm.isExecutableFile(atPath: sibling) {
                return sibling
            }
        }
        return nil
    }

    /// Builds environment variables injected into each Ghostty terminal surface.
    public static func surfaceEnvironment(
        tabID: UUID,
        socketPath: String?,
        settings: MewtySettingsValues
    ) -> [String: String] {
        let term = settings.termValue.trimmingCharacters(in: .whitespacesAndNewlines)
        var env: [String: String] = [
            "MEWTY_TAB_ID": tabID.uuidString,
            "TERM": term.isEmpty ? "xterm-256color" : term,
            "COLORTERM": "truecolor",
            "TERM_PROGRAM": "Mewty",
        ]
        if let socketPath, !socketPath.isEmpty {
            env["MEWTY_SOCKET"] = socketPath
        }
        if let hookBin = bundledHookBinaryPath() {
            env["MEWTY_HOOK_BIN"] = hookBin
        }
        let claudeDir = settings.claudeConfigDir.trimmingCharacters(in: .whitespacesAndNewlines)
        if !claudeDir.isEmpty {
            env["CLAUDE_CONFIG_DIR"] = PathUtils.expandTilde(claudeDir)
        }
        let codexDir = settings.codexHomeDir.trimmingCharacters(in: .whitespacesAndNewlines)
        if !codexDir.isEmpty {
            env["CODEX_HOME"] = PathUtils.expandTilde(codexDir)
        }
        if ProcessInfo.processInfo.environment["LANG"] == nil {
            env["LANG"] = "en_US.UTF-8"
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
}
