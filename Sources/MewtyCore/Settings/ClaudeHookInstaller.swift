import Foundation
import OSLog

public enum ClaudeHookInstallerError: Error, LocalizedError, Equatable, Sendable {
    case hookBinaryNotFound
    case unreadableSettings(path: String, reason: String)
    case invalidSettingsJSON(path: String, reason: String)
    case invalidSettingsRoot(path: String)
    case invalidHooksObject(path: String)
    case writeFailed(path: String, reason: String)

    public var errorDescription: String? {
        switch self {
        case .hookBinaryNotFound:
            "Could not locate an executable mewty-hook binary."
        case let .unreadableSettings(path, reason):
            "Failed to read Claude settings at \(path): \(reason)"
        case let .invalidSettingsJSON(path, reason):
            "Claude settings at \(path) contains invalid JSON (refusing to overwrite): \(reason)"
        case let .invalidSettingsRoot(path):
            "Claude settings at \(path) does not contain a top-level JSON object (refusing to overwrite)."
        case let .invalidHooksObject(path):
            "The 'hooks' field in \(path) is not a JSON object (refusing to overwrite)."
        case let .writeFailed(path, reason):
            "Failed to write Claude settings to \(path): \(reason)"
        }
    }
}

/// Inspects and installs/uninstalls idempotent Mewty Claude Code hooks in `~/.claude/settings.json`
/// directly from Settings -> Agents without requiring users to run shell scripts manually.
public enum ClaudeHookInstaller {
    private static let logger = Logger(subsystem: "dev.mewty.terminal", category: "ClaudeHookInstaller")

    public static let managedEvents: [String] = [
        "SessionStart",
        "UserPromptSubmit",
        "PreToolUse",
        "PostToolUse",
        "PostToolUseFailure",
        "PermissionRequest",
        "Elicitation",
        "Notification",
        "Stop",
        "SubagentStart",
        "SubagentStop",
        "SessionEnd",
    ]

    public static var defaultSettingsURL: URL {
        settingsURL(claudeConfigDir: nil)
    }

