import Darwin
import Foundation
import OSLog

/// Log adapter for Claude Code transcripts:
/// - Main session: `~/.claude/projects/<encoded-cwd>/<session-id>.jsonl`
///   Tracks `Agent` / `Task` tool invocations, synchronous `tool_result` completion,
///   background `async_launched` launches (`toolUseResult.agentId`), `<task-notification>`
///   completion envelopes, `agent_progress` updates, and single-pass user prompt extraction.
/// - Subagents dir: `~/.claude/projects/<encoded-cwd>/<session-id>/subagents/`
///   Tracks `agent-<id>.jsonl` live tool execution / `AskUserQuestion` / `end_turn`
///   and `agent-<id>.meta.json` (`agentType`, `description`, `toolUseId`, `finished`).
public struct ClaudeLogAdapter: SubagentDirectoryAdapter {
    public static let subagentFilePrefix = "agent-"
    public static let transcriptExtension = ".jsonl"
    public static let metadataExtension = ".meta.json"
    private static let maxMetadataFileBytes = 64 * 1024
    private static let logger = Logger(subsystem: "dev.mewty", category: "ClaudeLogAdapter")

    public let agentKind: AgentKind = .claude

    public init() {}

    public func makeSessionParser(mainTranscriptPath: String) -> any AgentSessionParser {
        ClaudeSessionParser(mainTranscriptPath: mainTranscriptPath)
    }

    public func subagentsDirectory(forMainTranscriptPath mainPath: String) -> String? {
        Self.subagentsDirectoryPath(forMainTranscriptPath: mainPath)
    }

    public func isRelevantSubagentFile(_ fileName: String) -> Bool {
        guard fileName.hasPrefix(Self.subagentFilePrefix) else { return false }
        return fileName.hasSuffix(Self.transcriptExtension) || fileName.hasSuffix(Self.metadataExtension)
    }

    public func isSubagentMetadataFile(_ fileName: String) -> Bool {
        fileName.hasPrefix(Self.subagentFilePrefix) && fileName.hasSuffix(Self.metadataExtension)
    }

    public func subagentID(forSubagentFileName fileName: String) -> String? {
        guard fileName.hasPrefix(Self.subagentFilePrefix) else { return nil }
        if fileName.hasSuffix(Self.transcriptExtension) {
            let trimmed = String(
                fileName
                    .dropFirst(Self.subagentFilePrefix.count)
                    .dropLast(Self.transcriptExtension.count)
            )
            return trimmed.isEmpty ? nil : trimmed
        }
        if fileName.hasSuffix(Self.metadataExtension) {
            let trimmed = String(
                fileName
                    .dropFirst(Self.subagentFilePrefix.count)
                    .dropLast(Self.metadataExtension.count)
            )
            return trimmed.isEmpty ? nil : trimmed
        }
        return nil
    }

    public func parseSubagentTranscriptLine(
        _ line: String,
        subagentID: String,
        transcriptPath: String
    ) -> [LogStreamEvent] {
        if !line.contains("\"assistant\"") && !line.contains("\"user\"") {
            return []
        }
        guard let obj = AdapterJSON.parseObject(line),
              let type = AdapterJSON.string(obj["type"])
        else { return [] }

        let resolvedID = AdapterJSON.string(obj["agentId"]) ?? subagentID
        let timestamp = AdapterJSON.parseTimestamp(obj["timestamp"]) ?? Date()

        switch type {
        case "assistant":
            guard let message = obj["message"] as? [String: Any] else { return [] }
            let stopReason = AdapterJSON.string(message["stop_reason"])

            if let blocks = message["content"] as? [[String: Any]] {
                let summary = Self.inspectAssistantToolUses(in: blocks)
                if summary.asksUser {
                    return [.subagentUpsert(.waitingInput(
                        id: resolvedID,
                        activity: "Waiting for input",
                        transcriptPath: transcriptPath,
                        timestamp: timestamp
                    ))]
                }
                if let latestActivity = summary.latestToolActivity {
                    return [.subagentUpsert(.activity(
                        id: resolvedID,
                        activity: latestActivity,
                        transcriptPath: transcriptPath,
                        timestamp: timestamp
                    ))]
                }
            }

            if stopReason == "end_turn" {
                return [.subagentUpsert(.finished(
                    id: resolvedID,
                    transcriptPath: transcriptPath,
                    timestamp: timestamp
                ))]
            }

        case "user":
            guard let message = obj["message"] as? [String: Any] else { return [] }
            if let blocks = message["content"] as? [[String: Any]],
               blocks.contains(where: { ($0["type"] as? String) == "tool_result" })
            {
                return [.subagentUpsert(.activity(
                    id: resolvedID,
                    transcriptPath: transcriptPath,
                    timestamp: timestamp
                ))]
            }

        default:
            break
        }

        return []
    }

