import Foundation
import Testing
@testable import MewtyCore

@Suite("Agy Log Adapter")
@MainActor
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

    /// A response that calls tools. The log stores every argument as JSON text.
    private func respond(_ calls: (tool: String, arguments: [String: String])...) -> [SubagentUpdate] {
        updates(line([
            "type": "PLANNER_RESPONSE",
            "status": "DONE",
            "tool_calls": calls.map { ["name": $0.tool, "args": $0.arguments] },
        ]))
    }

    private func invoke(_ role: String) -> (tool: String, arguments: [String: String]) {
        ("invoke_subagent", ["Role": "\"\(role)\"", "TypeName": "\"self\"", "Prompt": "\"Do \(role)\""])
    }

    private func swarm(_ action: String, _ name: String) -> (tool: String, arguments: [String: String]) {
        ("swarm", ["action": "\"\(action)\"", "name": "\"\(name)\"", "brief": "\"Do \(name)\""])
    }

    private func toolResult(_ body: String) -> [SubagentUpdate] {
        updates(line([
            "type": "GENERIC",
            "status": "DONE",
            "content": "Created At: 2026-12-30T10:00:00Z\nCompleted At: 2026-12-30T10:00:01Z\n\(body)",
        ]))
    }

    private func created(_ ids: String...) -> String {
        let objects = ids.map {
            "{\n  \"conversationId\": \"\($0)\",\n  \"logAbsoluteUri\": \"file:///h/\($0)\",\n  \"workspaceUris\": [\n    \"file:///w\"\n  ]\n}"
        }
        return "Created the following subagent\(ids.count > 1 ? "s" : ""):\n\(objects.joined(separator: "\n"))\nThey will send you a message."
    }

    private func line(_ record: [String: Any]) -> String {
        String(decoding: try! JSONSerialization.data(withJSONObject: record), as: UTF8.self)
    }

    // MARK: - Creating Subagents

    @Test("Subagents created side by side get the IDs in the order they were asked for")
    func parallelInvocations() {
        let asked = respond(invoke("Reader"), invoke("Writer"), invoke("Reader"))
        #expect(asked.map(\.name) == ["Reader", "Writer", "Reader"])

        let bound = ["a", "b", "c"].flatMap { toolResult(created($0)) }
        #expect(bound.map(\.id) == ["a", "b", "c"])
        #expect(bound.map(\.aliasIDs) == asked.map { [$0.id] })
        #expect(bound.map(\.name) == ["Reader", "Writer", "Reader"])
        #expect(bound.map(\.task) == ["Do Reader", "Do Writer", "Do Reader"])
    }

    @Test("A subagent that was never created ends with the next response and leaves its place to nobody")
    func failedInvocation() {
        let failed = respond(invoke("First"))
        #expect(toolResult("Error: too many subagents").isEmpty)

        let next = respond(invoke("Second"))
        #expect(next.map(\.id).first == failed.first?.id)
        #expect(next.map(\.change) == [.finished(isError: false), .started])

        let bound = toolResult(created("b"))
        #expect(bound.first?.aliasIDs == next.last.map { [$0.id] })
        #expect(bound.map(\.name) == ["Second"])
        #expect(respond(("read_file", [:])).isEmpty)
    }

    @Test("Text about created subagents in the output of other tools creates none")
    func createdMarkerInToolOutput() {
        // Nobody asked for one.
        #expect(toolResult(created("x")).isEmpty)

        let asked = respond(("read_file", [:]), invoke("Reader"))
        #expect(toolResult("12: \(created("x"))").isEmpty)
        #expect(toolResult(created("a")).map(\.aliasIDs) == asked.map { [$0.id] })
        #expect(toolResult(created("x")).isEmpty)
    }

    @Test("One call can create several subagents, more than its shortened arguments show")
    func severalSubagentsInOneCall() {
        let arguments = #"[{"Role":"One","Prompt":"Do {1}"},{"Role":"Two","Prompt":"Do 2"},{"Role":"Three","Pro"# + "\n<truncated 900 bytes>"
        let asked = respond(("invoke_subagent", ["Subagents": arguments]), invoke("Other"))
        #expect(asked.map(\.name) == ["One", "Two", "Other"])
        #expect(asked.map(\.task) == ["Do {1}", "Do 2", "Do Other"])

        let bound = toolResult(created("a", "b", "c"))
        #expect(bound.map(\.id) == ["a", "b", "c"])
        #expect(bound.map(\.aliasIDs) == [[asked[0].id], [asked[1].id], []])
        #expect(bound.map(\.name) == ["One", "Two", "Subagent"])
        #expect(toolResult(created("d")).map(\.name) == ["Other"])
    }

    @Test("A swarm worker is known by its conversation once the swarm tells it")
    func swarmWorkerGetsItsID() {
        func added(_ name: String, _ id: String) -> [SubagentUpdate] {
            toolResult(#"{"conversation_id":"\#(id)","model":"m","name":"\#(name)","status":"added"}"#)
        }

        let asked = respond(swarm("add", "audit"), swarm("add", "tests"), invoke("Reader"))
        #expect(asked.map(\.id).prefix(2) == ["audit", "tests"])
        let bound = added("tests", "t") + added("audit", "a")
        #expect(bound.map(\.id) == ["t", "a"])
        #expect(bound.map(\.aliasIDs) == [["tests"], ["audit"]])
        #expect(bound.first?.transcriptPath?.hasSuffix("/brain/t/.system_generated/logs/transcript.jsonl") == true)
        #expect(added("stranger", "s").isEmpty)
        // Swarm workers do not take the place of a subagent.
        #expect(toolResult(created("r")).map(\.name) == ["Reader"])
        #expect(report(from: "a") == ["a"])

        let tracker = SubagentTracker()
        func apply(_ updates: [SubagentUpdate]) {
            tracker.apply(updates.map(SubagentEvent.updated), origin: .liveLog)
        }
        apply(asked + bound)
        apply(respond(swarm("kill", "audit")))
        #expect(tracker.nodes.first { $0.id == "a" }?.isFinished == true)
        // Another worker of the same name is not the one that is gone.
        apply(respond(swarm("add", "audit")))
        apply(added("audit", "a2"))
        #expect(tracker.nodes.first { $0.id == "a" }?.isFinished == true)
        #expect(tracker.nodes.first { $0.id == "a2" }?.isFinished == false)
        #expect(tracker.nodes.filter { $0.name == "audit" }.count == 2)
        apply(respond(swarm("kill", "audit")))
        #expect(tracker.nodes.first { $0.id == "a2" }?.isFinished == true)
    }

    // MARK: - Messages

    @Test("Reports of a subagent still count after very many others")
    func subagentsAreRemembered() {
        for index in 0 ..< 2000 {
            sendMessage(to: "sub-\(index)")
        }
        #expect(report(from: "sub-0") == ["sub-0"])
        #expect(report(from: "sub-1999") == ["sub-1999"])
        #expect(report(from: "stranger").isEmpty)
    }

    @Test("A subagent that says it needs no help is still working")
    func negatedRequestForHelp() {
        sendMessage(to: "sub-msg-1")
        let message = #"{"type":"USER_INPUT","content":"[Message] sender=sub-msg-1 content=Unblocked and proceeding, no clarification needed, work is still unfinished"}"#
        #expect(updates(message).first?.change == .progressed)
    }
}
