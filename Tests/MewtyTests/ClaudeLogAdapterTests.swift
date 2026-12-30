import Foundation
import Testing
@testable import MewtyCore

@Suite("Claude Log Adapter")
struct ClaudeLogAdapterTests {
    @Test("Two results in one message belong to two subagents")
    func twoResultsInOneMessage() {
        let parser = ClaudeLogAdapter().makeSessionParser(mainTranscriptPath: "/tmp/proj/s1.jsonl")
        let spawnTwo = """
        {"type":"assistant","timestamp":"2026-12-29T00:00:01Z","message":{"role":"assistant","stop_reason":"tool_use","content":[{"type":"tool_use","id":"call_1","name":"Agent","input":{"subagent_type":"A","description":"First"}},{"type":"tool_use","id":"call_2","name":"Agent","input":{"subagent_type":"B","description":"Second"}}]}}
        """
        _ = parser.parseMainTranscriptLine(spawnTwo)

        let twoResults = """
        {"type":"user","timestamp":"2026-12-29T00:00:05Z","toolUseResult":{"agentId":"shared-wrong-id","status":"completed"},"message":{"role":"user","content":[{"type":"tool_result","tool_use_id":"call_1","content":"ok1"},{"type":"tool_result","tool_use_id":"call_2","content":"ok2"}]}}
        """
        let resultEvents = parser.parseMainTranscriptLine(twoResults)
        let finishedIDs = resultEvents.compactMap { event -> String? in
            if case let .subagentUpsert(u) = event, case .finished = u.change { return u.id }
            return nil
        }
        #expect(finishedIDs == ["call_1", "call_2"])
        #expect(!finishedIDs.contains("shared-wrong-id"))
    }

    @Test("A subagent asking a question waits for input")
    func subagentAsksQuestion() {
        let parser = ClaudeLogAdapter().makeSessionParser(mainTranscriptPath: "/tmp/proj/s1.jsonl")
        let progressAsk = """
        {"type":"progress","timestamp":"2026-12-29T00:00:06Z","data":{"type":"agent_progress","agentId":"sub-ask","message":{"message":{"content":[{"type":"tool_use","id":"t1","name":"AskUserQuestion","input":{}}]}}}}
        """
        let progressEvents = parser.parseMainTranscriptLine(progressAsk)
        let askUpdate = progressEvents.compactMap { if case let .subagentUpsert(u) = $0 { return u }; return nil }.first
        #expect(askUpdate?.change == .waitingInput)
    }

    @Test("A turn cut off by the token limit is over")
    func turnCutOff() {
        let parser = ClaudeLogAdapter().makeSessionParser(mainTranscriptPath: "/tmp/proj/s1.jsonl")
        let maxTokensTurn = #"{"type":"assistant","timestamp":"2026-12-29T00:00:07Z","message":{"role":"assistant","stop_reason":"max_tokens","content":[{"type":"text","text":"truncated"}]}}"#
        #expect(parser.parseMainTranscriptLine(maxTokensTurn).contains(.sessionStatus(.idle)))
    }

    @Test("A subagent ending on an API error finishes with an error")
    func subagentAPIErrorFinishesWithError() throws {
        let adapter = ClaudeLogAdapter()
        let path = "/tmp/proj/subagents/agent-sub1.jsonl"
        let errorLine = #"{"type":"assistant","timestamp":"2026-12-30T00:00:01Z","isApiErrorMessage":true,"message":{"role":"assistant","stop_reason":"stop_sequence","content":[{"type":"text","text":"API Error"}]}}"#
        let normalLine = #"{"type":"assistant","timestamp":"2026-12-30T00:00:02Z","message":{"role":"assistant","stop_reason":"stop_sequence","content":[{"type":"text","text":"Done"}]}}"#

        let errorUpdate = try #require(adapter.parseSubagentTranscriptLine(
            errorLine, subagentID: "sub1", transcriptPath: path
        ).compactMap { if case let .subagentUpsert(update) = $0 { return update }; return nil }.first)
        #expect(errorUpdate.change == .finished(isError: true))

        let normalUpdate = try #require(adapter.parseSubagentTranscriptLine(
            normalLine, subagentID: "sub1", transcriptPath: path
        ).compactMap { if case let .subagentUpsert(update) = $0 { return update }; return nil }.first)
        #expect(normalUpdate.change == .finished(isError: false))
    }

    @Test("A prompt is found behind a system reminder")
    func promptBehindReminder() throws {
        let multiBlockClaude = """
        {"type":"user","uuid":"u-rem-1","timestamp":"2026-12-29T00:00:09Z","message":{"role":"user","content":[{"type":"text","text":"<system-reminder>Internal hint</system-reminder>"},{"type":"text","text":"Fix the sidebar layout bug"}]}}
        """
        let extracted = try #require(prompts(in: multiBlockClaude, of: .claude).first)
        #expect(extracted.text == "Fix the sidebar layout bug")
    }
}
