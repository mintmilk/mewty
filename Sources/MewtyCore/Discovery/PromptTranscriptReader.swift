import Foundation

/// Pure JSONL prompt extractor supporting Claude Code, Pi, Codex, and Agy session transcripts.
///
/// Provides both `extractPrompt(fromObject:agentKind:)` (for single-pass parsing inside
/// `AgentSessionParser` without double `JSONSerialization`) and `extractPrompt(fromJSONLLine:agentKind:)`
/// (with a fast substring pre-filter for standalone callers).
public enum PromptTranscriptReader {
    private static let ignoredClaudePrefixes: [String] = [
        "<local-command-caveat>",
        "<command-name>",
        "<command-message>",
        "<command-args>",
        "<local-command-stdout>",
        "<local-command-stderr>",
        "<bash-input>",
        "<bash-stdout>",
        "<bash-stderr>",
        "<system-reminder>",
        "<task-notification>",
        "[Request interrupted by user",
    ]

    private static let ignoredCodexPrefixes: [String] = [
        "<environment_context>",
        "<user_instructions>",
        "<permissions instructions>",
        "<collaboration_mode>",
        "<instructions>",
        "<turn_aborted>",
        "<subagent_notification>",
        "# agents.md",
    ]

    private static let ignoredContentBlockTypes: Set<String> = [
        "tool_result",
        "tool_use",
        "image",
        "thinking",
        "redacted_thinking",
    ]

    private static let ignoredAgyTypes: Set<String> = [
        "PLANNER_RESPONSE",
        "GENERIC",
        "SYSTEM_MESSAGE",
        "TOOL_RESPONSE",
    ]

    /// Extracts a real human user prompt from an already-parsed JSON dictionary (zero extra
    /// `JSONSerialization` work; used by `AgentSessionParser` for single-pass JSONL streaming).
    public static func extractPrompt(
        fromObject obj: [String: Any],
        agentKind: AgentKind
    ) -> PromptHistoryEntry? {
        switch agentKind {
        case .claude:
            return extractClaudePrompt(from: obj)
        case .pi:
            return extractPiPrompt(from: obj)
        case .codex:
            return extractCodexPrompt(from: obj)
        case .agy:
            return extractAgyPrompt(from: obj)
        case .shell:
            return extractClaudePrompt(from: obj)
                ?? extractPiPrompt(from: obj)
                ?? extractCodexPrompt(from: obj)
                ?? extractAgyPrompt(from: obj)
        }
    }

    /// Extracts a real human user prompt from a single JSONL line, or returns `nil` for
    /// assistant messages, tool results, metadata, or internal system wrappers.
    public static func extractPrompt(
        fromJSONLLine line: String,
        agentKind: AgentKind
    ) -> PromptHistoryEntry? {
        guard passesFastPreFilter(line: line, agentKind: agentKind) else {
            return nil
        }

        let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.first == "{",
              let data = trimmed.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else {
            return nil
        }

        return extractPrompt(fromObject: obj, agentKind: agentKind)
    }

    /// Parses all prompts from a multi-line JSONL chunk (used for initial load & unit tests).
    public static func extractPrompts(
        fromJSONLText text: String,
        agentKind: AgentKind
    ) -> [PromptHistoryEntry] {
        var results: [PromptHistoryEntry] = []
        text.enumerateLines { line, _ in
            if let entry = extractPrompt(fromJSONLLine: line, agentKind: agentKind) {
                results.append(entry)
            }
        }
        return results
    }

