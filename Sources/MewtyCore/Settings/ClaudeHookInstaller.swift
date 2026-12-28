import Foundation

/// Inspects and installs/uninstalls idempotent Mewty Claude Code hooks in `~/.claude/settings.json`
/// directly from Settings → Agents without requiring users to run shell scripts manually.
public enum ClaudeHookInstaller {
    private static let managedEvents: [String] = [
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
            let expanded = (trimmed as NSString).expandingTildeInPath
            return URL(fileURLWithPath: expanded, isDirectory: true)
                .appendingPathComponent("settings.json")
        }
        return FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".claude/settings.json")
    }

    public static func resolvedHookBinaryPath() -> String {
        if let bundleExec = Bundle.main.executableURL {
            let helper = bundleExec
                .deletingLastPathComponent()
                .deletingLastPathComponent()
                .appendingPathComponent("Helpers/mewty-hook")
            if FileManager.default.isExecutableFile(atPath: helper.path) {
                return helper.path
            }
            let sibling = bundleExec.deletingLastPathComponent().appendingPathComponent("mewty-hook")
            if FileManager.default.isExecutableFile(atPath: sibling.path) {
                return sibling.path
            }
        }
        return "/Applications/Mewty.app/Contents/Helpers/mewty-hook"
    }

    public static func isInstalled(settingsURL: URL = defaultSettingsURL) -> Bool {
        guard let data = try? Data(contentsOf: settingsURL),
              let raw = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let hooks = raw["hooks"] as? [String: Any]
        else { return false }

        for value in hooks.values {
            guard let groups = value as? [[String: Any]] else { continue }
            for group in groups {
                guard let entries = group["hooks"] as? [[String: Any]] else { continue }
                for entry in entries {
                    if let cmd = entry["command"] as? String, cmd.contains("mewty-hook") {
                        return true
                    }
                }
            }
        }
        return false
    }

    @discardableResult
    public static func install(
        hookBinaryPath: String = resolvedHookBinaryPath(),
        settingsURL: URL = defaultSettingsURL
    ) -> Bool {
        var root = loadRootDict(at: settingsURL)
        var hooks = (root["hooks"] as? [String: Any]) ?? [:]

        let quotedBin = hookBinaryPath.contains(" ") ? "\"\(hookBinaryPath)\"" : hookBinaryPath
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
            var groups = (hooks[eventName] as? [[String: Any]]) ?? []
            groups.removeAll { isMewtyGroup($0) }
            groups.append(mewtyGroup)
            hooks[eventName] = groups
        }

        root["hooks"] = hooks
        return writeRootDict(root, to: settingsURL)
    }

    @discardableResult
    public static func uninstall(settingsURL: URL = defaultSettingsURL) -> Bool {
        guard FileManager.default.fileExists(atPath: settingsURL.path) else { return true }
        var root = loadRootDict(at: settingsURL)
        guard var hooks = root["hooks"] as? [String: Any] else { return true }

        for eventName in managedEvents {
            guard var groups = hooks[eventName] as? [[String: Any]] else { continue }
            groups.removeAll { isMewtyGroup($0) }
            if groups.isEmpty {
                hooks.removeValue(forKey: eventName)
            } else {
                hooks[eventName] = groups
            }
        }
        root["hooks"] = hooks
        return writeRootDict(root, to: settingsURL)
    }

    private static func isMewtyGroup(_ group: [String: Any]) -> Bool {
        guard let entries = group["hooks"] as? [[String: Any]] else { return false }
        return entries.contains { ($0["command"] as? String)?.contains("mewty-hook") == true }
    }

    private static func loadRootDict(at url: URL) -> [String: Any] {
        guard let data = try? Data(contentsOf: url),
              let dict = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else { return [:] }
        return dict
    }

    private static func writeRootDict(_ root: [String: Any], to url: URL) -> Bool {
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
            return true
        } catch {
            return false
        }
    }
}
