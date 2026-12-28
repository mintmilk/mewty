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

    /// Resolves the first existing executable `mewty-hook` binary across app bundle helpers,
    /// adjacent dev build outputs, `/Applications/Mewty.app`, and `PATH`. Returns `nil` when
    /// no executable helper exists on disk.
    public static func resolvedHookBinaryPath() -> String? {
        let fm = FileManager.default
        var candidates: [String] = []

        if let bundleExec = Bundle.main.executableURL {
            candidates.append(
                bundleExec
                    .deletingLastPathComponent()
                    .deletingLastPathComponent()
                    .appendingPathComponent("Helpers/mewty-hook")
                    .path
            )
            candidates.append(
                bundleExec
                    .deletingLastPathComponent()
                    .appendingPathComponent("mewty-hook")
                    .path
            )
        }

        let bundleHelper = Bundle.main.bundleURL
            .appendingPathComponent("Contents/Helpers/mewty-hook")
            .path
        candidates.append(bundleHelper)

        let cwd = fm.currentDirectoryPath
        candidates.append(cwd + "/build/Mewty.app/Contents/Helpers/mewty-hook")
        candidates.append(cwd + "/.build/release/mewty-hook")
        candidates.append(cwd + "/.build/debug/mewty-hook")

        candidates.append("/Applications/Mewty.app/Contents/Helpers/mewty-hook")
        candidates.append(
            fm.homeDirectoryForCurrentUser
                .appendingPathComponent("Applications/Mewty.app/Contents/Helpers/mewty-hook")
                .path
        )

        if let pathEnv = ProcessInfo.processInfo.environment["PATH"] {
            for dir in pathEnv.split(separator: ":") where !dir.isEmpty {
                candidates.append(String(dir) + "/mewty-hook")
            }
        }

        var seen = Set<String>()
        for candidate in candidates {
            let normalized = PathUtils.normalize(candidate)
            guard !normalized.isEmpty, seen.insert(normalized).inserted else { continue }
            if fm.isExecutableFile(atPath: normalized) {
                return normalized
            }
        }
        return nil
    }

    public static func isInstalled(settingsURL: URL = defaultSettingsURL) -> Bool {
        guard let data = try? Data(contentsOf: settingsURL),
              let raw = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let hooks = raw["hooks"] as? [String: Any]
        else { return false }

        for value in hooks.values {
            guard let groups = value as? [Any] else { continue }
            for rawGroup in groups {
                guard let group = rawGroup as? [String: Any],
                      let entries = group["hooks"] as? [Any]
                else { continue }
                for rawEntry in entries {
                    guard let entry = rawEntry as? [String: Any],
                          let cmd = entry["command"] as? String
                    else { continue }
                    if isMewtyCommand(cmd) {
                        return true
                    }
                }
            }
        }
        return false
    }

    /// Installs Mewty hooks idempotently into `settingsURL`, preserving all unrelated user
    /// settings and non-Mewty hook entries (including entries within the same hook group).
    /// Returns the installed hook binary path on success, or a structured error without
    /// modifying `settingsURL` if the existing file is unreadable or corrupt JSON.
    public static func installDetailed(
        hookBinaryPath: String? = resolvedHookBinaryPath(),
        settingsURL: URL = defaultSettingsURL
    ) -> Result<String, ClaudeHookInstallerError> {
        let trimmedPath = hookBinaryPath?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !trimmedPath.isEmpty else {
            return .failure(.hookBinaryNotFound)
        }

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

        let quotedBin = trimmedPath.contains(" ") ? "\"\(trimmedPath)\"" : trimmedPath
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
        let tokens = tokenizeCommand(command)
        for token in tokens {
            let base = (token as NSString).lastPathComponent
            if base == "mewty-hook" {
                return true
            }
        }
        return false
    }

    private static func tokenizeCommand(_ command: String) -> [String] {
        var tokens: [String] = []
        var current = ""
        var activeQuote: Character?

        for ch in command {
            if let quote = activeQuote {
                if ch == quote {
                    activeQuote = nil
                } else {
                    current.append(ch)
                }
            } else if ch == "\"" || ch == "'" {
                activeQuote = ch
            } else if ch.isWhitespace {
                if !current.isEmpty {
                    tokens.append(current)
                    current = ""
                }
            } else {
                current.append(ch)
            }
        }
        if !current.isEmpty {
            tokens.append(current)
        }
        return tokens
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