    public func parseSubagentMetadataFile(at path: String, subagentID: String) -> [LogStreamEvent] {
        guard let (data, mtime) = Self.readBoundedFile(at: path, maxBytes: Self.maxMetadataFileBytes),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else { return [] }

        let name = AdapterJSON.firstString(in: obj, keys: ["agentType", "name"])
        let task = AdapterJSON.compactSummary(AdapterJSON.string(obj["description"]))
        let toolUseID = AdapterJSON.firstString(in: obj, keys: ["toolUseId", "tool_use_id"])
        let finished = AdapterJSON.bool(obj["finished"])

        let jsonlPath = URL(fileURLWithPath: path)
            .deletingLastPathComponent()
            .appendingPathComponent("\(Self.subagentFilePrefix)\(subagentID)\(Self.transcriptExtension)")
            .path

        let aliases = toolUseID.map { [$0] } ?? []
        let status: AgentStatus? = finished.map { $0 ? .idle : .running }

        return [.subagentUpsert(SubagentUpdate(
            id: subagentID,
            aliasIDs: aliases,
            name: name,
            task: task,
            status: status,
            isFinished: finished,
            transcriptPath: jsonlPath,
            timestamp: mtime
        ))]
    }

    public func discoverLatestTranscript(context: TranscriptDiscoveryContext) -> URL? {
        PromptTranscriptReader.discoverLatestTranscript(
            agentKind: .claude,
            workingDirectory: context.workingDirectory,
            claudeConfigDir: context.claudeConfigDir,
            homeDirectory: context.homeDirectory,
            excludedTranscriptPaths: context.excludedTranscriptPaths,
            minimumModificationDate: context.minimumModificationDate,
            minimumCreationDate: context.minimumCreationDate
        )
    }

    // MARK: - Shared Internal Helpers

    fileprivate struct AgentInvocation {
        let callID: String
        let name: String
        let task: String?
        let isAsync: Bool
    }

    fileprivate struct AssistantToolSummary {
        var sawToolUse = false
        var asksUser = false
        var latestToolActivity: String?
        var agentInvocations: [AgentInvocation] = []
    }

    fileprivate static func subagentsDirectoryPath(forMainTranscriptPath mainPath: String) -> String? {
        let url = URL(fileURLWithPath: mainPath)
        guard url.pathExtension == "jsonl" else { return nil }
        let stem = url.deletingPathExtension().lastPathComponent
        guard !stem.isEmpty, !stem.hasPrefix(subagentFilePrefix) else { return nil }
        return url
            .deletingLastPathComponent()
            .appendingPathComponent(stem, isDirectory: true)
            .appendingPathComponent("subagents", isDirectory: true)
            .path
    }

    fileprivate static func derivedSubagentTranscriptPath(
        agentID: String?,
        mainTranscriptPath: String
    ) -> String? {
        guard let agentID, !agentID.isEmpty,
              let dir = subagentsDirectoryPath(forMainTranscriptPath: mainTranscriptPath)
        else { return nil }
        return URL(fileURLWithPath: dir, isDirectory: true)
            .appendingPathComponent("\(subagentFilePrefix)\(agentID)\(transcriptExtension)")
            .path
    }

    fileprivate static func inspectAssistantToolUses(in blocks: [[String: Any]]) -> AssistantToolSummary {
        var summary = AssistantToolSummary()

        for block in blocks where (block["type"] as? String) == "tool_use" {
            summary.sawToolUse = true
            let toolName = AdapterJSON.string(block["name"]) ?? ""
            if toolName == "AskUserQuestion" {
                summary.asksUser = true
                continue
            }
            let input = block["input"] as? [String: Any]
            if !toolName.isEmpty {
                summary.latestToolActivity = formatToolActivity(toolName: toolName, input: input)
            }
            if (toolName == "Agent" || toolName == "Task"),
               let callID = AdapterJSON.string(block["id"])
            {
                let inputDict = input ?? [:]
                let name = AdapterJSON.firstString(in: inputDict, keys: ["subagent_type", "name"])
                    ?? "Subagent"
                let task = AdapterJSON.compactSummary(
                    AdapterJSON.firstString(in: inputDict, keys: ["description", "prompt"])
                )
                let isAsync = AdapterJSON.bool(inputDict["run_in_background"]) ?? false
                summary.agentInvocations.append(
                    AgentInvocation(callID: callID, name: name, task: task, isAsync: isAsync)
                )
            }
        }
        return summary
    }

