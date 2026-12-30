import Foundation
import GhosttyKit
import GhosttyTerminal

/// Provenance of a single line inside a merged/pre-expanded Ghostty configuration.
public struct GhosttyConfigSourceLine: Equatable, Sendable {
    public let text: String
    public let sourceFile: URL?
    public let lineNumber: Int?

    public init(text: String, sourceFile: URL? = nil, lineNumber: Int? = nil) {
        self.text = text
        self.sourceFile = sourceFile
        self.lineNumber = lineNumber
    }
}

public struct GhosttyDroppedConfigLine: Equatable, Sendable {
    public let line: String
    public let sourceFile: URL?
    public let lineNumber: Int?
    public let diagnostics: [String]

    public init(
        line: String,
        sourceFile: URL? = nil,
        lineNumber: Int? = nil,
        diagnostics: [String]
    ) {
        self.line = line
        self.sourceFile = sourceFile
        self.lineNumber = lineNumber
        self.diagnostics = diagnostics
    }
}

/// Indicates where an effective Ghostty-related terminal setting originated.
public enum GhosttyValueSource: Equatable, Sendable {
    case mewtyOverride
    case ghosttyConfig
    case ghosttyDefault

    public var displayLabel: String {
        switch self {
        case .mewtyOverride: "Mewty"
        case .ghosttyConfig: "Ghostty"
        case .ghosttyDefault: "Default"
        }
    }
}

/// Real resolved values read back from a finalized `ghostty_config_t`.
public struct GhosttyEffectiveConfigValues: Equatable, Sendable {
    public let fontFamily: String?
    public let fontSize: Float?
    public let cursorBlink: Bool?
    public let scrollbackLimitBytes: UInt?
    public let isScrollbackUnlimited: Bool
    public let middleClickAction: UInt8?

    public init(
        fontFamily: String? = nil,
        fontSize: Float? = nil,
        cursorBlink: Bool? = nil,
        scrollbackLimitBytes: UInt? = nil,
        isScrollbackUnlimited: Bool = false,
        middleClickAction: UInt8? = nil
    ) {
        self.fontFamily = fontFamily
        self.fontSize = fontSize
        self.cursorBlink = cursorBlink
        self.scrollbackLimitBytes = scrollbackLimitBytes
        self.isScrollbackUnlimited = isScrollbackUnlimited
        self.middleClickAction = middleClickAction
    }
}

public struct GhosttyConfigBuildResult: Equatable, Sendable {
    public let mergedConfig: String
    /// Expanded user config text (without host-enforced overrides) used to inspect real inherited values.
    public let expandedUserConfig: String
    public let loadedUserFiles: [URL]
    public let sourceLines: [GhosttyConfigSourceLine]
    public let droppedLines: [GhosttyDroppedConfigLine]

    public init(
        mergedConfig: String,
        expandedUserConfig: String = "",
        loadedUserFiles: [URL],
        sourceLines: [GhosttyConfigSourceLine] = [],
        droppedLines: [GhosttyDroppedConfigLine] = []
    ) {
        self.mergedConfig = mergedConfig
        self.expandedUserConfig = expandedUserConfig
        self.loadedUserFiles = loadedUserFiles
        self.sourceLines = sourceLines
        self.droppedLines = droppedLines
    }
}

/// Discovers, pre-expands `config-file` includes, validates, and overlays the user's native
/// Ghostty configuration so startup, preflight, hot-reload, and settings preview share one
/// authoritative result without letting nested includes clobber host-enforced constraints.
public enum GhosttyConfigLoader {
    private static let maxIncludeDepth = 16
    private static let maxIncludedFiles = 64
    private static let maxTotalExpandedBytes = 4 * 1024 * 1024

    /// App-owned shortcuts unbound from Ghostty so `AppTerminalView.performKeyEquivalent`
    /// lets AppKit menus and window navigation handle them cleanly.
    ///
    /// Follows Ghostty's own macOS shortcut philosophy:
    /// - Keeps Ghostty's terminal-native keys intact (`⌘K` clear_screen, `⌘+`/`⌘-`/`⌘0` font zoom,
    ///   `⌘↑`/`⌘↓` jump_to_prompt, `⌘C`/`⌘V`/`⌘A` clipboard, `⌥←`/`⌥→` word motion).
    /// - Takes ownership ONLY of the app, window, tab, and palette shortcuts in `Shortcut`.
    public static let hostUnboundKeybinds: [String] =
        (Shortcut.allCases.filter { !$0.isHandledByGhostty }.map(\.keys) + KeyCombination.tabSlots.map(KeyCombination.goToTab))
            .flatMap(\.ghosttyTriggers)
            .map { "\($0)=unbind" }

