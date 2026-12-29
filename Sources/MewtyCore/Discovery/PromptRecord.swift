import Foundation

/// The part of finding user prompts in a log that is the same for every agent.
enum PromptRecord {
    private static let ignoredBlockTypes: Set<String> = [
        "tool_result",
        "tool_use",
        "image",
        "thinking",
        "redacted_thinking",
    ]

    /// Joins the text of a message, leaving out blocks that hold something else or only `noise`.
    static func text(in content: Any?, ignoring isNoise: (String) -> Bool = { _ in false }) -> String? {
        if let text = content as? String {
            return text
        }
        guard let blocks = content as? [[String: Any]] else { return nil }
        let parts = blocks.compactMap { block -> String? in
            if let type = (block["type"] as? String)?.lowercased(), ignoredBlockTypes.contains(type) {
                return nil
            }
            guard let text = block["text"] as? String, !text.isEmpty, !isNoise(text) else { return nil }
            return text
        }
        return parts.isEmpty ? nil : parts.joined(separator: "\n")
    }

    /// Makes an entry from what a record says, or `nil` if it has no text.
    ///
    /// - Parameter ids: Values that may identify the prompt, best first. Without any, the ID is
    ///   derived from the prompt, so that reading it again gives the same one.
    static func entry(_ agentKind: AgentKind, text: String, ids: [Any?], timestamp: Date?) -> PromptHistoryEntry? {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return nil }
        return PromptHistoryEntry(
            id: ids.lazy.compactMap(AdapterJSON.string).first
                ?? derivedID(agentKind: agentKind, text: text, timestamp: timestamp),
            text: text,
            timestamp: timestamp ?? Date(),
            source: .transcript,
            anchorRow: nil,
            agentKind: agentKind
        )
    }

    private static func derivedID(agentKind: AgentKind, text: String, timestamp: Date?) -> String {
        var parts = [agentKind.rawValue, text]
        if let timestamp {
            parts.append(String(Int64((timestamp.timeIntervalSince1970 * 1000.0).rounded())))
        }
        return "prompt-\(agentKind.rawValue)-\(StringSanitizers.fnv1a64Hex(parts))"
    }
}