    public static func settingsURL(claudeConfigDir: String?) -> URL {
        let trimmed = claudeConfigDir?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if !trimmed.isEmpty {
            let expanded = PathUtils.expandTilde(trimmed)
            return URL(fileURLWithPath: expanded, isDirectory: true)
                .appendingPathComponent("settings.json")
        }
        return FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".claude/settings.json")
    }

    /// Resolves the first existing executable `mewty-hook` binary via `HookBinaryLocator`.
    public static func resolvedHookBinaryPath() -> String? {
        HookBinaryLocator.locateHookBinary(includeDevAndSystemFallbacks: true)
    }

    public static func isInstalled(
        settingsURL: URL = defaultSettingsURL,
        verifyExecutable: Bool = false
    ) -> Bool {
        let tokens = installedHookBinaryTokens(settingsURL: settingsURL)
        guard !tokens.isEmpty else {
            return false
        }
        guard verifyExecutable else {
            return true
        }
        return tokens.allSatisfy(isExecutableBinaryToken)
    }

    /// Returns the first `mewty-hook` command token (in deterministic sorted hook-event order)
    /// currently configured in `settingsURL`, if any.
    public static func installedHookBinaryToken(settingsURL: URL = defaultSettingsURL) -> String? {
        installedHookBinaryTokens(settingsURL: settingsURL).first
    }

    private static func installedHookBinaryTokens(settingsURL: URL) -> [String] {
        guard let data = try? Data(contentsOf: settingsURL),
              let raw = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let hooks = raw["hooks"] as? [String: Any]
        else { return [] }

        var tokens: [String] = []
        for eventKey in hooks.keys.sorted() {
            guard let groups = hooks[eventKey] as? [Any] else { continue }
            for rawGroup in groups {
                guard let group = rawGroup as? [String: Any],
                      let entries = group["hooks"] as? [Any]
                else { continue }
                for rawEntry in entries {
                    guard let entry = rawEntry as? [String: Any],
                          let cmd = entry["command"] as? String
                    else { continue }
                    if let token = extractMewtyBinaryToken(from: cmd) {
                        tokens.append(token)
                    }
                }
            }
        }
        return tokens
    }

    private static func isExecutableBinaryToken(_ token: String) -> Bool {
        let expanded = PathUtils.expandTilde(token)
        if expanded.contains("/") {
            var isDir: ObjCBool = false
            return FileManager.default.fileExists(atPath: expanded, isDirectory: &isDir)
                && !isDir.boolValue
                && FileManager.default.isExecutableFile(atPath: expanded)
        }
        return HookBinaryLocator.locateCLI(named: expanded) != nil
    }

    /// Installs Mewty hooks idempotently into `settingsURL`, preserving all unrelated user
    /// settings and non-Mewty hook entries (including entries within the same hook group).
    /// Returns the installed hook binary path on success, or a structured error without
    /// modifying `settingsURL` if the existing file is unreadable or corrupt JSON.
    public static func installDetailed(
        hookBinaryPath: String? = resolvedHookBinaryPath(),
        settingsURL: URL = defaultSettingsURL
    ) -> Result<String, ClaudeHookInstallerError> {
        let rawPath = hookBinaryPath?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !rawPath.isEmpty else {
            return .failure(.hookBinaryNotFound)
        }
        // Expand leading `~` so quoting paths with spaces never disables tilde expansion in `/bin/sh`.
        let trimmedPath = PathUtils.expandTilde(rawPath)

        var root: [String: Any]
        switch loadExistingRootDict(at: settingsURL) {
        case let .success(existing):
            root = existing ?? [:]
        case let .failure(error):
            return .failure(error)
        }

        var hooks: [String: Any]
        if let rawHooks = root["hooks"], !(rawHooks is NSNull) {
            guard let dict = rawHooks as? [String: Any] else {
                return .failure(.invalidHooksObject(path: settingsURL.path))
            }
            hooks = dict
        } else {
            hooks = [:]
        }

        let quotedBin = shellQuoteBinaryPath(trimmedPath)
        let command = "\(quotedBin) --agent claude"
        let mewtyGroup: [String: Any] = [
            "hooks": [
                [
                    "type": "command",
                    "command": command,
                ],
            ],
        ]

        for eventName in managedEvents {
            let existingGroups = (hooks[eventName] as? [Any]) ?? []
            var updated = pruneMewtyEntries(from: existingGroups)
            updated.append(mewtyGroup)
            hooks[eventName] = updated
        }

        root["hooks"] = hooks
        switch writeRootDict(root, to: settingsURL) {
        case .success:
            return .success(trimmedPath)
        case let .failure(error):
            return .failure(error)
        }
    }

    @discardableResult
    public static func install(
        hookBinaryPath: String? = resolvedHookBinaryPath(),
        settingsURL: URL = defaultSettingsURL
    ) -> Bool {
        switch installDetailed(hookBinaryPath: hookBinaryPath, settingsURL: settingsURL) {
        case .success:
            return true
        case let .failure(error):
            logger.error("ClaudeHookInstaller.install failed: \(error.localizedDescription, privacy: .public)")
            return false
        }
    }

    /// Removes all Mewty hook entries across every event key in `hooks` while preserving
    /// non-Mewty hooks inside shared groups, deleting the `"hooks"` key when empty.
    /// Never overwrites an existing unreadable or malformed settings file.
    public static func uninstallDetailed(
        settingsURL: URL = defaultSettingsURL
    ) -> Result<Void, ClaudeHookInstallerError> {
        guard FileManager.default.fileExists(atPath: settingsURL.path) else {
            return .success(())
        }

        var root: [String: Any]
        switch loadExistingRootDict(at: settingsURL) {
        case let .success(existing):
            guard let existing else { return .success(()) }
            root = existing
        case let .failure(error):
            return .failure(error)
        }

        guard let rawHooks = root["hooks"], !(rawHooks is NSNull) else {
            return .success(())
        }
        guard var hooks = rawHooks as? [String: Any] else {
            return .failure(.invalidHooksObject(path: settingsURL.path))
        }

        for eventName in Array(hooks.keys) {
            guard let groups = hooks[eventName] as? [Any] else { continue }
            let updated = pruneMewtyEntries(from: groups)
            if updated.isEmpty {
                hooks.removeValue(forKey: eventName)
            } else {
                hooks[eventName] = updated
            }
        }

        if hooks.isEmpty {
            root.removeValue(forKey: "hooks")
        } else {
            root["hooks"] = hooks
        }

        return writeRootDict(root, to: settingsURL)
    }

    @discardableResult
    public static func uninstall(settingsURL: URL = defaultSettingsURL) -> Bool {
        switch uninstallDetailed(settingsURL: settingsURL) {
        case .success:
            return true
        case let .failure(error):
            logger.error("ClaudeHookInstaller.uninstall failed: \(error.localizedDescription, privacy: .public)")
            return false
        }
    }

    // MARK: - Safe Entry Pruning & JSON I/O

    private static func isMewtyCommand(_ command: String) -> Bool {
        extractMewtyBinaryToken(from: command) != nil
    }

    private static func extractMewtyBinaryToken(from command: String) -> String? {
        let tokens = ShellTokenizer.splitArguments(command)
        for token in tokens {
            let base = (token as NSString).lastPathComponent
            if base == "mewty-hook" {
                return token
            }
        }
        return nil
    }

    /// Quotes `path` safely for POSIX `/bin/sh -c` execution: leaves clean paths unquoted,
    /// and wraps paths containing spaces or shell metacharacters in double quotes while
    /// escaping `"`, `\`, `$`, and `` ` `` to prevent shell expansion or injection.
    internal static func shellQuoteBinaryPath(_ path: String) -> String {
        let isSimpleSafe = !path.isEmpty && path.unicodeScalars.allSatisfy { scalar in
            let v = scalar.value
            return (v >= 0x30 && v <= 0x39)
                || (v >= 0x41 && v <= 0x5A)
                || (v >= 0x61 && v <= 0x7A)
                || scalar == "/" || scalar == "." || scalar == "_" || scalar == "-" || scalar == "+" || scalar == "@"
        }
        if isSimpleSafe {
            return path
        }
        var escaped = "\""
        escaped.reserveCapacity(path.count + 4)
        for ch in path {
            if ch == "\\" || ch == "\"" || ch == "$" || ch == "`" {
                escaped.append("\\")
            }
            escaped.append(ch)
        }
        escaped.append("\"")
        return escaped
    }

    private static func pruneMewtyEntries(from groups: [Any]) -> [Any] {
        var cleaned: [Any] = []
        for rawGroup in groups {
            guard var group = rawGroup as? [String: Any],
                  let rawEntries = group["hooks"] as? [Any]
            else {
                cleaned.append(rawGroup)
                continue
            }
            let kept = rawEntries.filter { rawEntry in
                guard let entry = rawEntry as? [String: Any],
                      let cmd = entry["command"] as? String
                else { return true }
                return !isMewtyCommand(cmd)
            }
            if !kept.isEmpty {
                group["hooks"] = kept
                cleaned.append(group)
            }
        }
        return cleaned
    }

    /// Loads an existing settings JSON object from `url`.
    /// Returns `.success(nil)` only when the file does not exist on disk; returns `.failure`
    /// if the file exists but cannot be read or parsed as a JSON dictionary.
    private static func loadExistingRootDict(at url: URL) -> Result<[String: Any]?, ClaudeHookInstallerError> {
        guard FileManager.default.fileExists(atPath: url.path) else {
            return .success(nil)
        }
        let data: Data
        do {
            data = try Data(contentsOf: url)
        } catch {
            return .failure(.unreadableSettings(path: url.path, reason: error.localizedDescription))
        }
        let object: Any
        do {
            object = try JSONSerialization.jsonObject(with: data)
        } catch {
            return .failure(.invalidSettingsJSON(path: url.path, reason: error.localizedDescription))
        }
        guard let dict = object as? [String: Any] else {
            return .failure(.invalidSettingsRoot(path: url.path))
        }
        return .success(dict)
    }

    private static func writeRootDict(_ root: [String: Any], to url: URL) -> Result<Void, ClaudeHookInstallerError> {
        do {
            try FileManager.default.createDirectory(
                at: url.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            let data = try JSONSerialization.data(
                withJSONObject: root,
                options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
            )
            try data.write(to: url, options: .atomic)
            return .success(())
        } catch {
            return .failure(.writeFailed(path: url.path, reason: error.localizedDescription))
        }
    }
}