    /// Minimal Mewty defaults applied *before* user config so user Ghostty preferences always win.
    /// Never emits removed Ghostty-overlapping settings (padding, option-as-alt, shell-integration,
    /// paste-protection, font-thicken, cursor-style, copy-on-select).
    public static let baseDefaults = TerminalConfiguration { builder in
        builder.withCustom("window-padding-balance", "true")
        builder.withCustom("window-padding-color", "extend")
        builder.withCustom("clipboard-read", "deny")
        builder.withCustom("clipboard-write", "allow")
        builder.withCustom("scrollbar", "never")
    }

    /// Host-enforced Ghostty overrides applied *after* user config files and all expanded includes
    /// so app-owned interaction contracts (such as disabling middle-click paste) remain consistent.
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

    /// Builds a merged Ghostty configuration layering:
    /// Mewty minimal base defaults -> user Ghostty config files with real recursive `config-file`
    /// pre-expansion (matching Ghostty's own recursive load order) -> host-enforced overrides &
    /// targeted Mewty shortcut unbinds.
    public static func buildMergedConfig(
        userFiles: [URL]? = nil,
        homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser,
        readFile: (URL) throws -> String = { try String(contentsOf: $0, encoding: .utf8) }
    ) -> GhosttyConfigBuildResult {
        let resolvedFiles = userFiles ?? discoverUserConfigFiles(homeDirectory: homeDirectory)
        var sourceLines: [GhosttyConfigSourceLine] = []
        for line in baseDefaults.rendered.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline) {
            sourceLines.append(GhosttyConfigSourceLine(text: String(line)))
        }

        var expander = IncludeExpander(homeDirectory: homeDirectory)
        for fileURL in resolvedFiles {
            expander.expandRoot(fileURL: fileURL, readFile: readFile)
        }
        let loadedFiles = expander.loadedFiles
        let userLines = expander.userLines
        let droppedLines = expander.droppedLines
        sourceLines.append(contentsOf: userLines)

        let hostOverrides = hostEnforcedLines + hostUnboundKeybinds.map { "keybind = \($0)" }
        for line in hostOverrides {
            sourceLines.append(GhosttyConfigSourceLine(text: line))
        }

        let merged = sourceLines.map(\.text).joined(separator: "\n") + "\n"
        let expandedUser = userLines.isEmpty ? "" : (userLines.map(\.text).joined(separator: "\n") + "\n")