    /// Read-only discovery of the matching or latest session transcript `.jsonl` for a given agent and CWD.
    public static func discoverLatestTranscript(
        agentKind: AgentKind,
        workingDirectory: String,
        sessionID: String? = nil,
        claudeConfigDir: String? = nil,
        homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser,
        maxAgeSeconds: TimeInterval = 60 * 60 * 24 * 7,
        ignoreMaxAge: Bool = false,
        excludedTranscriptPaths: Set<String> = [],
        minimumModificationDate: Date? = nil,
        minimumCreationDate: Date? = nil
    ) -> URL? {
        let candidateCWDs = uniqueCandidateWorkingDirectories(workingDirectory)
        let defaultCutoff = ignoreMaxAge ? Date.distantPast : Date().addingTimeInterval(-maxAgeSeconds)
        let effectiveCutoff: Date
        if let minimumModificationDate {
            effectiveCutoff = max(defaultCutoff, minimumModificationDate)
        } else {
            effectiveCutoff = defaultCutoff
        }
        let excludedCanonical = Set(
            excludedTranscriptPaths.map { PathUtils.canonicalPath($0) }.filter { !$0.isEmpty }
        )
        let trimmedSessionID = sessionID?.trimmingCharacters(in: .whitespacesAndNewlines)
        let exactSessionID = (trimmedSessionID?.isEmpty == false) ? trimmedSessionID : nil

        for cwd in candidateCWDs {
            guard let searchDir = projectTranscriptDirectory(
                agentKind: agentKind,
                workingDirectory: cwd,
                claudeConfigDir: claudeConfigDir,
                homeDirectory: homeDirectory
            ) else {
                continue
            }

            if let exactSessionID,
               let exact = transcriptMatchingSessionID(
                   exactSessionID,
                   agentKind: agentKind,
                   in: searchDir,
                   excludedCanonicalPaths: excludedCanonical
               )
            {
                return exact
            }

            if let found = newestTranscript(
                in: searchDir,
                cutoff: effectiveCutoff,
                excludedCanonicalPaths: excludedCanonical,
                minimumCreationDate: minimumCreationDate
            ) {
                return found
            }
        }
        return nil
    }

    public static func encodeClaudeProjectDir(_ workingDirectory: String) -> String {
        let cleaned = PathUtils.normalize(workingDirectory)
        // Claude Code replaces `/`, `_`, `.`, and spaces with `-`.
        return cleaned.map { ch -> Character in
            (ch.isASCII && (ch.isLetter || ch.isNumber || ch == "-")) ? ch : "-"
        }.reduce(into: "") { $0.append($1) }
    }

    public static func encodePiProjectDir(_ workingDirectory: String) -> String {
        var cleaned = PathUtils.normalize(workingDirectory)
        if cleaned.hasPrefix("/") {
            cleaned.removeFirst()
        }
        let dashed = cleaned.replacingOccurrences(of: "/", with: "-")
        return "--\(dashed)--"
    }

    // MARK: - Per-Agent Parsers

    private static func passesFastPreFilter(line: String, agentKind: AgentKind) -> Bool {
        switch agentKind {
        case .claude:
            return line.contains("\"user\"")
        case .pi:
            return line.contains("\"message\"") && line.contains("\"user\"")
        case .codex:
            return line.contains("\"user_message\"") || line.contains("\"user\"")
        case .agy:
            return line.contains("user") || line.contains("USER")
        case .shell:
            return line.contains("user") || line.contains("USER")
        }
    }

    /// Returns `true` when `raw` is an internal harness/system wrapper rather than a real user prompt.
    public static func isInternalNoisePrompt(_ raw: String, agentKind: AgentKind) -> Bool {
        let cleaned = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty else { return true }
        let lower = cleaned.lowercased()

        switch agentKind {
        case .claude:
            return ignoredClaudePrefixes.contains { cleaned.hasPrefix($0) || lower.hasPrefix($0.lowercased()) }
        case .codex:
            return ignoredCodexPrefixes.contains { lower.hasPrefix($0) }
        case .agy:
            return cleaned.contains("<SYSTEM_MESSAGE>")
                || cleaned.hasPrefix("[Message]")
                || cleaned.hasPrefix("Created the following subagent:")
        case .pi, .shell:
            return false
        }
    }

    private static func extractClaudePrompt(from obj: [String: Any]) -> PromptHistoryEntry? {
        guard (obj["type"] as? String) == "user" else { return nil }
        if isTrueBool(obj["isSidechain"]) { return nil }
        if isTrueBool(obj["isMeta"]) { return nil }
        guard let message = obj["message"] as? [String: Any],
              (message["role"] as? String) == "user"
        else { return nil }

        guard let rawText = extractTextContent(from: message["content"], filterNoiseFor: .claude) else { return nil }
        let cleaned = rawText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty, !isInternalNoisePrompt(cleaned, agentKind: .claude) else { return nil }

        let parsedTimestamp = DateParsing.parseTimestamp(obj["timestamp"])
        let id = nonEmptyString(obj["uuid"])
            ?? nonEmptyString(obj["promptId"])
            ?? deterministicPromptID(agentKind: .claude, text: cleaned, timestamp: parsedTimestamp)

        return PromptHistoryEntry(
            id: id,
            text: cleaned,
            timestamp: parsedTimestamp ?? Date(),
            source: .transcript,
            anchorRow: nil,
            agentKind: .claude
        )
    }