    fileprivate static func formatToolActivity(toolName: String, input: [String: Any]?) -> String {
        guard let input else { return toolName }
        switch toolName {
        case "Bash":
            if let desc = AdapterJSON.compactSummary(AdapterJSON.string(input["description"]), maxLength: 48) {
                return desc
            }
            if let cmd = AdapterJSON.compactSummary(AdapterJSON.string(input["command"]), maxLength: 40) {
                return "Bash: \(cmd)"
            }
        case "Read", "Edit", "Write":
            if let path = AdapterJSON.string(input["file_path"]) {
                return "\(toolName) \((path as NSString).lastPathComponent)"
            }
        case "Grep", "Glob":
            if let pattern = AdapterJSON.compactSummary(AdapterJSON.string(input["pattern"]), maxLength: 36) {
                return "\(toolName) \(pattern)"
            }
        default:
            break
        }
        return toolName
    }

    private static func readBoundedFile(at path: String, maxBytes: Int) -> (data: Data, mtime: Date)? {
        let fd = Darwin.open(path, O_RDONLY | O_CLOEXEC)
        guard fd >= 0 else { return nil }
        defer { Darwin.close(fd) }

        var st = stat()
        guard Darwin.fstat(fd, &st) == 0,
              (st.st_mode & S_IFMT) == S_IFREG,
              st.st_size > 0
        else {
            return nil
        }

        let fileSize = Int(st.st_size)
        guard fileSize <= maxBytes else {
            logger.warning("Skipping oversized metadata file (\(fileSize) bytes > \(maxBytes)): \(path, privacy: .public)")
            return nil
        }

        var data = Data(count: fileSize)
        var totalRead = 0
        let ok = data.withUnsafeMutableBytes { raw -> Bool in
            guard let base = raw.baseAddress else { return false }
            while totalRead < fileSize {
                let n = Darwin.read(fd, base.advanced(by: totalRead), fileSize - totalRead)
                if n > 0 {
                    totalRead += n
                } else if n == 0 {
                    break
                } else if errno == EINTR {
                    continue
                } else {
                    return false
                }
            }
            return true
        }
        guard ok, totalRead > 0 else { return nil }
        if totalRead < fileSize {
            data.count = totalRead
        }

        let mtime = Date(
            timeIntervalSince1970: TimeInterval(st.st_mtimespec.tv_sec)
                + TimeInterval(st.st_mtimespec.tv_nsec) / 1_000_000_000.0
        )
        return (data, mtime)
    }
}

// MARK: - Stateful Per-Session Parser

private final class ClaudeSessionParser: AgentSessionParser, @unchecked Sendable {
    private struct TrackedCall {
        let id: String
        var name: String?
        var task: String?
        var agentID: String?
        var isAsync: Bool
    }

    let agentKind: AgentKind = .claude
    let mainTranscriptPath: String

    private var trackedCalls: [String: TrackedCall] = [:]

    init(mainTranscriptPath: String) {
        self.mainTranscriptPath = mainTranscriptPath
    }

