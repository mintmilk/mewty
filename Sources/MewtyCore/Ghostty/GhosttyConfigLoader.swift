import Foundation
import GhosttyKit
import GhosttyTerminal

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
        "super+digit_9=unbind",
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
    public static let baseDefaults = TerminalConfiguration { builder in
        for setting in GhosttySetting.all where setting.hasOwnDefault {
            setting.write(&builder, MewtySettingsValues())
        }
        builder.withCustom("window-padding-balance", "true")
        builder.withCustom("window-padding-color", "extend")
        builder.withCustom("clipboard-read", "deny")
        builder.withCustom("clipboard-write", "allow")
        builder.withCustom("scrollbar", "never")
    }

    /// Host-enforced Ghostty overrides applied *after* user config files so app-owned
    /// interaction contracts (such as disabling middle-click paste) remain consistent.
    public static let hostEnforcedLines: [String] = [
        "middle-click-action = ignore",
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
    /// Mewty defaults -> user Ghostty config files -> host-enforced overrides & targeted Mewty shortcut unbinds.
    public static func buildMergedConfig(
        userFiles: [URL]? = nil,
        readFile: (URL) throws -> String = { try String(contentsOf: $0, encoding: .utf8) }
    ) -> GhosttyConfigBuildResult {
        let resolvedFiles = userFiles ?? discoverUserConfigFiles()
        var sections: [String] = []
        sections.append(baseDefaults.rendered)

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

        let hostOverrides = hostEnforcedLines + hostUnboundKeybinds.map { "keybind = \($0)" }
        sections.append(hostOverrides.joined(separator: "\n"))

        return GhosttyConfigBuildResult(
            mergedConfig: sections.joined(separator: "\n") + "\n",
            loadedUserFiles: loadedFiles
        )
    }

    /// Rewrites relative `config-file = ...` entries to absolute paths so they remain
    /// valid after merging into a generated temporary Ghostty config file.
    /// Supports unquoted (`foo`), optional (`?foo`), quoted (`"foo"`), and both quoted-optional
    /// forms (`?"foo"` and `"?foo"`).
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

                var isOptional = false
                var isQuoted = false
                var optionalInsideQuotes = false

                if value.hasPrefix("?") {
                    isOptional = true
                    value.removeFirst()
                    value = value.trimmingCharacters(in: .whitespaces)
                }

                if value.count >= 2, value.hasPrefix("\""), value.hasSuffix("\"") {
                    isQuoted = true
                    value = String(value.dropFirst().dropLast())
                    if !isOptional, value.hasPrefix("?") {
                        isOptional = true
                        optionalInsideQuotes = true
                        value.removeFirst()
                    }
                }

                guard !value.isEmpty, !value.hasPrefix("/"), !value.hasPrefix("~") else {
                    return line
                }

                let resolved = directory.appendingPathComponent(value).standardizedFileURL.path
                let formatted: String
                if isQuoted {
                    if optionalInsideQuotes {
                        formatted = "\"?\(resolved)\""
                    } else {
                        formatted = "\(isOptional ? "?" : "")\"\(resolved)\""
                    }
                } else {
                    formatted = "\(isOptional ? "?" : "")\(resolved)"
                }
                return "config-file = \(formatted)"
            }
            .joined(separator: "\n")
    }

    /// Filters out only lines that produce Ghostty config diagnostics while keeping every
    /// valid user preference (including valid `config-file = ...` includes) intact.
    ///
    /// Performs a single-pass fast check first. When diagnostics occur, uses divide-and-conquer
    /// batch pruning over a single reusable temporary file to avoid N atomic disk writes.
    public static func sanitize(
        configText: String,
        loadedUserFiles: [URL] = [],
        validator: ((String) -> [String])? = nil
    ) -> GhosttyConfigBuildResult {
        if let validator {
            return sanitizeWithValidator(
                configText: configText,
                loadedUserFiles: loadedUserFiles,
                validate: validator
            )
        }

        let session = ValidationSession()
        defer { session.cleanup() }
        return sanitizeWithValidator(
            configText: configText,
            loadedUserFiles: loadedUserFiles,
            validate: { session.validate($0) }
        )
    }

    /// Extracts the primary effective `font-family = ...` value declared in a Ghostty config string
    /// (ignoring comments, honoring `font-family =` list resets, and picking the primary entry rather
    /// than trailing fallback fonts) so overlays match the user's Ghostty font when
    /// `MewtySettingsValues.fontFamily` is left blank.
    public static func extractFontFamily(from configText: String) -> String? {
        var families: [String] = []
        for rawLine in configText.split(whereSeparator: \.isNewline) {
            let trimmed = rawLine.trimmingCharacters(in: .whitespaces)
            guard !trimmed.isEmpty, !trimmed.hasPrefix("#"),
                  let eqIdx = trimmed.firstIndex(of: "=")
            else { continue }

            let key = trimmed[..<eqIdx].trimmingCharacters(in: .whitespaces)
            guard key == "font-family" else { continue }

            var value = trimmed[trimmed.index(after: eqIdx)...].trimmingCharacters(in: .whitespaces)
            if value.count >= 2,
               ((value.hasPrefix("\"") && value.hasSuffix("\""))
                || (value.hasPrefix("'") && value.hasSuffix("'")))
            {
                value = String(value.dropFirst().dropLast()).trimmingCharacters(in: .whitespaces)
            }
            // In Ghostty config, `font-family` is a repeatable list (primary first, fallbacks after),
            // and an empty `font-family =` resets prior font-family entries.
            if value.isEmpty {
                families.removeAll(keepingCapacity: true)
            } else {
                families.append(value)
            }
        }
        return families.first
    }

    /// Validates a Ghostty config snippet via the `GhosttyKit` C API.
    /// Must only be called after `ghostty_init` (e.g. after `TerminalController` initialization).
    public static func validateWithGhostty(_ configText: String) -> [String] {
        let session = ValidationSession()
        defer { session.cleanup() }
        return session.validate(configText)
    }

    // MARK: - Divide-and-Conquer Sanitization & Reusable Temp File Session

    private static func sanitizeWithValidator(
        configText: String,
        loadedUserFiles: [URL],
        validate: (String) -> [String]
    ) -> GhosttyConfigBuildResult {
        let initialDiagnostics = validate(configText)
        guard !initialDiagnostics.isEmpty else {
            return GhosttyConfigBuildResult(
                mergedConfig: configText,
                loadedUserFiles: loadedUserFiles,
                droppedLines: []
            )
        }

        let lines = configText
            .split(omittingEmptySubsequences: false, whereSeparator: \.isNewline)
            .map(String.init)

        var activeIndices: [Int] = []
        activeIndices.reserveCapacity(lines.count)
        for (idx, line) in lines.enumerated() {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if !trimmed.isEmpty && !trimmed.hasPrefix("#") {
                activeIndices.append(idx)
            }
        }

        var remainingIndices = activeIndices
        var offending: [(index: Int, diagnostics: [String])] = []
        var currentDiagnostics = initialDiagnostics

        // Repeat divide-and-conquer + cross-line conflict pruning until the surviving set
        // validates cleanly (handling cross-half conflicts masked by single-line errors).
        while !currentDiagnostics.isEmpty && !remainingIndices.isEmpty {
            let newlyDropped = findOffendingLines(
                in: remainingIndices,
                lines: lines,
                knownDiagnostics: currentDiagnostics,
                validate: validate
            )
            guard !newlyDropped.isEmpty else { break }

            offending.append(contentsOf: newlyDropped)
            let newlyDroppedSet = Set(newlyDropped.map(\.index))
            remainingIndices.removeAll { newlyDroppedSet.contains($0) }

            guard !remainingIndices.isEmpty else { break }
            currentDiagnostics = validate(configSnippet(for: remainingIndices, in: lines))
        }

        offending.sort { $0.index < $1.index }

        let droppedIndexSet = Set(offending.map(\.index))
        let dropped = offending.map {
            GhosttyDroppedConfigLine(line: lines[$0.index], diagnostics: $0.diagnostics)
        }

        var keptLines: [String] = []
        keptLines.reserveCapacity(lines.count - droppedIndexSet.count)
        for (idx, line) in lines.enumerated() where !droppedIndexSet.contains(idx) {
            keptLines.append(line)
        }

        var rebuilt = keptLines.joined(separator: "\n")
        if !rebuilt.hasSuffix("\n") {
            rebuilt.append("\n")
        }

        return GhosttyConfigBuildResult(
            mergedConfig: rebuilt,
            loadedUserFiles: loadedUserFiles,
            droppedLines: dropped
        )
    }

    private static func findOffendingLines(
        in indices: [Int],
        lines: [String],
        knownDiagnostics: [String]? = nil,
        validate: (String) -> [String]
    ) -> [(index: Int, diagnostics: [String])] {
        guard !indices.isEmpty else { return [] }
        let diagnostics = knownDiagnostics ?? validate(configSnippet(for: indices, in: lines))
        guard !diagnostics.isEmpty else { return [] }

        if indices.count == 1 {
            return [(indices[0], diagnostics)]
        }

        let mid = indices.count / 2
        let left = Array(indices[..<mid])
        let right = Array(indices[mid...])

        let leftDiagnostics = validate(configSnippet(for: left, in: lines))
        let rightDiagnostics = validate(configSnippet(for: right, in: lines))

        // If each half passes independently, a cross-line interaction triggered the error.
        // Validate incrementally so earlier valid lines (including valid `config-file`
        // includes) are preserved and only the conflicting line(s) are dropped.
        if leftDiagnostics.isEmpty && rightDiagnostics.isEmpty {
            var accepted: [String] = []
            var conflicting: [(index: Int, diagnostics: [String])] = []
            for idx in indices {
                let candidate = (accepted + [lines[idx]]).joined(separator: "\n") + "\n"
                let candidateDiagnostics = validate(candidate)
                if candidateDiagnostics.isEmpty {
                    accepted.append(lines[idx])
                } else {
                    conflicting.append((idx, candidateDiagnostics))
                }
            }
            return conflicting
        }

        var bad: [(index: Int, diagnostics: [String])] = []
        if !leftDiagnostics.isEmpty {
            bad.append(contentsOf: findOffendingLines(
                in: left,
                lines: lines,
                knownDiagnostics: leftDiagnostics,
                validate: validate
            ))
        }
        if !rightDiagnostics.isEmpty {
            bad.append(contentsOf: findOffendingLines(
                in: right,
                lines: lines,
                knownDiagnostics: rightDiagnostics,
                validate: validate
            ))
        }
        return bad
    }

    private static func configSnippet(for indices: [Int], in lines: [String]) -> String {
        indices.map { lines[$0] }.joined(separator: "\n") + "\n"
    }

    /// Reuses a single temporary directory and config file across all `GhosttyKit` validation
    /// calls in a sanitization pass to eliminate per-line temp-file creation and atomic rename overhead.
    private final class ValidationSession {
        private let tempDir: URL
        private let checkFileURL: URL
        private var dirCreated = false

        init() {
            self.tempDir = FileManager.default.temporaryDirectory
                .appendingPathComponent("mewty-config-check-\(UUID().uuidString)", isDirectory: true)
            self.checkFileURL = tempDir.appendingPathComponent("check.conf")
        }

        func validate(_ configText: String) -> [String] {
            if !dirCreated {
                do {
                    try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
                    dirCreated = true
                } catch {
                    return ["failed to create temp config directory: \(error.localizedDescription)"]
                }
            }

            do {
                try configText.write(to: checkFileURL, atomically: false, encoding: .utf8)
            } catch {
                return ["failed to write temp config: \(error.localizedDescription)"]
            }

            guard let rawConfig = ghostty_config_new() else {
                return ["ghostty_config_new returned nil"]
            }
            defer { ghostty_config_free(rawConfig) }

            ghostty_config_load_file(rawConfig, checkFileURL.path)
            ghostty_config_finalize(rawConfig)

            let count = ghostty_config_diagnostics_count(rawConfig)
            guard count > 0 else { return [] }

            return (0 ..< count).map { index in
                let diag = ghostty_config_get_diagnostic(rawConfig, index)
                return String(cString: diag.message)
            }
        }

        func cleanup() {
            guard dirCreated else { return }
            try? FileManager.default.removeItem(at: tempDir)
            dirCreated = false
        }
    }
}