    private static func extractPiPrompt(from obj: [String: Any]) -> PromptHistoryEntry? {
        guard (obj["type"] as? String) == "message",
              let message = obj["message"] as? [String: Any],
              (message["role"] as? String) == "user"
        else { return nil }

        guard let rawText = extractTextContent(from: message["content"]) else { return nil }
        let cleaned = rawText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty else { return nil }

        let parsedTimestamp = DateParsing.parseTimestamp(obj["timestamp"])
            ?? DateParsing.parseTimestamp(message["timestamp"])
        let id = nonEmptyString(obj["id"])
            ?? deterministicPromptID(agentKind: .pi, text: cleaned, timestamp: parsedTimestamp)

        return PromptHistoryEntry(
            id: id,
            text: cleaned,
            timestamp: parsedTimestamp ?? Date(),
            source: .transcript,
            anchorRow: nil,
            agentKind: .pi
        )
    }

    private static func extractCodexPrompt(from obj: [String: Any]) -> PromptHistoryEntry? {
        let type = obj["type"] as? String
        if type == "event_msg",
           let payload = obj["payload"] as? [String: Any],
           (payload["type"] as? String) == "user_message",
           let text = payload["message"] as? String
        {
            let cleaned = text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !cleaned.isEmpty, !isInternalNoisePrompt(cleaned, agentKind: .codex) else { return nil }
            let parsedTimestamp = DateParsing.parseTimestamp(obj["timestamp"])
            let id = nonEmptyString(obj["id"])
                ?? deterministicPromptID(agentKind: .codex, text: cleaned, timestamp: parsedTimestamp)
            return PromptHistoryEntry(
                id: id,
                text: cleaned,
                timestamp: parsedTimestamp ?? Date(),
                source: .transcript,
                anchorRow: nil,
                agentKind: .codex
            )
        }

        if type == "response_item",
           let payload = obj["payload"] as? [String: Any],
           (payload["role"] as? String) == "user",
           let rawText = extractTextContent(from: payload["content"], filterNoiseFor: .codex)
        {
            let cleaned = rawText.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !cleaned.isEmpty, !isInternalNoisePrompt(cleaned, agentKind: .codex) else { return nil }
            let parsedTimestamp = DateParsing.parseTimestamp(obj["timestamp"])
            let id = nonEmptyString(payload["id"])
                ?? nonEmptyString(obj["id"])
                ?? deterministicPromptID(agentKind: .codex, text: cleaned, timestamp: parsedTimestamp)
            return PromptHistoryEntry(
                id: id,
                text: cleaned,
                timestamp: parsedTimestamp ?? Date(),
                source: .transcript,
                anchorRow: nil,
                agentKind: .codex
            )
        }

        return nil
    }