    func parseMainTranscriptLine(_ line: String, extractPrompts: Bool) -> [LogStreamEvent] {
        // Fast pre-filter for high-throughput >10MB JSONL scanning:
        // skip bulky api-request/file-history/snapshot lines without full JSON parsing.
        if !line.contains("\"assistant\"")
            && !line.contains("\"user\"")
            && !line.contains("\"queue-operation\"")
            && !line.contains("\"progress\"")
        {
            return []
        }

        guard let obj = AdapterJSON.parseObject(line),
              let type = AdapterJSON.string(obj["type"])
        else { return [] }

        let timestamp = AdapterJSON.parseTimestamp(obj["timestamp"]) ?? Date()
        var events: [LogStreamEvent] = []

        switch type {
        case "assistant":
            guard AdapterJSON.bool(obj["isSidechain"]) != true else { return [] }
            guard let message = obj["message"] as? [String: Any] else { return [] }

            var summary = ClaudeLogAdapter.AssistantToolSummary()
            if let blocks = message["content"] as? [[String: Any]] {
                summary = ClaudeLogAdapter.inspectAssistantToolUses(in: blocks)
                for invocation in summary.agentInvocations {
                    trackedCalls[invocation.callID] = TrackedCall(
                        id: invocation.callID,
                        name: invocation.name,
                        task: invocation.task,
                        agentID: nil,
                        isAsync: invocation.isAsync
                    )
                    events.append(.subagentUpsert(.started(
                        id: invocation.callID,
                        name: invocation.name,
                        task: invocation.task,
                        isProvisional: true,
                        timestamp: timestamp
                    )))
                }
            }

            let stopReason = AdapterJSON.string(message["stop_reason"])
            if summary.asksUser {
                events.append(.sessionStatus(.waitingInput))
            } else if summary.sawToolUse || stopReason == "tool_use" {
                events.append(.sessionStatus(.running))
            } else if stopReason == "end_turn" {
                events.append(.sessionStatus(.idle))
            }

        case "user":
            guard AdapterJSON.bool(obj["isSidechain"]) != true else { return [] }

            // Single-pass user prompt extraction on the already-parsed JSON dict.
            if extractPrompts,
               let prompt = PromptTranscriptReader.extractPrompt(fromObject: obj, agentKind: .claude)
            {
                events.append(.userPrompt(prompt))
            }

            let message = obj["message"] as? [String: Any]
            let content = message?["content"]

            // 1. Background subagent `<task-notification>` delivered as user message.
            if let text = content as? String, text.contains("<task-notification>") {
                if let update = parseTaskNotification(text, timestamp: timestamp) {
                    events.append(.subagentUpsert(update))
                }
                return events
            }

            // 2. `tool_result` blocks matching previously spawned `Agent` / `Task` calls.
            var sawAnyToolResult = false
            if let blocks = content as? [[String: Any]] {
                let toolResultBlocks = blocks.filter { ($0["type"] as? String) == "tool_result" }
                sawAnyToolResult = !toolResultBlocks.isEmpty

                let topResult = obj["toolUseResult"] as? [String: Any]
                let topResultToolUseID = topResult.flatMap {
                    AdapterJSON.firstString(in: $0, keys: ["toolUseId", "tool_use_id"])
                }
                let isSingleToolResult = (toolResultBlocks.count == 1)

                for block in toolResultBlocks {
                    guard let callID = AdapterJSON.string(block["tool_use_id"]) else { continue }
                    let tracked = trackedCalls[callID]

                    // Prevent multi-tool_result cross-aliasing: only bind top-level `toolUseResult`
                    // when this block is a tracked Agent/Task call OR it is the sole tool_result
                    // block in the message (and does not explicitly belong to another tool_use_id).
                    let topMatchesBlock: Bool
                    if let explicitID = topResultToolUseID {
                        topMatchesBlock = (explicitID == callID)
                    } else {
                        topMatchesBlock = (tracked != nil || isSingleToolResult)
                    }
                    let applicableTopResult = topMatchesBlock ? topResult : nil

                    let resultAgentID = applicableTopResult.flatMap { AdapterJSON.string($0["agentId"]) }
                    let resultStatus = applicableTopResult.flatMap { AdapterJSON.string($0["status"]) }?.lowercased()
                    let isAsyncLaunch = (applicableTopResult.flatMap { AdapterJSON.bool($0["isAsync"]) } ?? false)
                        || resultStatus == "async_launched"

                    guard tracked != nil || resultAgentID != nil else { continue }

                    let canonicalID = resultAgentID ?? tracked?.agentID ?? callID
                    let aliases = canonicalID == callID ? [] : [callID]
                    let derivedTranscript = ClaudeLogAdapter.derivedSubagentTranscriptPath(
                        agentID: resultAgentID,
                        mainTranscriptPath: mainTranscriptPath
                    )
                    let description = applicableTopResult.flatMap {
                        AdapterJSON.compactSummary(AdapterJSON.string($0["description"]))
                    } ?? tracked?.task

                    if var updatedCall = tracked {
                        updatedCall.agentID = canonicalID
                        updatedCall.isAsync = updatedCall.isAsync || isAsyncLaunch
                        trackedCalls[callID] = updatedCall
                    }

                    if isAsyncLaunch {
                        events.append(.subagentUpsert(.started(
                            id: canonicalID,
                            aliasIDs: aliases,
                            name: tracked?.name,
                            task: description,
                            transcriptPath: derivedTranscript,
                            isProvisional: false,
                            timestamp: timestamp
                        )))
                    } else {
                        let isError = (AdapterJSON.bool(block["is_error"]) ?? false)
                            || resultStatus == "error"
                            || resultStatus == "failed"
                        trackedCalls.removeValue(forKey: callID)
                        events.append(.subagentUpsert(.finished(
                            id: canonicalID,
                            aliasIDs: aliases,
                            name: tracked?.name,
                            task: description,
                            isError: isError,
                            transcriptPath: derivedTranscript,
                            timestamp: timestamp
                        )))
                    }
                }
            }

            if sawAnyToolResult {
                events.append(.sessionStatus(.running))
            }

        case "queue-operation":
            if let content = AdapterJSON.string(obj["content"]),
               content.contains("<task-notification>"),
               let update = parseTaskNotification(content, timestamp: timestamp)
            {
                events.append(.subagentUpsert(update))
            }

        case "progress":
            if let data = obj["data"] as? [String: Any],
               AdapterJSON.string(data["type"]) == "agent_progress"
            {
                let agentID = AdapterJSON.string(data["agentId"])
                let parentToolUseID = AdapterJSON.string(obj["parentToolUseID"])
                    ?? AdapterJSON.string(data["parentToolUseID"])
                guard let primaryID = agentID ?? parentToolUseID else { return [] }
                let aliases = (agentID != nil && parentToolUseID != nil && agentID != parentToolUseID)
                    ? [parentToolUseID!]
                    : []
                let activity = extractProgressActivity(from: data)
                let derivedTranscript = ClaudeLogAdapter.derivedSubagentTranscriptPath(
                    agentID: agentID,
                    mainTranscriptPath: mainTranscriptPath
                )
                events.append(.subagentUpsert(.activity(
                    id: primaryID,
                    aliasIDs: aliases,
                    activity: activity,
                    transcriptPath: derivedTranscript,
                    timestamp: timestamp
                )))
            }

        default:
            break
        }

        return events
    }

