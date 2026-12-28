import Darwin
import Dispatch
import Foundation

/// Pure JSONL prompt extractor supporting Claude Code, Pi, Codex, and Agy session transcripts,
/// paired with a zero-polling `kqueue` (`EVFILT_VNODE`) incremental file tailer.
public enum PromptTranscriptReader {
    private static let ignoredClaudePrefixes: [String] = [
        "<local-command-caveat>",
        "<command-name>",
        "<local-command-stdout>",
        "<system-reminder>",
        "<task-notification>",
    ]

    /// Extracts a real human user prompt from a single JSONL line, or returns `nil` for
    /// assistant messages, tool results, metadata, or internal system wrappers.
    public static func extractPrompt(
        fromJSONLLine line: String,
        agentKind: AgentKind
    ) -> PromptHistoryEntry? {
        let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              let data = trimmed.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else {
            return nil
        }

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

    /// Best-effort discovery of the latest session transcript `.jsonl` for a given agent and CWD
    /// when hooks are not installed or `transcript_path` has not been delivered yet.
    public static func discoverLatestTranscript(
        agentKind: AgentKind,
        workingDirectory: String,
        claudeConfigDir: String? = nil,
        homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser,
        maxAgeSeconds: TimeInterval = 60 * 60 * 24 * 7
    ) -> URL? {
        let fm = FileManager.default
        let searchDir: URL?

        switch agentKind {
        case .claude:
            let encoded = encodeClaudeProjectDir(workingDirectory)
            let trimmedClaudeDir = claudeConfigDir?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            if !trimmedClaudeDir.isEmpty {
                let expanded = (trimmedClaudeDir as NSString).expandingTildeInPath
                searchDir = URL(fileURLWithPath: expanded, isDirectory: true)
                    .appendingPathComponent("projects/\(encoded)", isDirectory: true)
            } else {
                searchDir = homeDirectory.appendingPathComponent(".claude/projects/\(encoded)", isDirectory: true)
            }
        case .pi:
            let encoded = encodePiProjectDir(workingDirectory)
            searchDir = homeDirectory.appendingPathComponent(".pi/agent/sessions/\(encoded)", isDirectory: true)
        case .codex, .agy, .shell:
            searchDir = nil
        }

        guard let dir = searchDir,
              let entries = try? fm.contentsOfDirectory(
                  at: dir,
                  includingPropertiesForKeys: [.contentModificationDateKey, .isRegularFileKey],
                  options: [.skipsHiddenFiles]
              )
        else {
            return nil
        }

        let cutoff = Date().addingTimeInterval(-maxAgeSeconds)
        var newest: (url: URL, date: Date)?

        for url in entries where url.pathExtension == "jsonl" {
            let name = url.lastPathComponent
            if name.hasPrefix("agent-") { continue } // skip Claude subagent files
            guard let values = try? url.resourceValues(forKeys: [.contentModificationDateKey, .isRegularFileKey]),
                  values.isRegularFile == true,
                  let modified = values.contentModificationDate,
                  modified >= cutoff
            else { continue }

            if newest == nil || modified > newest!.date {
                newest = (url, modified)
            }
        }

        return newest?.url
    }

    public static func encodeClaudeProjectDir(_ workingDirectory: String) -> String {
        var cleaned = workingDirectory
        while cleaned.count > 1 && cleaned.hasSuffix("/") {
            cleaned.removeLast()
        }
        // Claude Code replaces `/`, `_`, `.`, and spaces with `-`.
        return cleaned.map { ch -> Character in
            (ch.isASCII && (ch.isLetter || ch.isNumber || ch == "-")) ? ch : "-"
        }.reduce(into: "") { $0.append($1) }
    }

    public static func encodePiProjectDir(_ workingDirectory: String) -> String {
        var cleaned = workingDirectory
        while cleaned.count > 1 && cleaned.hasSuffix("/") {
            cleaned.removeLast()
        }
        if cleaned.hasPrefix("/") {
            cleaned.removeFirst()
        }
        let dashed = cleaned.replacingOccurrences(of: "/", with: "-")
        return "--\(dashed)--"
    }

    // MARK: - Per-Agent Parsers

    private static func extractClaudePrompt(from obj: [String: Any]) -> PromptHistoryEntry? {
        guard (obj["type"] as? String) == "user" else { return nil }
        if (obj["isSidechain"] as? Bool) == true { return nil }
        if (obj["isMeta"] as? Bool) == true { return nil }
        guard let message = obj["message"] as? [String: Any],
              (message["role"] as? String) == "user"
        else { return nil }

        guard let rawText = extractTextContent(from: message["content"]) else { return nil }
        let cleaned = rawText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty else { return nil }

        for prefix in ignoredClaudePrefixes where cleaned.hasPrefix(prefix) {
            return nil
        }

        let id = (obj["uuid"] as? String)
            ?? (obj["promptId"] as? String)
            ?? UUID().uuidString
        let timestamp = parseTimestamp(obj["timestamp"]) ?? Date()

        return PromptHistoryEntry(
            id: id,
            text: cleaned,
            timestamp: timestamp,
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

        let id = (obj["id"] as? String) ?? UUID().uuidString
        let timestamp = parseTimestamp(obj["timestamp"]) ?? parseTimestamp(message["timestamp"]) ?? Date()

        return PromptHistoryEntry(
            id: id,
            text: cleaned,
            timestamp: timestamp,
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
           let text = payload["message"] as? String {
            let cleaned = text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !cleaned.isEmpty else { return nil }
            return PromptHistoryEntry(
                id: (obj["id"] as? String) ?? UUID().uuidString,
                text: cleaned,
                timestamp: parseTimestamp(obj["timestamp"]) ?? Date(),
                source: .transcript,
                anchorRow: nil,
                agentKind: .codex
            )
        }

        if type == "response_item",
           let payload = obj["payload"] as? [String: Any],
           (payload["role"] as? String) == "user",
           let rawText = extractTextContent(from: payload["content"]) {
            let cleaned = rawText.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !cleaned.isEmpty else { return nil }
            return PromptHistoryEntry(
                id: (payload["id"] as? String) ?? (obj["id"] as? String) ?? UUID().uuidString,
                text: cleaned,
                timestamp: parseTimestamp(obj["timestamp"]) ?? Date(),
                source: .transcript,
                anchorRow: nil,
                agentKind: .codex
            )
        }

        return nil
    }

    private static func extractAgyPrompt(from obj: [String: Any]) -> PromptHistoryEntry? {
        guard let role = (obj["role"] as? String) ?? ((obj["message"] as? [String: Any])?["role"] as? String),
              role.lowercased() == "user"
        else { return nil }

        let rawContent = obj["content"] ?? (obj["message"] as? [String: Any])?["content"] ?? obj["text"]
        guard let extracted = extractTextContent(from: rawContent) else { return nil }
        let cleaned = stripTagWrapper(extracted, tag: "USER_REQUEST")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty else { return nil }

        return PromptHistoryEntry(
            id: (obj["id"] as? String) ?? (obj["uuid"] as? String) ?? UUID().uuidString,
            text: cleaned,
            timestamp: parseTimestamp(obj["timestamp"]) ?? Date(),
            source: .transcript,
            anchorRow: nil,
            agentKind: .agy
        )
    }

    private static func extractTextContent(from raw: Any?) -> String? {
        if let str = raw as? String {
            return str
        }
        if let blocks = raw as? [[String: Any]] {
            var parts: [String] = []
            for block in blocks {
                let blockType = (block["type"] as? String)?.lowercased()
                // Ignore tool_result blocks so tool outputs never pollute user prompt history.
                if blockType == "tool_result" || blockType == "tool_use" || blockType == "image" {
                    continue
                }
                if let text = block["text"] as? String, !text.isEmpty {
                    parts.append(text)
                }
            }
            return parts.isEmpty ? nil : parts.joined(separator: "\n")
        }
        return nil
    }

    private static func stripTagWrapper(_ text: String, tag: String) -> String {
        let open = "<\(tag)>"
        let close = "</\(tag)>"
        guard let startRange = text.range(of: open),
              let endRange = text.range(of: close, range: startRange.upperBound ..< text.endIndex)
        else {
            return text
        }
        return String(text[startRange.upperBound ..< endRange.lowerBound])
    }

    private static func parseTimestamp(_ raw: Any?) -> Date? {
        if let str = raw as? String {
            let formatter = ISO8601DateFormatter()
            formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            if let date = formatter.date(from: str) { return date }
            formatter.formatOptions = [.withInternetDateTime]
            return formatter.date(from: str)
        }
        if let ms = raw as? Int64, ms > 1_000_000_000_000 {
            return Date(timeIntervalSince1970: Double(ms) / 1000.0)
        }
        if let secs = raw as? Double, secs > 1_000_000_000 {
            return secs > 1_000_000_000_000
                ? Date(timeIntervalSince1970: secs / 1000.0)
                : Date(timeIntervalSince1970: secs)
        }
        return nil
    }
}

/// Zero-polling incremental JSONL watcher using `DispatchSourceFileSystemObject` (`kqueue EVFILT_VNODE`).
/// Maintains only a `UInt64` byte offset and partial-line buffer; releases fd immediately on stop.
@MainActor
public final class TranscriptPromptWatcher {
    public private(set) var watchedPath: String?

    private let ioQueue = DispatchQueue(label: "dev.wisp.transcript.watcher", qos: .utility)
    private var transport: WatcherTransport?

    public init() {}

    deinit {
        transport?.stop()
    }

    public func watch(
        path: String,
        agentKind: AgentKind,
        onPrompts: @escaping @MainActor ([PromptHistoryEntry]) -> Void
    ) {
        if watchedPath == path, transport != nil {
            return
        }
        stop()
        watchedPath = path

        let transport = WatcherTransport(
            path: path,
            agentKind: agentKind,
            ioQueue: ioQueue
        ) { entries in
            Task { @MainActor in
                onPrompts(entries)
            }
        }
        self.transport = transport
        transport.start()
    }

    public func stop() {
        watchedPath = nil
        transport?.stop()
        transport = nil
    }
}

private final class WatcherTransport: @unchecked Sendable {
    private static let initialTailMaxBytes: UInt64 = 2 * 1024 * 1024

    private let path: String
    private let agentKind: AgentKind
    private let ioQueue: DispatchQueue
    private let onEntries: @Sendable ([PromptHistoryEntry]) -> Void

    private var source: (any DispatchSourceFileSystemObject)?
    private var offset: UInt64 = 0
    private var partialLineBuffer = Data()
    private var stopped = false

    init(
        path: String,
        agentKind: AgentKind,
        ioQueue: DispatchQueue,
        onEntries: @escaping @Sendable ([PromptHistoryEntry]) -> Void
    ) {
        self.path = path
        self.agentKind = agentKind
        self.ioQueue = ioQueue
        self.onEntries = onEntries
    }

    func start() {
        ioQueue.async { [weak self] in
            self?.attachAndReadInitial()
        }
    }

    func stop() {
        ioQueue.sync {
            guard !self.stopped else { return }
            self.stopped = true
            if let src = self.source {
                self.source = nil
                src.cancel()
            }
        }
    }

    private func attachAndReadInitial() {
        guard !stopped else { return }
        let fd = Darwin.open(path, O_EVTONLY)
        guard fd >= 0 else { return }

        // Read existing prompts bounded to the tail window so huge historical transcripts stay fast.
        readIncremental(initial: true)

        let vnodeSource = DispatchSource.makeFileSystemObjectSource(
            fileDescriptor: fd,
            eventMask: [.extend, .write, .delete, .rename],
            queue: ioQueue
        )
        vnodeSource.setEventHandler { [weak self, weak vnodeSource] in
            guard let self, !self.stopped else { return }
            let flags = vnodeSource?.data ?? []
            self.readIncremental(initial: false)
            if flags.contains(.delete) || flags.contains(.rename) {
                self.reattachAfterRotation()
            }
        }
        vnodeSource.setCancelHandler {
            Darwin.close(fd)
        }
        source = vnodeSource
        vnodeSource.resume()
    }

    private func reattachAfterRotation() {
        if let src = source {
            source = nil
            src.cancel()
        }
        offset = 0
        partialLineBuffer.removeAll(keepingCapacity: false)
        ioQueue.asyncAfter(deadline: .now() + .milliseconds(150)) { [weak self] in
            self?.attachAndReadInitial()
        }
    }

    private func readIncremental(initial: Bool) {
        guard !stopped else { return }
        guard let handle = FileHandle(forReadingAtPath: path) else { return }
        defer { try? handle.close() }

        let fileSize = (try? handle.seekToEnd()) ?? 0
        if fileSize < offset {
            // File was truncated/rewritten.
            offset = 0
            partialLineBuffer.removeAll(keepingCapacity: false)
        }

        if initial && fileSize > Self.initialTailMaxBytes {
            offset = fileSize - Self.initialTailMaxBytes
        }

        guard fileSize > offset else { return }
        do {
            try handle.seek(toOffset: offset)
            guard let chunk = try handle.readToEnd(), !chunk.isEmpty else { return }
            offset += UInt64(chunk.count)

            var combined = partialLineBuffer
            if initial && offset > UInt64(chunk.count) {
                // Skip partial first line when seeking into the middle of a large file.
                if let firstNL = chunk.firstIndex(of: 0x0A) {
                    combined.append(chunk[chunk.index(after: firstNL)...])
                } else {
                    return
                }
            } else {
                combined.append(chunk)
            }

            var entries: [PromptHistoryEntry] = []
            let newline: UInt8 = 0x0A
            var start = combined.startIndex
            while let nlIndex = combined[start...].firstIndex(of: newline) {
                let lineData = combined[start ..< nlIndex]
                start = combined.index(after: nlIndex)
                if !lineData.isEmpty,
                   let lineStr = String(data: Data(lineData), encoding: .utf8),
                   let entry = PromptTranscriptReader.extractPrompt(fromJSONLLine: lineStr, agentKind: agentKind) {
                    entries.append(entry)
                }
            }
            partialLineBuffer = start < combined.endIndex ? Data(combined[start...]) : Data()

            if !entries.isEmpty {
                onEntries(entries)
            }
        } catch {
            return
        }
    }
}
