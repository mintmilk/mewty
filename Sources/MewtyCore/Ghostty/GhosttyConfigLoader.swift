import Foundation
import GhosttyKit

public struct GhosttyDroppedConfigLine: Equatable, Sendable {
    public let line: String
    public let diagnostics: [String]

    public init(line: String, diagnostics: [String]) {
        self.line = line
        self.diagnostics = diagnostics
    }
}

public struct GhosttyConfigBuildResult: Equatable, Sendable {
    public let mergedConfig: String
    public let loadedUserFiles: [URL]
    public let droppedLines: [GhosttyDroppedConfigLine]

    public init(
        mergedConfig: String,
        loadedUserFiles: [URL],
        droppedLines: [GhosttyDroppedConfigLine] = []
    ) {
        self.mergedConfig = mergedConfig
        self.loadedUserFiles = loadedUserFiles
        self.droppedLines = droppedLines
    }
}

/// Discovers, merges, validates, and overlays the user's native Ghostty configuration
/// so Mewty inherits local fonts, colors, spacing, and non-conflicting keybinds.
public enum GhosttyConfigLoader {
    /// App-owned shortcuts unbound from Ghostty so `AppTerminalView.performKeyEquivalent`
    /// lets AppKit menus and window navigation handle them cleanly.
    ///
    /// Follows Ghostty's own macOS shortcut philosophy:
    /// - Keeps Ghostty's terminal-native keys intact (`⌘K` clear_screen, `⌘+`/`⌘-`/`⌘0` font zoom,
    ///   `⌘↑`/`⌘↓` jump_to_prompt, `⌘C`/`⌘V`/`⌘A` clipboard, `⌥←`/`⌥→` word motion).
    /// - Takes ownership ONLY of app/window/tab/palette shortcuts (`⌘⇧P` Command Palette,
    ///   `⌘T`/`⌘W`/`⌘⇧W`, `⌘1–8` + `⌘9` last tab, `⌘⇧[`/`⌘⇧]` + `⌃⇥`/`⌃⇧⇥`, `⌘,`/`⌘⇧,`, `⌘⌃F`)
    ///   plus Mewty's non-conflicting multi-agent navigation (`⌘⇧T`, `⌘⇧E`, `⌘⇧U`, `⌘⇧I`, `⌘⇧R`, `⌘\`).
    public static let hostUnboundKeybinds: [String] = [
        "super+t=unbind",
        "super+shift+t=unbind",
        "super+w=unbind",
        "super+shift+w=unbind",
        "super+n=unbind",
        "super+q=unbind",
        "super+shift+p=unbind",
        "super+1=unbind",
        "super+2=unbind",
        "super+3=unbind",
        "super+4=unbind",
        "super+5=unbind",
        "super+6=unbind",
        "super+7=unbind",
        "super+8=unbind",
        "super+9=unbind",
        "super+digit_1=unbind",
        "super+digit_2=unbind",
        "super+digit_3=unbind",
        "super+digit_4=unbind",
        "super+digit_5=unbind",
        "super+digit_6=unbind",
        "super+digit_7=unbind",
        "super+digit_8=unbind",
        "super+shift+[=unbind",
        "super+shift+]=unbind",
        "ctrl+tab=unbind",
        "ctrl+shift+tab=unbind",
        "super+shift+e=unbind",
        "super+shift+r=unbind",
        "super+shift+i=unbind",
        "super+backslash=unbind",
        "super+shift+u=unbind",
        "super+,=unbind",
        "super+shift+,=unbind",
        "super+ctrl+f=unbind",
    ]

    /// Gentle Mewty defaults applied *before* user config so user preferences always win.
    public static let baseDefaultLines: [String] = [
        "window-padding-x = 10",
        "window-padding-y = 8",
        "window-padding-balance = true",
        "window-padding-color = extend",
        "macos-option-as-alt = true",
        "scrollback-limit = 5000000",
        "shell-integration = detect",
        "clipboard-read = deny",
        "clipboard-write = allow",
        "clipboard-paste-protection = false",
        "scrollbar = never",
    ]

    /// Returns existing Ghostty config files in Ghostty's macOS precedence order:
    /// XDG config first, then `~/Library/Application Support/com.mitchellh.ghostty/`.
    public static func discoverUserConfigFiles(
        environment: [String: String] = ProcessInfo.processInfo.environment,
        homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser,
        fileExists: (String) -> Bool = { FileManager.default.fileExists(atPath: $0) }
    ) -> [URL] {
        let xdgRoot: URL
        if let rawXdg = environment["XDG_CONFIG_HOME"], !rawXdg.isEmpty {
            xdgRoot = URL(fileURLWithPath: rawXdg, isDirectory: true)
        } else {
            xdgRoot = homeDirectory.appendingPathComponent(".config", isDirectory: true)
        }

        let xdgGhosttyDir = xdgRoot.appendingPathComponent("ghostty", isDirectory: true)
        let appSupportGhosttyDir = homeDirectory
            .appendingPathComponent("Library/Application Support/com.mitchellh.ghostty", isDirectory: true)

        // Within each directory, Ghostty loads `config` then `config.ghostty` if present.
        let candidates: [URL] = [
            xdgGhosttyDir.appendingPathComponent("config"),
            xdgGhosttyDir.appendingPathComponent("config.ghostty"),
            appSupportGhosttyDir.appendingPathComponent("config"),
            appSupportGhosttyDir.appendingPathComponent("config.ghostty"),
        ]

        var seenPaths = Set<String>()
        var found: [URL] = []
        for url in candidates {
            let standardized = url.standardizedFileURL.path
            guard seenPaths.insert(standardized).inserted else { continue }
            if fileExists(standardized) {
                found.append(url)
            }
        }
        return found
    }