    private func parseTaskNotification(_ text: String, timestamp: Date) -> SubagentUpdate? {
        let taskID = AdapterJSON.extractXMLTag("task-id", from: text)
        let toolUseID = AdapterJSON.extractXMLTag("tool-use-id", from: text)
        guard let primaryID = taskID ?? toolUseID else { return nil }

        let rawStatus = AdapterJSON.extractXMLTag("status", from: text)?.lowercased() ?? "completed"
        let isRunning = (rawStatus == "running" || rawStatus == "in_progress")
        let isError = (rawStatus == "failed" || rawStatus == "error")
        let summary = AdapterJSON.compactSummary(AdapterJSON.extractXMLTag("summary", from: text))

        let aliases = (taskID != nil && toolUseID != nil && taskID != toolUseID) ? [toolUseID!] : []
        let tracked = toolUseID.flatMap { trackedCalls[$0] }
        if !isRunning, let toolUseID {
            trackedCalls.removeValue(forKey: toolUseID)
        }
        let transcriptPath = ClaudeLogAdapter.derivedSubagentTranscriptPath(
            agentID: taskID,
            mainTranscriptPath: mainTranscriptPath
        )

        if isRunning {
            return .started(
                id: primaryID,
                aliasIDs: aliases,
                name: tracked?.name,
                task: tracked?.task ?? summary,
                transcriptPath: transcriptPath,
                timestamp: timestamp
            )
        }
        return .finished(
            id: primaryID,
            aliasIDs: aliases,
            name: tracked?.name,
            task: tracked?.task ?? summary,
            isError: isError,
            transcriptPath: transcriptPath,
            timestamp: timestamp
        )
    }

    private func extractProgressActivity(from data: [String: Any]) -> String? {
        guard let msg = data["message"] as? [String: Any],
              let inner = msg["message"] as? [String: Any],
              let blocks = inner["content"] as? [[String: Any]]
        else { return nil }

        let summary = ClaudeLogAdapter.inspectAssistantToolUses(in: blocks)
        return summary.latestToolActivity
    }
}