        return GhosttyConfigBuildResult(
            mergedConfig: merged,
            expandedUserConfig: expandedUser,
            loadedUserFiles: loadedFiles,
            sourceLines: sourceLines,
            droppedLines: droppedLines
        )
    }

    /// Parses a single `config-file = ...` directive value, returning `nil` if the line is not
    /// a `config-file` directive, or `.reset` for an empty `config-file =` reset, or `.include`.
    enum ConfigFileDirective: Equatable {
        case reset
        case include(path: String, optional: Bool)
    }

    static func parseConfigFileDirective(_ line: String) -> ConfigFileDirective? {
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty, !trimmed.hasPrefix("#"),
              let eqIndex = trimmed.firstIndex(of: "=")
        else { return nil }

        let key = trimmed[..<eqIndex].trimmingCharacters(in: .whitespaces)
        guard key == "config-file" else { return nil }

        var rawValue = String(trimmed[trimmed.index(after: eqIndex)...]).trimmingCharacters(in: .whitespaces)
        if rawValue.isEmpty {
            return .reset
        }

        var optional = false
        if rawValue.hasPrefix("?") {
            optional = true
            rawValue.removeFirst()
            rawValue = rawValue.trimmingCharacters(in: .whitespaces)
        }

        if rawValue.count >= 2, rawValue.hasPrefix("\""), rawValue.hasSuffix("\"") {
            let unquoted = unescapeGhosttyQuotedString(String(rawValue.dropFirst().dropLast()))
            if !optional, unquoted.hasPrefix("?") {
                optional = true
                let path = String(unquoted.dropFirst())
                return path.isEmpty ? .reset : .include(path: path, optional: true)
            }
            return unquoted.isEmpty ? .reset : .include(path: unquoted, optional: optional)
        }

        return rawValue.isEmpty ? .reset : .include(path: rawValue, optional: optional)
    }

    /// Rewrites relative `config-file = ...` entries to absolute paths.
    public static func normalizeRelativeIncludes(in contents: String, relativeTo directory: URL) -> String {
        contents
            .split(omittingEmptySubsequences: false, whereSeparator: \.isNewline)
            .map { rawLine -> String in
                let line = String(rawLine)
                guard case let .include(rawPath, optional) = parseConfigFileDirective(line) else {
                    return line
                }
                guard !rawPath.hasPrefix("/"), !rawPath.hasPrefix("~") else {
                    return line
                }
                let resolved = directory.appendingPathComponent(rawPath).standardizedFileURL.path
                let needsQuotes = resolved.contains(where: \.isWhitespace) || resolved.contains("\"")
                let formattedPath = needsQuotes
                    ? "\"\(resolved.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\""))\""
                    : resolved
                return "config-file = \(optional ? "?" : "")\(formattedPath)"
            }
            .joined(separator: "\n")
    }

    /// Filters out only lines that produce Ghostty config diagnostics while keeping every valid
    /// user preference intact and preserving original source file & line numbers.
    ///
    /// Fast-paths reliably reported line numbers first, then re-validates, falling back to
    /// divide-and-conquer + incremental cross-line pruning when diagnostics omit line numbers
    /// or involve cross-line / nested conflicts.
    public static func sanitize(
        configText: String,
        loadedUserFiles: [URL] = [],
        sourceLines: [GhosttyConfigSourceLine] = [],
        priorDroppedLines: [GhosttyDroppedConfigLine] = [],
        expandedUserConfig: String = "",
        validator: ((String) -> [String])? = nil
    ) -> GhosttyConfigBuildResult {
        if let validator {
            return sanitizeWithValidator(
                configText: configText,
                loadedUserFiles: loadedUserFiles,
                sourceLines: sourceLines,
                priorDroppedLines: priorDroppedLines,
                expandedUserConfig: expandedUserConfig,
                validate: validator
            )
        }

        let session = ValidationSession()
        defer { session.cleanup() }
        return sanitizeWithValidator(
            configText: configText,
            loadedUserFiles: loadedUserFiles,
            sourceLines: sourceLines,
            priorDroppedLines: priorDroppedLines,
            expandedUserConfig: expandedUserConfig,
            validate: { session.validate($0) }
        )
    }

    /// Extracts the primary effective `font-family = ...` value declared in a Ghostty config string
    /// (ignoring comments, honoring `font-family =` list resets, and picking the primary entry rather
    /// than trailing fallback fonts).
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

    /// Reads back real finalized Ghostty config values from `libghostty` (`ghostty_config_get`),
    /// optionally loading `config-file` includes recursively via `ghostty_config_load_recursive_files`
    /// (for direct parity verification against Ghostty's own loader).
    public static func readEffectiveValues(
        from configText: String,
        loadRecursiveFiles: Bool = false
    ) -> GhosttyEffectiveConfigValues {
        let tmpDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("mewty-readback-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }
        let fileURL = tmpDir.appendingPathComponent("config")
        try? configText.write(to: fileURL, atomically: false, encoding: .utf8)
        return readEffectiveValues(fromFile: fileURL, loadRecursiveFiles: loadRecursiveFiles)
    }

    /// Reads back real finalized Ghostty config values from a file path via `libghostty`.
    public static func readEffectiveValues(
        fromFile fileURL: URL,
        loadRecursiveFiles: Bool = false
    ) -> GhosttyEffectiveConfigValues {
        guard let rawConfig = ghostty_config_new() else {
            return GhosttyEffectiveConfigValues()
        }
        defer { ghostty_config_free(rawConfig) }

        ghostty_config_load_file(rawConfig, fileURL.path)
        if loadRecursiveFiles {
            ghostty_config_load_recursive_files(rawConfig)
        }
        ghostty_config_finalize(rawConfig)

        var fontSize: Float = 0
        let hasFontSize = readConfigField(rawConfig, key: "font-size", into: &fontSize)

        var blink: Bool = false
        let hasBlink = readConfigField(rawConfig, key: "cursor-style-blink", into: &blink)

        var middleClick: UInt8 = 0
        let hasMiddleClick = readConfigField(rawConfig, key: "middle-click-action", into: &middleClick)

        let rawText = (try? String(contentsOf: fileURL, encoding: .utf8)) ?? ""
        let parsedScrollback = ghostty_config_diagnostics_count(rawConfig) == 0
            ? extractScrollbackSetting(from: rawText)
            : nil
        let effectiveScrollback: UInt?
        let isUnlimited: Bool
        if let parsedScrollback {
            switch parsedScrollback {
            case .unlimited:
                effectiveScrollback = nil
                isUnlimited = true
            case let .bytes(bytes):
                effectiveScrollback = bytes
                isUnlimited = false
            }
        } else {
            effectiveScrollback = nil
            isUnlimited = false
        }
        return GhosttyEffectiveConfigValues(
            fontFamily: extractFontFamily(from: rawText),
            fontSize: hasFontSize ? fontSize : nil,
            cursorBlink: hasBlink ? blink : nil,
            scrollbackLimitBytes: effectiveScrollback,
            isScrollbackUnlimited: isUnlimited,
            middleClickAction: hasMiddleClick ? middleClick : nil
        )
    }

    private enum ParsedScrollbackSetting: Equatable {
        case bytes(UInt)
        case unlimited
    }

    private static func extractScrollbackSetting(from configText: String) -> ParsedScrollbackSetting? {
        var latest: ParsedScrollbackSetting?
        for rawLine in configText.split(whereSeparator: \.isNewline) {
            let trimmed = rawLine.trimmingCharacters(in: .whitespaces)
            guard !trimmed.isEmpty, !trimmed.hasPrefix("#"),
                  let eqIdx = trimmed.firstIndex(of: "=")
            else { continue }
            let key = trimmed[..<eqIdx].trimmingCharacters(in: .whitespaces)
            guard key == "scrollback-limit" || key == "scrollback-limit-bytes" else { continue }
            let value = trimmed[trimmed.index(after: eqIdx)...].trimmingCharacters(in: .whitespaces)
            if value.lowercased() == "unlimited" {
                latest = .unlimited
            } else if let parsed = UInt(value) {
                latest = .bytes(parsed)
            }
        }
        return latest
    }

    /// Extracts the last valid finite `scrollback-limit` / `scrollback-limit-bytes` value in bytes from
    /// finalized config text (returns `nil` when unset or `unlimited`).
    public static func extractScrollbackLimitBytes(from configText: String) -> UInt? {
        guard case let .bytes(bytes) = extractScrollbackSetting(from: configText) else {
            return nil
        }
        return bytes
    }

    /// Reads back Ghostty's built-in default values (empty config finalized by `libghostty`).
    public static func readGhosttyDefaultValues() -> GhosttyEffectiveConfigValues {
        readEffectiveValues(from: "")
    }

    /// Checks via real `libghostty` whether an action string (e.g. `"clear_screen"`,
    /// `"increase_font_size:1"`, `"copy_to_clipboard"`) currently has a keybind trigger in `configText`.
    public static func hasActionBinding(_ action: String, in configText: String) -> Bool {
        withFinalizedConfig(configText) { cfg in
            let trigger = action.withCString { cStr in
                ghostty_config_trigger(cfg, cStr, UInt(action.utf8.count))
            }
            switch trigger.tag {
            case GHOSTTY_TRIGGER_PHYSICAL:
                return trigger.key.physical != GHOSTTY_KEY_UNIDENTIFIED
            case GHOSTTY_TRIGGER_UNICODE:
                return trigger.key.unicode != 0
            case GHOSTTY_TRIGGER_CATCH_ALL:
                return true
            default:
                return false
            }
        } ?? false
    }

    /// Checks via real `libghostty` whether a character codepoint + modifiers (and optional macOS
    /// hardware keycode) is bound in `configText`.
    public static func isCodepointBound(
        _ scalar: UnicodeScalar,
        mods: ghostty_input_mods_e,
        keycode: UInt32 = 0,
        in configText: String
    ) -> Bool {
        withFinalizedConfig(configText) { cfg in
            var event = ghostty_input_key_s()
            event.action = GHOSTTY_ACTION_PRESS
            event.mods = mods
            event.consumed_mods = GHOSTTY_MODS_NONE
            event.keycode = keycode
            event.text = nil
            event.unshifted_codepoint = scalar.value
            event.composing = false
            return ghostty_config_key_is_binding(cfg, event)
        } ?? false
    }

    private static func withFinalizedConfig<T>(
        _ configText: String,
        body: (ghostty_config_t) -> T
    ) -> T? {
        let tmpDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("mewty-cfg-inspect-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }
        let fileURL = tmpDir.appendingPathComponent("config")
        try? configText.write(to: fileURL, atomically: false, encoding: .utf8)

        guard let rawConfig = ghostty_config_new() else { return nil }
        defer { ghostty_config_free(rawConfig) }
        ghostty_config_load_file(rawConfig, fileURL.path)
        ghostty_config_finalize(rawConfig)
        return body(rawConfig)
    }

    private static func readConfigField<T>(
        _ config: ghostty_config_t,
        key: String,
        into out: inout T
    ) -> Bool {
        key.withCString { cKey in
            withUnsafeMutableBytes(of: &out) { buffer in
                guard let baseAddress = buffer.baseAddress else { return false }
                return ghostty_config_get(config, baseAddress, cKey, UInt(key.utf8.count))
            }
        }
    }

    private static func unescapeGhosttyQuotedString(_ raw: String) -> String {
        var result = ""
        result.reserveCapacity(raw.count)
        var escaped = false
        for ch in raw {
            if escaped {
                result.append(ch)
                escaped = false
            } else if ch == "\\" {
                escaped = true
            } else {
                result.append(ch)
            }
        }
        if escaped {
            result.append("\\")
        }
        return result
    }

    // MARK: - Recursive `config-file` Pre-Expander

    /// Expands user Ghostty config files and their `config-file` references matching Ghostty's
    /// `ghostty_config_load_recursive_files` order: breadth-first across levels (each file's own
    /// lines run first, then queued includes in FIFO order) while loading each canonical path at
    /// most once (preventing cycles and matching Ghostty's repeat-include semantics), honoring
    /// `config-file =` resets, per-file relative paths, optional `?`, and resource caps.
    private struct IncludeExpander {
        private struct QueueEntry {
            let fileURL: URL
            let depth: Int
            let optional: Bool
            let originLine: String?
            let originFile: URL?
            let originLineNumber: Int?
            let ancestors: Set<String>
        }

        let homeDirectory: URL
        var loadedFiles: [URL] = []
        var loadedCanonicalPaths = Set<String>()
        var userLines: [GhosttyConfigSourceLine] = []
        var droppedLines: [GhosttyDroppedConfigLine] = []

        private var expandedFileCount = 0
        private var totalBytes = 0

        init(homeDirectory: URL) {
            self.homeDirectory = homeDirectory
        }

        mutating func expandRoot(fileURL: URL, readFile: (URL) throws -> String) {
            var queue: [QueueEntry] = [
                QueueEntry(
                    fileURL: fileURL,
                    depth: 0,
                    optional: false,
                    originLine: nil,
                    originFile: nil,
                    originLineNumber: nil,
                    ancestors: []
                ),
            ]
            var head = 0

            while head < queue.count {
                let entry = queue[head]
                head += 1

                guard entry.depth <= GhosttyConfigLoader.maxIncludeDepth else {
                    if let originLine = entry.originLine {
                        droppedLines.append(GhosttyDroppedConfigLine(
                            line: originLine,
                            sourceFile: entry.originFile,
                            lineNumber: entry.originLineNumber,
                            diagnostics: ["config-file include depth limit exceeded (\(GhosttyConfigLoader.maxIncludeDepth))"]
                        ))
                    }
                    continue
                }

                let canonical = PathUtils.canonicalPath(entry.fileURL.path, homeDirectory: homeDirectory)
                guard !canonical.isEmpty else { continue }

                if entry.ancestors.contains(canonical) {
                    if let originLine = entry.originLine {
                        droppedLines.append(GhosttyDroppedConfigLine(
                            line: originLine,
                            sourceFile: entry.originFile,
                            lineNumber: entry.originLineNumber,
                            diagnostics: ["cyclic config-file include skipped: \(entry.fileURL.path)"]
                        ))
                    }
                    continue
                }

                // Match libghostty's recursive loader: each canonical file is loaded at most once.
                if loadedCanonicalPaths.contains(canonical) {
                    continue
                }

                guard expandedFileCount < GhosttyConfigLoader.maxIncludedFiles else {
                    if let originLine = entry.originLine {
                        droppedLines.append(GhosttyDroppedConfigLine(
                            line: originLine,
                            sourceFile: entry.originFile,
                            lineNumber: entry.originLineNumber,
                            diagnostics: ["config-file count limit exceeded (\(GhosttyConfigLoader.maxIncludedFiles))"]
                        ))
                    }
                    continue
                }

                guard let raw = try? readFile(entry.fileURL) else {
                    if !entry.optional, let originLine = entry.originLine {
                        droppedLines.append(GhosttyDroppedConfigLine(
                            line: originLine,
                            sourceFile: entry.originFile,
                            lineNumber: entry.originLineNumber,
                            diagnostics: ["missing config-file: \(entry.fileURL.path)"]
                        ))
                    }
                    continue
                }

                let byteCount = raw.utf8.count
                guard totalBytes + byteCount <= GhosttyConfigLoader.maxTotalExpandedBytes else {
                    if let originLine = entry.originLine {
                        droppedLines.append(GhosttyDroppedConfigLine(
                            line: originLine,
                            sourceFile: entry.originFile,
                            lineNumber: entry.originLineNumber,
                            diagnostics: ["config-file total byte limit exceeded"]
                        ))
                    }
                    continue
                }

                expandedFileCount += 1
                totalBytes += byteCount
                loadedCanonicalPaths.insert(canonical)
                loadedFiles.append(entry.fileURL)

                var nextAncestors = entry.ancestors
                nextAncestors.insert(canonical)

                let baseDir = entry.fileURL.deletingLastPathComponent()
                var queuedIncludes: [(url: URL, optional: Bool, rawLine: String, lineNumber: Int)] = []

                let rawLines = raw.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline)
                for (index, slice) in rawLines.enumerated() {
                    let line = String(slice)
                    let lineNumber = index + 1
                    if let directive = GhosttyConfigLoader.parseConfigFileDirective(line) {
                        switch directive {
                        case .reset:
                            queuedIncludes.removeAll()
                        case let .include(includePath, isOptional):
                            let expandedPath = PathUtils.expandTilde(includePath, homeDirectory: homeDirectory)
                            let childURL: URL = expandedPath.hasPrefix("/")
                                ? URL(fileURLWithPath: expandedPath).standardizedFileURL
                                : baseDir.appendingPathComponent(expandedPath).standardizedFileURL
                            queuedIncludes.append((childURL, isOptional, line, lineNumber))
                        }
                    } else {
                        userLines.append(GhosttyConfigSourceLine(
                            text: line,
                            sourceFile: entry.fileURL,
                            lineNumber: lineNumber
                        ))
                    }
                }

                for include in queuedIncludes {
                    queue.append(QueueEntry(
                        fileURL: include.url,
                        depth: entry.depth + 1,
                        optional: include.optional,
                        originLine: include.rawLine,
                        originFile: entry.fileURL,
                        originLineNumber: include.lineNumber,
                        ancestors: nextAncestors
                    ))
                }
            }
        }
    }

    // MARK: - Targeted Line-Number Pruning + Divide-and-Conquer Fallback

    private static func sanitizeWithValidator(
        configText: String,
        loadedUserFiles: [URL],
        sourceLines: [GhosttyConfigSourceLine],
        priorDroppedLines: [GhosttyDroppedConfigLine],
        expandedUserConfig: String,
        validate: (String) -> [String]
    ) -> GhosttyConfigBuildResult {
        let initialDiagnostics = validate(configText)
        guard !initialDiagnostics.isEmpty else {
            return GhosttyConfigBuildResult(
                mergedConfig: configText,
                expandedUserConfig: expandedUserConfig,
                loadedUserFiles: loadedUserFiles,
                sourceLines: sourceLines,
                droppedLines: priorDroppedLines
            )
        }

        var lines = configText
            .split(omittingEmptySubsequences: false, whereSeparator: \.isNewline)
            .map(String.init)
        if lines.last == "", lines.count == sourceLines.count + 1 {
            lines.removeLast()
        }
        let effectiveSourceLines: [GhosttyConfigSourceLine] = (sourceLines.count == lines.count)
            ? sourceLines
            : lines.enumerated().map { GhosttyConfigSourceLine(text: $0.element, sourceFile: nil, lineNumber: $0.offset + 1) }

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

        // Fast path: when diagnostics report exact 1-based line numbers against the current snippet,
        // drop those exact lines directly and re-validate before falling back to divide-and-conquer.
        let targetedLineMap = extractReportedLineNumbers(from: currentDiagnostics, totalLineCount: lines.count)
        if !targetedLineMap.isEmpty {
            let activeSet = Set(remainingIndices)
            let directBad = targetedLineMap.keys.sorted().filter { activeSet.contains($0) }
            if !directBad.isEmpty {
                for idx in directBad {
                    offending.append((idx, targetedLineMap[idx] ?? currentDiagnostics))
                }
                let badSet = Set(directBad)
                remainingIndices.removeAll { badSet.contains($0) }
                currentDiagnostics = remainingIndices.isEmpty
                    ? []
                    : validate(configSnippet(for: remainingIndices, in: lines))
            }
        }

        // Fallback: divide-and-conquer + incremental cross-line conflict pruning for diagnostics
        // without line numbers, cross-line conflicts, or remaining nested errors.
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
        let newlyDropped = offending.map { item -> GhosttyDroppedConfigLine in
            let meta = effectiveSourceLines[item.index]
            return GhosttyDroppedConfigLine(
                line: lines[item.index],
                sourceFile: meta.sourceFile,
                lineNumber: meta.lineNumber,
                diagnostics: item.diagnostics
            )
        }

        var keptLines: [String] = []
        var keptSourceLines: [GhosttyConfigSourceLine] = []
        keptLines.reserveCapacity(lines.count - droppedIndexSet.count)
        keptSourceLines.reserveCapacity(lines.count - droppedIndexSet.count)
        for (idx, line) in lines.enumerated() where !droppedIndexSet.contains(idx) {
            keptLines.append(line)
            keptSourceLines.append(effectiveSourceLines[idx])
        }

        var rebuilt = keptLines.joined(separator: "\n")
        if !rebuilt.hasSuffix("\n") {
            rebuilt.append("\n")
        }

        let rebuiltUserLines = keptSourceLines.filter { $0.sourceFile != nil }.map(\.text)
        let rebuiltExpandedUser = rebuiltUserLines.isEmpty ? "" : (rebuiltUserLines.joined(separator: "\n") + "\n")

        return GhosttyConfigBuildResult(
            mergedConfig: rebuilt,
            expandedUserConfig: rebuiltExpandedUser,
            loadedUserFiles: loadedUserFiles,
            sourceLines: keptSourceLines,
            droppedLines: priorDroppedLines + newlyDropped
        )
    }

    /// Extracts reliable 0-based line indices from diagnostic strings like
    /// `/tmp/.../check.conf:12: unknown field ...` or `line 12: ...`.
    static func extractReportedLineNumbers(from diagnostics: [String], totalLineCount: Int) -> [Int: [String]] {
        var result: [Int: [String]] = [:]
        for diag in diagnostics {
            if let match = diag.firstMatch(of: #/(?:^|[\s:/])(?:check\.conf|config):(\d+)(?::|\s|$)/#),
               let oneBased = Int(match.1),
               oneBased >= 1, oneBased <= totalLineCount
            {
                result[oneBased - 1, default: []].append(diag)
                continue
            }
            if let match = diag.firstMatch(of: #/\bline\s+(\d+)\b/#),
               let oneBased = Int(match.1),
               oneBased >= 1, oneBased <= totalLineCount
            {
                result[oneBased - 1, default: []].append(diag)
            }
        }
        return result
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
