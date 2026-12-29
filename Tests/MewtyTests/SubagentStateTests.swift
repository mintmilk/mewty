import Foundation
import Testing
@testable import MewtyCore

@Suite("Subagent State")
struct SubagentStateTests {
    private static let all: [SubagentState] = [.running, .waitingInput, .done, .failed(seen: false), .failed(seen: true)]

    @Test("Each kind of log record moves a subagent to the right state from any other")
    func transitions() {
        func after(_ change: SubagentChange) -> [SubagentState] {
            Self.all.map { $0.applying(change) }
        }
        #expect(after(.started) == Array(repeating: .running, count: 5))
        #expect(after(.waitingInput) == Array(repeating: .waitingInput, count: 5))
        #expect(after(.progressed) == [.running, .running, .done, .failed(seen: false), .failed(seen: true)])
        #expect(after(.unfinished) == [.running, .waitingInput, .running, .running, .running])
        #expect(after(.finished(isError: false)) == [.done, .done, .done, .failed(seen: false), .failed(seen: true)])
        #expect(after(.finished(isError: true)) == [
            .failed(seen: false), .failed(seen: false), .failed(seen: false), .failed(seen: false), .failed(seen: true),
        ])
    }

    @Test("Only waiting and unseen failures ask for attention")
    func attention() {
        #expect(Self.all.map(\.needsAttention) == [false, true, false, true, false])
        #expect(Self.all.map(\.isFinished) == [false, false, true, true, true])
    }

    @Test("Merging two records of one subagent follows the later one and keeps an unseen failure")
    func merging() {
        for earlier in Self.all {
            #expect(SubagentState.merging(later: .running, earlier: earlier) == .running)
            #expect(SubagentState.merging(later: .waitingInput, earlier: earlier) == .waitingInput)
        }
        #expect(SubagentState.merging(later: .done, earlier: .running) == .done)
        #expect(SubagentState.merging(later: .done, earlier: .failed(seen: false)) == .failed(seen: false))
        #expect(SubagentState.merging(later: .failed(seen: true), earlier: .failed(seen: false)) == .failed(seen: false))
        #expect(SubagentState.merging(later: .failed(seen: true), earlier: .failed(seen: true)) == .failed(seen: true))
        #expect(SubagentState.merging(later: .failed(seen: true), earlier: .done) == .failed(seen: true))
    }

    @Test("A Codex subagent runs again once it accepts more input, and ends when waited for or closed")
    @MainActor
    func codexFollowUpInput() {
        let parser = CodexLogAdapter().makeSessionParser(mainTranscriptPath: "/logs/codex.jsonl")
        let tracker = SubagentTracker(autoCollapseDelaySeconds: 0)
        var calls = 0
        func call(_ name: String, _ arguments: String, output: String) -> [SubagentState] {
            calls += 1
            let id = "c\(calls)"
            func quoted(_ json: String) -> String { json.replacingOccurrences(of: "\"", with: "\\\"") }
            func record(_ second: Int, _ payload: String) -> String {
                let time = String(format: "2026-12-29T01:%02d:%02dZ", calls, second)
                return "{\"type\":\"response_item\",\"timestamp\":\"\(time)\",\"payload\":{\"call_id\":\"\(id)\",\(payload)}}"
            }
            for line in [
                record(0, "\"type\":\"function_call\",\"name\":\"\(name)\",\"arguments\":\"\(quoted(arguments))\""),
                record(1, "\"type\":\"function_call_output\",\"output\":\"\(quoted(output))\""),
            ] {
                tracker.apply(
                    AgentLogBatch(parser.parseMainTranscriptLine(line), origin: .liveLog).subagentEvents,
                    origin: .liveLog
                )
            }
            return tracker.nodes.map(\.state)
        }

        #expect(call("spawn_agent", #"{"message":"look"}"#, output: #"{"agent_id":"t1"}"#) == [.running])
        #expect(call("wait_agent", #"{"targets":["t1"]}"#, output: #"{"status":{},"timed_out":true}"#) == [.running])
        #expect(call("wait_agent", #"{"targets":["t1"]}"#, output: #"{"status":{"t1":{"completed":"ok"}},"timed_out":false}"#) == [.done])

        #expect(call("send_input", #"{"target":"t1","message":"more"}"#, output: "agent with id t1 is closed") == [.done])
        #expect(call("send_input", #"{"target":"t1","message":"more"}"#, output: #"{"submission_id":"s1"}"#) == [.running])
        #expect(tracker.nodes.first?.activity == "more")
        #expect(call("wait_agent", #"{"targets":["t1"]}"#, output: #"{"status":{"t1":{"completed":"ok"}},"timed_out":false}"#) == [.done])

        // Older versions named the argument `id`.
        #expect(call("send_input", #"{"id":"t1","message":"more"}"#, output: #"{"submission_id":"s2"}"#) == [.running])
        #expect(call("close_agent", #"{"target":"t1"}"#, output: #"{"previous_status":"running"}"#) == [.done])
        #expect(tracker.nodes.map(\.id) == ["t1"])
    }

    @Test("Pi records map to state changes, details-only updates leave the state alone, and other records are ignored")
    func piRecords() {
        let parser = PiLogAdapter().makeSessionParser(mainTranscriptPath: "/logs/pi.jsonl")
        func update(_ type: String, _ fields: String = "") -> SubagentUpdate? {
            let line = "{\"type\":\"custom\",\"customType\":\"\(type)\",\"data\":{\"id\":\"s1\"\(fields)}}"
            return parser.parseMainTranscriptLine(line).compactMap { event in
                if case let .subagentUpsert(update) = event { update } else { nil }
            }.first
        }
        #expect(update("subagent_start")?.change == .started)
        #expect(update("subagent_start", ",\"state\":\"waiting\"")?.change == .waitingInput)
        #expect(update("subagent_update", ",\"state\":\"running\"")?.change == .started)
        #expect(update("subagent_update", ",\"state\":\"failed\"")?.change == .finished(isError: true))
        #expect(update("subagent_update", ",\"isError\":true")?.change == .finished(isError: true))
        #expect(update("subagent_update", ",\"state\":\"failed\",\"isError\":false")?.change == .finished(isError: false))
        #expect(update("subagent_stop")?.change == .finished(isError: false))
        #expect(update("subagent_stop", ",\"state\":\"aborted\"")?.change == .finished(isError: true))

        let detailsOnly = update("subagent_update", ",\"activity\":\"Reading\"")
        #expect(detailsOnly?.activity == "Reading")
        #expect(detailsOnly?.change == nil)
        #expect(update("something_else") == nil)
    }
}