    /// Builds a merged Ghostty configuration string layering:
    /// Mewty defaults -> user Ghostty config files -> targeted Mewty shortcut unbinds.
    public static func buildMergedConfig(
        userFiles: [URL]? = nil,
        readFile: (URL) throws -> String = { try String(contentsOf: $0, encoding: .utf8) }
    ) -> GhosttyConfigBuildResult {
        let resolvedFiles = userFiles ?? discoverUserConfigFiles()
        var sections: [String] = []
        sections.append(baseDefaultLines.joined(separator: "\n"))

        var loadedFiles: [URL] = []
        for fileURL in resolvedFiles {
            guard let raw = try? readFile(fileURL) else { continue }
            let normalized = normalizeRelativeIncludes(
                in: raw,
                relativeTo: fileURL.deletingLastPathComponent()
            )
            let trimmed = normalized.trimmingCharacters(in: .whitespacesAndNewlines)
            loadedFiles.append(fileURL)
            if !trimmed.isEmpty {
                sections.append(trimmed)
            }
        }

        let unbindBlock = hostUnboundKeybinds
            .map { "keybind = \($0)" }
            .joined(separator: "\n")
        sections.append(unbindBlock)

        return GhosttyConfigBuildResult(
            mergedConfig: sections.joined(separator: "\n") + "\n",
            loadedUserFiles: loadedFiles
        )
    }

    /// Rewrites relative `config-file = ...` entries to absolute paths so they remain
    /// valid after merging into a generated temporary Ghostty config file.
    public static func normalizeRelativeIncludes(in contents: String, relativeTo directory: URL) -> String {
        contents
            .split(omittingEmptySubsequences: false, whereSeparator: \.isNewline)
            .map { rawLine -> String in
                let line = String(rawLine)
                guard let eqIndex = line.firstIndex(of: "=") else { return line }
                let key = line[..<eqIndex].trimmingCharacters(in: .whitespaces)
                guard key == "config-file" else { return line }

                var value = line[line.index(after: eqIndex)...].trimmingCharacters(in: .whitespaces)
                guard !value.isEmpty else { return line }

                let isOptional = value.hasPrefix("?")
                if isOptional {
                    value.removeFirst()
                }
                let isQuoted = value.count >= 2 && value.hasPrefix("\"") && value.hasSuffix("\"")
                if isQuoted {
                    value = String(value.dropFirst().dropLast())
                }
                guard !value.isEmpty, !value.hasPrefix("/"), !value.hasPrefix("~") else {
                    return line
                }

                let resolved = directory.appendingPathComponent(value).standardizedFileURL.path
                let prefix = isOptional ? "?" : ""
                let formatted = isQuoted ? "\"\(resolved)\"" : resolved
                return "config-file = \(prefix)\(formatted)"
            }
            .joined(separator: "\n")
    }

    /// Filters out only lines that produce Ghostty config diagnostics while keeping every
    /// valid user preference intact.
    public static func sanitize(
        configText: String,
        loadedUserFiles: [URL] = [],
        validator: (String) -> [String] = validateWithGhostty(_:)
    ) -> GhosttyConfigBuildResult {
        let initialDiagnostics = validator(configText)
        guard !initialDiagnostics.isEmpty else {
            return GhosttyConfigBuildResult(
                mergedConfig: configText,
                loadedUserFiles: loadedUserFiles,
                droppedLines: []
            )
        }

        let lines = configText.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline).map(String.init)
        var keptLines: [String] = []
        var dropped: [GhosttyDroppedConfigLine] = []

        for line in lines {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.isEmpty || trimmed.hasPrefix("#") {
                keptLines.append(line)
                continue
            }
            let diagnostics = validator(line + "\n")
            if diagnostics.isEmpty {
                keptLines.append(line)
            } else {
                dropped.append(GhosttyDroppedConfigLine(line: line, diagnostics: diagnostics))
            }
        }

        let rebuilt = keptLines.joined(separator: "\n") + "\n"
        return GhosttyConfigBuildResult(
            mergedConfig: rebuilt,
            loadedUserFiles: loadedUserFiles,
            droppedLines: dropped
        )
    }

    /// Validates a Ghostty config snippet via the `GhosttyKit` C API.
    /// Must only be called after `ghostty_init` (e.g. after `TerminalController` initialization).
    public static func validateWithGhostty(_ configText: String) -> [String] {
        let tempURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("mewty-config-check-\(UUID().uuidString).conf")
        do {
            try configText.write(to: tempURL, atomically: true, encoding: .utf8)
        } catch {
            return ["failed to write temp config: \(error.localizedDescription)"]
        }
        defer { try? FileManager.default.removeItem(at: tempURL) }

        guard let rawConfig = ghostty_config_new() else {
            return ["ghostty_config_new returned nil"]
        }
        defer { ghostty_config_free(rawConfig) }

        ghostty_config_load_file(rawConfig, tempURL.path)
        ghostty_config_finalize(rawConfig)

        let count = ghostty_config_diagnostics_count(rawConfig)
        guard count > 0 else { return [] }

        return (0 ..< count).map { index in
            let diag = ghostty_config_get_diagnostic(rawConfig, index)
            return String(cString: diag.message)
        }
    }
}