    private static func extractAgyPrompt(from obj: [String: Any]) -> PromptHistoryEntry? {
        let topType = obj["type"] as? String
        if let topType, ignoredAgyTypes.contains(topType) {
            return nil
        }

        let isUserInputEvent = (topType == "USER_INPUT")
        let role = (obj["role"] as? String) ?? ((obj["message"] as? [String: Any])?["role"] as? String)
        let isUserRole = (role?.lowercased() == "user")
        guard isUserInputEvent || isUserRole else { return nil }

        let rawContent = obj["content"] ?? (obj["message"] as? [String: Any])?["content"] ?? obj["text"]
        guard let extracted = extractTextContent(from: rawContent) else { return nil }

        let trimmedExtracted = extracted.trimmingCharacters(in: .whitespacesAndNewlines)
        // Reject system-message envelopes up front even if they quote a `<USER_REQUEST>` snippet.
        if trimmedExtracted.hasPrefix("<SYSTEM_MESSAGE>") {
            return nil
        }

        let cleaned: String
        if let unwrapped = StringSanitizers.extractXMLTag("USER_REQUEST", from: trimmedExtracted) {
            cleaned = unwrapped
        } else {
            // Reject internal system/subagent notification envelopes when no <USER_REQUEST> is present.
            if isInternalNoisePrompt(trimmedExtracted, agentKind: .agy) {
                return nil
            }
            cleaned = trimmedExtracted
        }
        guard !cleaned.isEmpty else { return nil }

        let parsedTimestamp = DateParsing.parseTimestamp(obj["created_at"] ?? obj["timestamp"])
        let id = nonEmptyString(obj["id"])
            ?? nonEmptyString(obj["uuid"])
            ?? deterministicPromptID(agentKind: .agy, text: cleaned, timestamp: parsedTimestamp)

        return PromptHistoryEntry(
            id: id,
            text: cleaned,
            timestamp: parsedTimestamp ?? Date(),
            source: .transcript,
            anchorRow: nil,
            agentKind: .agy
        )
    }

    // MARK: - Helpers

    private static func extractTextContent(
        from raw: Any?,
        filterNoiseFor agentKind: AgentKind? = nil
    ) -> String? {
        if let str = raw as? String {
            return str
        }
        if let blocks = raw as? [[String: Any]] {
            var parts: [String] = []
            for block in blocks {
                if let blockType = (block["type"] as? String)?.lowercased(),
                   ignoredContentBlockTypes.contains(blockType)
                {
                    continue
                }
                if let text = block["text"] as? String, !text.isEmpty {
                    if let agentKind, isInternalNoisePrompt(text, agentKind: agentKind) {
                        continue
                    }
                    parts.append(text)
                }
            }
            return parts.isEmpty ? nil : parts.joined(separator: "\n")
        }
        return nil
    }

    private static func uniqueCandidateWorkingDirectories(_ workingDirectory: String) -> [String] {
        let normalized = PathUtils.normalize(workingDirectory)
        let canonical = PathUtils.canonicalPath(workingDirectory)
        if canonical.isEmpty || canonical == normalized {
            return normalized.isEmpty ? [] : [normalized]
        }
        return [canonical, normalized]
    }

    private static func projectTranscriptDirectory(
        agentKind: AgentKind,
        workingDirectory: String,
        claudeConfigDir: String?,
        homeDirectory: URL
    ) -> URL? {
        switch agentKind {
        case .claude:
            let encoded = encodeClaudeProjectDir(workingDirectory)
            let trimmedClaudeDir = claudeConfigDir?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            if !trimmedClaudeDir.isEmpty {
                let expanded = PathUtils.expandTilde(trimmedClaudeDir, homeDirectory: homeDirectory)
                return URL(fileURLWithPath: expanded, isDirectory: true)
                    .appendingPathComponent("projects/\(encoded)", isDirectory: true)
            }
            let defaultHome = FileManager.default.homeDirectoryForCurrentUser
            if PathUtils.canonicalPath(homeDirectory.path) == PathUtils.canonicalPath(defaultHome.path),
               let envDir = ProcessInfo.processInfo.environment["CLAUDE_CONFIG_DIR"]?.trimmingCharacters(in: .whitespacesAndNewlines),
               !envDir.isEmpty
            {
                let expanded = PathUtils.expandTilde(envDir, homeDirectory: homeDirectory)
                return URL(fileURLWithPath: expanded, isDirectory: true)
                    .appendingPathComponent("projects/\(encoded)", isDirectory: true)
            }
            return homeDirectory.appendingPathComponent(".claude/projects/\(encoded)", isDirectory: true)
        case .pi:
            let encoded = encodePiProjectDir(workingDirectory)
            return homeDirectory.appendingPathComponent(".pi/agent/sessions/\(encoded)", isDirectory: true)
        case .codex, .agy, .shell:
            return nil
        }
    }

