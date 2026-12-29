import Foundation
import Testing
@testable import MewtyCore

@Suite("Agy Log Adapter")
struct AgyLogAdapterTests {
    private let parser = AgyLogAdapter().makeSessionParser(
        mainTranscriptPath: "/Users/dev/.gemini/antigravity-cli/brain/p/.system_generated/logs/transcript.jsonl"
    )

    private func updates(_ line: String) -> [SubagentUpdate] {
        parser.parseMainTranscriptLine(line).compactMap { event in
            if case let .subagentUpsert(update) = event { update } else { nil }
        }
    }

    private func sendMessage(to id: String) {
        _ = updates(#"{"type":"PLANNER_RESPONSE","status":"DONE","tool_calls":[{"name":"send_message","args":{"Recipient":"\"\#(id)\"","Message":"\"go\""}}]}"#)
    }

    private func report(from id: String) -> [String] {
        updates(#"{"type":"USER_INPUT","content":"[Message] sender=\#(id) content=Halfway there"}"#).map(\.id)
    }

    @Test("Reports of recent subagents still count after very many others")
    func recentSubagentsAreRemembered() {
        for index in 0 ..< 512 {
            sendMessage(to: "sub-\(index)")
        }
        sendMessage(to: "sub-0")
        _ = updates(#"{"type":"GENERIC","content":"Created the following subagent:\n{\"conversationId\":\"sub-new\",\"role\":\"Worker\"}"}"#)

        #expect(report(from: "sub-new") == ["sub-new"])
        #expect(report(from: "sub-511") == ["sub-511"])
        // Heard of first, but talked to just now.
        #expect(report(from: "sub-0") == ["sub-0"])
    }

    @Test("A subagent that says it needs no help is still working")
    func negatedRequestForHelp() {
        _ = updates(#"{"type":"GENERIC","content":"Created the following subagent:\n{\"conversationId\":\"sub-msg-1\",\"role\":\"Worker\"}"}"#)
        let message = #"{"type":"USER_INPUT","content":"[Message] sender=sub-msg-1 content=Unblocked and proceeding, no clarification needed, work is still unfinished"}"#
        #expect(updates(message).first?.change == .progressed)
    }

    @Test("Subagents nobody talked to for long are forgotten")
    func numberOfRememberedSubagentsIsLimited() {
        for index in 0 ..< 600 {
            sendMessage(to: "sub-\(index)")
        }
        #expect(report(from: "sub-0").isEmpty)
        #expect(report(from: "sub-599") == ["sub-599"])
    }
}