    private static func transcriptMatchingSessionID(
        _ sessionID: String,
        agentKind: AgentKind,
        in dir: URL,
        excludedCanonicalPaths: Set<String>
    ) -> URL? {
        guard !sessionID.contains("/"), !sessionID.contains("..") else { return nil }

        if agentKind == .claude {
            let direct = dir.appendingPathComponent("\(sessionID).jsonl")
            var isDir: ObjCBool = false
            if FileManager.default.fileExists(atPath: direct.path, isDirectory: &isDir),
               !isDir.boolValue
            {
                let canonical = PathUtils.canonicalPath(direct.path)
                if excludedCanonicalPaths.isEmpty || !excludedCanonicalPaths.contains(canonical) {
                    return direct
                }
            }
        }

        guard let entries = try? FileManager.default.contentsOfDirectory(
            at: dir,
            includingPropertiesForKeys: [.isRegularFileKey, .contentModificationDateKey],
            options: [.skipsHiddenFiles]
        ) else {
            return nil
        }

        var newestMatch: (url: URL, date: Date)?
        for url in entries where url.pathExtension == "jsonl" {
            let name = url.lastPathComponent
            if name.hasPrefix("agent-") { continue }
            let stem = url.deletingPathExtension().lastPathComponent
            let matchesBoundary = stem == sessionID
                || stem.hasSuffix("-\(sessionID)")
                || stem.hasSuffix("_\(sessionID)")
                || stem.contains("-\(sessionID)-")
                || stem.contains("_\(sessionID)_")
            guard matchesBoundary else { continue }
            if !excludedCanonicalPaths.isEmpty {
                let canonical = PathUtils.canonicalPath(url.path)
                if excludedCanonicalPaths.contains(canonical) { continue }
            }
            guard let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .contentModificationDateKey]),
                  values.isRegularFile == true
            else { continue }
            let modified = values.contentModificationDate ?? .distantPast
            if let existing = newestMatch {
                if modified > existing.date {
                    newestMatch = (url, modified)
                }
            } else {
                newestMatch = (url, modified)
            }
        }
        return newestMatch?.url
    }

    private static func newestTranscript(
        in dir: URL,
        cutoff: Date,
        excludedCanonicalPaths: Set<String>,
        minimumCreationDate: Date?
    ) -> URL? {
        guard let entries = try? FileManager.default.contentsOfDirectory(
            at: dir,
            includingPropertiesForKeys: [.contentModificationDateKey, .creationDateKey, .isRegularFileKey],
            options: [.skipsHiddenFiles]
        ) else {
            return nil
        }

        var newest: (url: URL, date: Date)?
        for url in entries where url.pathExtension == "jsonl" {
            let name = url.lastPathComponent
            if name.hasPrefix("agent-") { continue } // skip Claude subagent files
            if !excludedCanonicalPaths.isEmpty {
                let canonical = PathUtils.canonicalPath(url.path)
                if excludedCanonicalPaths.contains(canonical) {
                    continue
                }
            }
            guard let values = try? url.resourceValues(forKeys: [.contentModificationDateKey, .creationDateKey, .isRegularFileKey]),
                  values.isRegularFile == true,
                  let modified = values.contentModificationDate,
                  modified >= cutoff
            else { continue }
            if let minimumCreationDate,
               let created = values.creationDate,
               created < minimumCreationDate
            {
                continue
            }

            if let current = newest {
                if modified > current.date {
                    newest = (url, modified)
                }
            } else {
                newest = (url, modified)
            }
        }
        return newest?.url
    }

    private static func nonEmptyString(_ raw: Any?) -> String? {
        guard let str = raw as? String else { return nil }
        let trimmed = str.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    private static func isTrueBool(_ raw: Any?) -> Bool {
        guard let num = raw as? NSNumber,
              CFGetTypeID(num) == CFBooleanGetTypeID()
        else { return false }
        return num.boolValue
    }

    /// Generates a stable, deterministic fallback ID (FNV-1a 64-bit) from normalized prompt text
    /// and optional timestamp so re-reads deduplicate cleanly instead of generating random UUIDs.
    private static func deterministicPromptID(
        agentKind: AgentKind,
        text: String,
        timestamp: Date?
    ) -> String {
        var parts = [agentKind.rawValue, text]
        if let timestamp {
            let millis = Int64((timestamp.timeIntervalSince1970 * 1000.0).rounded())
            parts.append(String(millis))
        }
        return "prompt-\(agentKind.rawValue)-\(StringSanitizers.fnv1a64Hex(parts))"
    }
}
