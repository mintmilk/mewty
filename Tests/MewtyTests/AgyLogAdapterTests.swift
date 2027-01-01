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

    // MARK: - Background Tasks, Stop Hooks & Option B Background Waiting

    @Test("Agy background task lifecycle tracks start, list, status, kill, still-running timeout, finish, restart, and Stop hooks")
    func backgroundTaskLifecycleAndStopHook() {
        let localParser = AgyLogAdapter().makeSessionParser(
            mainTranscriptPath: "/Users/dev/.gemini/antigravity-cli/brain/conv-1/.system_generated/logs/transcript.jsonl"
        )

        func parse(_ record: [String: Any]) -> [LogStreamEvent] {
            localParser.parseMainTranscriptLine(line(record))
        }

        // Reading source code that mentions the background task marker must NOT create a phantom task.
        let fileRead = parse([
            "type": "GENERIC",
            "status": "DONE",
            "content": "Created At: 2026-12-30T10:00:00Z\nCompleted At: 2026-12-30T10:00:01Z\nShowing lines 1-20\nTool is running as a background task with task id: fake/task-1",
        ])
        #expect(fileRead.isEmpty)

        // Real background task launch.
        let started = parse([
            "type": "GENERIC",
            "status": "RUNNING",
            "content": "Created At: 2026-12-30T10:00:00Z\nTool is running as a background task with task id: conv-1/task-100\nTask Description: wait_job.py --max-pending 15m 6421026\nTask logs are available at: file:///tmp/task-100.log",
        ])
        #expect(started.contains {
            if case let .backgroundTaskUpsert(u) = $0 {
                return u.id == "conv-1/task-100" && u.summary == "wait_job.py --max-pending 15m 6421026" && !u.isFinished
            }
            return false
        })

        // Intermediate "still running after 900s" notification keeps task running and wakes main turn.
        let stillRunning = parse([
            "type": "SYSTEM_MESSAGE",
            "status": "DONE",
            "content": "[Message] timestamp=2026-12-30T10:15:00Z sender=conv-1/task-100 priority=MESSAGE_PRIORITY_HIGH content=Background command is still running after 900s: wait_job.py",
        ])
        #expect(stillRunning.contains(.sessionStatus(.running)))
        #expect(!stillRunning.contains { if case .backgroundTaskUpsert = $0 { return true }; return false })

        // Completion message finishes task and wakes main turn.
        let finished = parse([
            "type": "SYSTEM_MESSAGE",
            "status": "DONE",
            "content": "[Message] timestamp=2026-12-30T10:20:00Z sender=conv-1/task-100 priority=MESSAGE_PRIORITY_HIGH content=Task id \"conv-1/task-100\" finished with result:\nCommand exited with code 0.",
        ])
        #expect(finished.contains(.sessionStatus(.running)))
        #expect(finished.contains {
            if case let .backgroundTaskUpsert(u) = $0 {
                return u.id == "conv-1/task-100" && u.isFinished
            }
            return false
        })

        // `manage_task(list)` syncs active list; `No background tasks` clears all.
        let listEvents = parse([
            "type": "GENERIC",
            "status": "DONE",
            "content": "Created At: 2026-12-30T10:21:00Z\nCompleted At: 2026-12-30T10:21:00Z\nYou have 1 background task(s) currently running:\n[{\"taskId\":\"conv-1/task-200\",\"toolSummary\":\"Build index\"}]",
        ])
        #expect(listEvents.contains {
            if case let .backgroundTaskSyncActive(tasks, _) = $0 {
                return tasks.count == 1 && tasks[0].id == "conv-1/task-200" && tasks[0].summary == "Build index"
            }
            return false
        })

        let emptyList = parse([
            "type": "GENERIC",
            "status": "DONE",
            "content": "Created At: 2026-12-30T10:22:00Z\nNo background tasks are currently running.",
        ])
        #expect(emptyList.contains {
            if case let .backgroundTaskSyncActive(tasks, _) = $0 { return tasks.isEmpty }
            return false
        })

        // `manage_task(kill)` and cancelled tool result finish the task.
        let killCall = parse([
            "type": "PLANNER_RESPONSE",
            "status": "DONE",
            "tool_calls": [["name": "manage_task", "args": ["Action": "\"kill\"", "TaskId": "\"conv-1/task-300\""]]],
        ])
        #expect(killCall.contains {
            if case let .backgroundTaskUpsert(u) = $0 { return u.id == "conv-1/task-300" && u.isFinished }
            return false
        })

        // Server restart notice clears both subagents and background tasks.
        let restart = parse([
            "type": "SYSTEM_MESSAGE",
            "status": "DONE",
            "content": "[Message] timestamp=2026-12-30T10:25:00Z sender=system content=[Notice] All your subagents and background tasks have been stopped due to server restart.",
        ])
        #expect(restart.contains { if case .subagentMarkAllFinished = $0 { return true }; return false })
        #expect(restart.contains { if case let .backgroundTaskSyncActive(tasks, _) = $0 { return tasks.isEmpty }; return false })

        // Stop hook blocking termination reopens the main turn as `.running`.
        let stopHook = parse([
            "type": "SYSTEM_MESSAGE",
            "status": "DONE",
            "content": "The following is a <SYSTEM_MESSAGE>\nStop hook blocked termination: contract drift detected",
        ])
        #expect(stopHook.contains(.sessionStatus(.running)))
    }

    @Test("Interim Agy reply while a background task is running waits silently without firing a premature completion alert")
    func backgroundWaitingSuppressesPrematureCompletionAlert() throws {
        let tempDir = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let settings = MewtySettings(configFileURL: tempDir.appendingPathComponent("settings.json"))
        let presenter = PresenterSpy()

        let session = TerminalSession(
            profile: TabLaunchProfile(agentKind: .agy, command: "/bin/cat"),
            settings: settings,
            presenter: presenter,
            isAppActiveProvider: { false }
        )
        defer { session.terminate() }
        session.isTabSelected = false

        let store = TabStore(settings: settings) { _ in session }
        _ = store.createTab(profile: TabLaunchProfile(agentKind: .agy, command: "/bin/cat"))
        session.isTabSelected = false

        let localParser = AgyLogAdapter().makeSessionParser(
            mainTranscriptPath: "/Users/dev/.gemini/antigravity-cli/brain/conv-bg/.system_generated/logs/transcript.jsonl"
        )
        func feed(_ records: [String: Any]...) {
            let events = records.flatMap { localParser.parseMainTranscriptLine(line($0)) }
            session.logFollower.receive(AgentLogBatch(events, origin: .liveLog))
        }

        // 1. User prompt -> background script launched -> interim reply (no tool_calls, DONE).
        feed(
            ["type": "USER_INPUT", "status": "DONE", "content": "<USER_REQUEST>Run pipeline</USER_REQUEST>"],
            ["type": "GENERIC", "status": "RUNNING", "content": "Created At: 2026-12-30T10:00:00Z\nTool is running as a background task with task id: conv-bg/task-10\nTask Description: wait_job.py 12345"],
            ["type": "PLANNER_RESPONSE", "status": "DONE", "content": "Job submitted, waiting for completion."]
        )

        #expect(session.status == .idle)
        #expect(session.activeBackgroundTasks.count == 1)
        #expect(session.hasCompletedTurn == false)
        #expect(session.hasUnreadNotification == false)
        #expect(StatusDotPresentation.forTab(store.snapshots[0]) == .waitingBackground)
        #expect(presenter.notifications.isEmpty)
        #expect(store.shouldConfirmClosing(session: session, ignoreIdleAgents: true) == true)
        #expect(store.isPreventingSleep == true)

        // 2. Background script finishes -> wakes main agent -> final summary (no remaining background work).
        feed(
            ["type": "SYSTEM_MESSAGE", "status": "DONE", "content": "[Message] timestamp=2026-12-30T10:05:00Z sender=conv-bg/task-10 content=Task id \"conv-bg/task-10\" finished with result:\nCommand exited with code 0."],
            ["type": "PLANNER_RESPONSE", "status": "DONE", "content": "All done!"]
        )

        #expect(session.activeBackgroundTasks.isEmpty)
        #expect(session.status == .idle)
        #expect(session.hasCompletedTurn == true)
        #expect(StatusDotPresentation.forTab(store.snapshots[0]) == .completed)
        #expect(session.hasUnreadNotification == true)
        #expect(presenter.notifications.count == 1)
        #expect(presenter.notifications.first?.trigger == .completed(message: nil))
        #expect(store.isPreventingSleep == false)
    }

    @Test("One-shot schedule timers, conditional timers, bounded crons, and quoted tool logs keep background task counts exact")
    func scheduleTimersConditionalCancellationCronMaxIterationsAndQuotedMessages() throws {
        let tempDir = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let settings = MewtySettings(configFileURL: tempDir.appendingPathComponent("settings.json"))
        let session = TerminalSession(
            profile: TabLaunchProfile(agentKind: .agy, command: "/bin/cat"),
            settings: settings
        )
        defer { session.terminate() }
        let store = TabStore(settings: settings) { _ in session }
        _ = store.createTab(profile: TabLaunchProfile(agentKind: .agy, command: "/bin/cat"))

        let localParser = AgyLogAdapter().makeSessionParser(
            mainTranscriptPath: "/Users/dev/.gemini/antigravity-cli/brain/conv-sched/.system_generated/logs/transcript.jsonl"
        )
        func feed(_ records: [String: Any]...) {
            let events = records.flatMap { localParser.parseMainTranscriptLine(line($0)) }
            session.logFollower.receive(AgentLogBatch(events, origin: .liveLog))
        }

        // 1. One-shot timer starts -> badge count 1 and main status dot stays static yellow while waiting.
        feed(
            ["type": "USER_INPUT", "status": "DONE", "content": "<USER_REQUEST>Wake T620</USER_REQUEST>"],
            ["type": "PLANNER_RESPONSE", "status": "DONE", "tool_calls": [
                ["name": "schedule", "args": ["DurationSeconds": "535", "Prompt": "\"Wake beacon open!\"", "TimerCondition": "\"never\""]],
            ]],
            ["type": "GENERIC", "status": "RUNNING", "content": "Created At: 2026-12-30T20:51:43+09:00\nTool is running as a background task with task id: conv-sched/task-143\nTask Description: Timer: 8m 55s, Prompt: Wake beacon open!"],
            ["type": "PLANNER_RESPONSE", "status": "DONE", "content": "Timer scheduled."]
        )
        #expect(session.activeBackgroundTasks.map(\.id) == ["conv-sched/task-143"])
        #expect(StatusDotPresentation.forTab(store.snapshots[0]) == .waitingBackground)

        // 2. One-shot timer fires with raw prompt text (NO "finished with result:") -> clears task-143,
        //    then a new background command launches -> count is 1 (not 2!).
        feed(
            ["type": "SYSTEM_MESSAGE", "status": "DONE", "content": "The following is a <SYSTEM_MESSAGE>\n\n<SYSTEM_MESSAGE>\n[Message] timestamp=2026-12-30T12:00:38Z sender=conv-sched/task-143 priority=MESSAGE_PRIORITY_HIGH content=Wake beacon open!\n</SYSTEM_MESSAGE>"],
            ["type": "PLANNER_RESPONSE", "status": "DONE", "tool_calls": [
                ["name": "run_command", "args": ["CommandLine": "\"ssh t620 python audit.py\""]],
            ]],
            ["type": "GENERIC", "status": "RUNNING", "content": "Created At: 2026-12-30T21:01:10+09:00\nTool is running as a background task with task id: conv-sched/task-150\nTask Description: ssh t620 python audit.py"],
            ["type": "PLANNER_RESPONSE", "status": "DONE", "content": "Audit running on T620."]
        )
        #expect(session.activeBackgroundTasks.map(\.id) == ["conv-sched/task-150"])
        #expect(StatusDotPresentation.forTab(store.snapshots[0]) == .waitingBackground)

        // 3. A GENERIC tool output quoting a `[Message]` restart line from another log must NOT clear live tasks.
        feed(
            ["type": "GENERIC", "status": "DONE", "content": "Created At: 2026-12-30T21:02:00+09:00\nCommand exited with code 0.\n\nCommand output:\n[Message] timestamp=2026-12-30T10:00:00Z sender=system content=[Notice] All your subagents and background tasks have been stopped due to server restart."]
        )
        #expect(session.activeBackgroundTasks.map(\.id) == ["conv-sched/task-150"])

        // 4. Conditional watchdog timers (`TimerCondition: "<taskID>"` and `"any"`) clear automatically
        //    when the watched command finishes, even though Agy writes no cancellation line for them.
        feed(
            ["type": "PLANNER_RESPONSE", "status": "DONE", "tool_calls": [
                ["name": "schedule", "args": ["DurationSeconds": "90", "Prompt": "\"Watch task-150\"", "TimerCondition": "\"conv-sched/task-150\""]],
                ["name": "schedule", "args": ["DurationSeconds": "120", "Prompt": "\"Watch any\"", "TimerCondition": "\"any\""]],
            ]],
            ["type": "GENERIC", "status": "RUNNING", "content": "Created At: 2026-12-30T21:02:05+09:00\nTool is running as a background task with task id: conv-sched/task-151\nTask Description: Timer: 1m 30s, Prompt: Watch task-150"],
            ["type": "GENERIC", "status": "RUNNING", "content": "Created At: 2026-12-30T21:02:05+09:00\nTool is running as a background task with task id: conv-sched/task-152\nTask Description: Timer: 2m, Prompt: Watch any"]
        )
        #expect(session.activeBackgroundTasks.count == 3)

        feed(
            ["type": "SYSTEM_MESSAGE", "status": "DONE", "content": "<SYSTEM_MESSAGE>\n[Message] timestamp=2026-12-30T12:03:00Z sender=conv-sched/task-150 content=Task id \"conv-sched/task-150\" finished with result:\nCommand exited with code 0.\n</SYSTEM_MESSAGE>"]
        )
        #expect(session.activeBackgroundTasks.isEmpty)

        // 5. Cron with MaxIterations stays active on iteration 1 and clears on final iteration 2.
        feed(
            ["type": "PLANNER_RESPONSE", "status": "DONE", "tool_calls": [
                ["name": "schedule", "args": ["CronExpression": "\"*/5 * * * *\"", "MaxIterations": "2", "Prompt": "\"Check health\""]],
            ]],
            ["type": "GENERIC", "status": "RUNNING", "content": "Created At: 2026-12-30T21:04:00+09:00\nTool is running as a background task with task id: conv-sched/task-160\nTask Description: Cron: */5 * * * *, Prompt: Check health"]
        )
        #expect(session.activeBackgroundTasks.map(\.id) == ["conv-sched/task-160"])

        feed(
            ["type": "SYSTEM_MESSAGE", "status": "DONE", "content": "<SYSTEM_MESSAGE>\n[Message] timestamp=2026-12-30T12:09:00Z sender=conv-sched/task-160 content=Check health (iteration 1)\n</SYSTEM_MESSAGE>"]
        )
        #expect(session.activeBackgroundTasks.map(\.id) == ["conv-sched/task-160"])

        feed(
            ["type": "SYSTEM_MESSAGE", "status": "DONE", "content": "<SYSTEM_MESSAGE>\n[Message] timestamp=2026-12-30T12:14:00Z sender=conv-sched/task-160 content=Check health (iteration 2)\n</SYSTEM_MESSAGE>"]
        )
        #expect(session.activeBackgroundTasks.isEmpty)

        // 6. `Task "<id>" is not running (status: DONE); nothing to kill.` also clears stale tasks.
        feed(
            ["type": "GENERIC", "status": "RUNNING", "content": "Created At: 2026-12-30T21:15:00+09:00\nTool is running as a background task with task id: conv-sched/task-170\nTask Description: sleep 30"]
        )
        #expect(session.activeBackgroundTasks.map(\.id) == ["conv-sched/task-170"])
        feed(
            ["type": "GENERIC", "status": "DONE", "content": "Created At: 2026-12-30T21:15:10+09:00\nTask \"conv-sched/task-170\" is not running (status: DONE); nothing to kill."]
        )
        #expect(session.activeBackgroundTasks.isEmpty)
    }

    @Test("Agy abnormal termination records map to cancellation or retryable request failure instead of stranding or false completion")
    func abnormalTerminationRecords() async throws {
        let localParser = AgyLogAdapter().makeSessionParser(
            mainTranscriptPath: "/Users/dev/.gemini/antigravity-cli/brain/conv-err/.system_generated/logs/transcript.jsonl"
        )
        func parse(_ record: [String: Any]) -> [LogStreamEvent] {
            localParser.parseMainTranscriptLine(line(record))
        }

        // 1. User-cancelled step (`GENERIC` status `CANCELED` or `PLANNER_RESPONSE` status `CANCELED`) -> `.sessionTurnCancelled`.
        #expect(parse([
            "type": "GENERIC",
            "status": "CANCELED",
            "content": "Created At: 2026-12-30T10:00:00Z\nCompleted At: 2026-12-30T10:00:10Z\nStep was canceled",
        ]).contains(.sessionTurnCancelled))
        #expect(parse([
            "type": "PLANNER_RESPONSE",
            "status": "CANCELED",
            "content": "",
        ]).contains(.sessionTurnCancelled))

        // 2. API/stream errors (`ERROR_MESSAGE` and `PLANNER_RESPONSE` status `ERROR`) -> `.sessionRequestFailed`.
        #expect(parse([
            "type": "ERROR_MESSAGE",
            "status": "DONE",
            "error": "API error (attempt 1): request failed: EOF",
            "content": "",
        ]).contains(.sessionRequestFailed))
        #expect(parse([
            "type": "PLANNER_RESPONSE",
            "status": "ERROR",
            "error": "stream reading error: unexpected EOF",
            "content": "",
        ]).contains(.sessionRequestFailed))

        // 3. End-to-end: cancelled step clears running without green dot or completion alert;
        //    exhausted ERROR_MESSAGE retries turn red (`Stopped on an error`) once screen goes idle.
        @MainActor
        final class ScreenBox {
            var text: String
            init(_ text: String) { self.text = text }
        }

        let tempDir = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let settings = MewtySettings(configFileURL: tempDir.appendingPathComponent("settings.json"))
        let presenter = PresenterSpy()
        let screen = ScreenBox("Cooking 5s…")
        let session = TerminalSession(
            profile: TabLaunchProfile(agentKind: .agy, command: "/bin/cat"),
            settings: settings,
            presenter: presenter,
            isAppActiveProvider: { false },
            screenTextProvider: { screen.text }
        )
        defer { session.terminate() }
        session.isTabSelected = false

        func feed(_ record: [String: Any]) {
            session.logFollower.receive(AgentLogBatch(parse(record), origin: .liveLog))
        }

        feed(["type": "USER_INPUT", "status": "DONE", "content": "<USER_REQUEST>Run</USER_REQUEST>"])
        #expect(session.status == .running)
        feed(["type": "GENERIC", "status": "CANCELED", "content": "Created At: x\nStep was canceled"])
        #expect(session.status == .idle)
        #expect(!session.hasCompletedTurn)
        #expect(!session.hasUnreadNotification)
        #expect(presenter.notifications.isEmpty)

        // API error that exhausts retries -> stops on idle screen -> red dot + "Stopped on an error".
        feed(["type": "USER_INPUT", "status": "DONE", "content": "<USER_REQUEST>Retry me</USER_REQUEST>"])
        feed(["type": "ERROR_MESSAGE", "status": "DONE", "error": "API error (attempt 4): EOF", "content": ""])
        #expect(session.status == .running)
        screen.text = "Error: API failed\n❯ "

        let deadline = ContinuousClock.now.advanced(by: .seconds(10))
        while session.status != .waitingInput, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(25))
        }
        #expect(session.status == .waitingInput)
        #expect(session.latestNotification == AgentSessionStateMachine.stoppedOnErrorNote)
        #expect(!session.hasCompletedTurn)
        #expect(presenter.notifications.count == 1)
        #expect(presenter.notifications.first?.trigger == .waitingInput(message: AgentSessionStateMachine.stoppedOnErrorNote))
    }

    @Test("Subagent waiting on its own background script or timer stays active instead of finishing early and turning the tab gray")
    func subagentWaitingOnBackgroundScriptKeepsSubagentAndTabActive() async throws {
        let adapter = AgyLogAdapter()

        // 1. Unit check: stateful subagent parser tracks background scripts & one-shot timers.
        let subPath = "/Users/dev/.gemini/antigravity-cli/brain/sub-1/.system_generated/logs/transcript.jsonl"
        let parseSub = adapter.makeSubagentLineParser(subagentID: "sub-1", transcriptPath: subPath)
        func subChanges(_ record: [String: Any]) -> [SubagentChange?] {
            parseSub(line(record)).compactMap { event in
                if case let .subagentUpsert(update) = event { update.change } else { nil }
            }
        }

        #expect(subChanges([
            "type": "SYSTEM_MESSAGE",
            "status": "DONE",
            "content": "[Message] timestamp=2026-12-30T10:00:00Z sender=parent-1 content=Run long script",
        ]) == [.started])
        #expect(subChanges([
            "type": "PLANNER_RESPONSE",
            "status": "DONE",
            "tool_calls": [["name": "run_command", "args": ["CommandLine": "\"./train.sh\""]]],
        ]) == [.progressed])
        #expect(subChanges([
            "type": "GENERIC",
            "status": "RUNNING",
            "content": "Created At: 2026-12-30T10:00:01Z\nTool is running as a background task with task id: sub-1/task-1\nTask Description: ./train.sh",
        ]) == [.progressed])
        // Interim turn end while awaiting background script MUST NOT mark subagent finished.
        #expect(subChanges([
            "type": "PLANNER_RESPONSE",
            "status": "DONE",
            "content": "Script started, waiting for completion.",
        ]).isEmpty)
        // Still-running timeout notification + another interim wait still keeps subagent alive.
        #expect(subChanges([
            "type": "SYSTEM_MESSAGE",
            "status": "DONE",
            "content": "[Message] timestamp=2026-12-30T10:15:00Z sender=sub-1/task-1 content=Background command is still running after 900s: ./train.sh",
        ]) == [.started])
        #expect(subChanges([
            "type": "PLANNER_RESPONSE",
            "status": "DONE",
            "content": "Still waiting.",
        ]).isEmpty)
        // Background script finishes -> wakes subagent -> final DONE now finishes cleanly.
        #expect(subChanges([
            "type": "SYSTEM_MESSAGE",
            "status": "DONE",
            "content": "[Message] timestamp=2026-12-30T10:20:00Z sender=sub-1/task-1 content=Task id \"sub-1/task-1\" finished with result:\nCommand exited with code 0.",
        ]) == [.started])
        #expect(subChanges([
            "type": "PLANNER_RESPONSE",
            "status": "DONE",
            "content": "All tests passed.",
        ]) == [.finished(isError: false)])

        // One-shot timer inside subagent also blocks early finish until timer fires.
        #expect(subChanges([
            "type": "SYSTEM_MESSAGE",
            "status": "DONE",
            "content": "[Message] timestamp=2026-12-30T10:25:00Z sender=parent-1 content=Wait 60s then verify",
        ]) == [.started])
        #expect(subChanges([
            "type": "PLANNER_RESPONSE",
            "status": "DONE",
            "tool_calls": [["name": "schedule", "args": ["DurationSeconds": "60", "Prompt": "\"Check now\""]]],
        ]) == [.progressed])
        #expect(subChanges([
            "type": "GENERIC",
            "status": "RUNNING",
            "content": "Created At: 2026-12-30T10:25:01Z\nTool is running as a background task with task id: sub-1/task-2\nTask Description: Timer: 1m, Prompt: Check now",
        ]) == [.progressed])
        #expect(subChanges([
            "type": "PLANNER_RESPONSE",
            "status": "DONE",
            "content": "Waiting for timer.",
        ]).isEmpty)
        #expect(subChanges([
            "type": "SYSTEM_MESSAGE",
            "status": "DONE",
            "content": "<SYSTEM_MESSAGE>\n[Message] timestamp=2026-12-30T10:26:01Z sender=sub-1/task-2 content=Check now\n</SYSTEM_MESSAGE>",
        ]) == [.started])
        #expect(subChanges([
            "type": "PLANNER_RESPONSE",
            "status": "DONE",
            "content": "Verified.",
        ]) == [.finished(isError: false)])

        // Server restart notice finishes the subagent immediately without falsely reopening it.
        #expect(subChanges([
            "type": "SYSTEM_MESSAGE",
            "status": "DONE",
            "content": "[Message] timestamp=2026-12-30T10:30:00Z sender=parent-1 content=Start again",
        ]) == [.started])
        #expect(subChanges([
            "type": "GENERIC",
            "status": "RUNNING",
            "content": "Created At: 2026-12-30T10:30:01Z\nTool is running as a background task with task id: sub-1/task-3\nTask Description: ./long.sh",
        ]) == [.progressed])
        #expect(subChanges([
            "type": "SYSTEM_MESSAGE",
            "status": "DONE",
            "content": "[Message] timestamp=2026-12-30T10:31:00Z sender=system content=[Notice] All your subagents and background tasks have been stopped due to server restart.",
        ]) == [.finished(isError: false)])

        // 2. End-to-end with kqueue-tailed main + sibling subagent transcripts, TerminalSession, and TabStore.
        let tempDir = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let brainDir = tempDir.appendingPathComponent("brain", isDirectory: true)
        let mainLogDir = brainDir.appendingPathComponent("parent-live/.system_generated/logs", isDirectory: true)
        let subLogDir = brainDir.appendingPathComponent("sub-live/.system_generated/logs", isDirectory: true)
        try FileManager.default.createDirectory(at: mainLogDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: subLogDir, withIntermediateDirectories: true)

        let mainLog = mainLogDir.appendingPathComponent("transcript.jsonl")
        let subLog = subLogDir.appendingPathComponent("transcript.jsonl")
        try "".write(to: mainLog, atomically: true, encoding: .utf8)
        try "".write(to: subLog, atomically: true, encoding: .utf8)

        let settings = MewtySettings(configFileURL: tempDir.appendingPathComponent("settings.json"))
        let session = TerminalSession(
            profile: TabLaunchProfile(agentKind: .agy, command: "/bin/cat"),
            settings: settings
        )
        defer { session.terminate() }
        let store = TabStore(settings: settings) { _ in session }
        _ = store.createTab(profile: TabLaunchProfile(agentKind: .agy, command: "/bin/cat"))

        session.logFollower.follow(transcriptPath: mainLog.path, agentKind: .agy)

        func append(_ records: [String: Any]..., to fileURL: URL) throws {
            let fh = try FileHandle(forWritingTo: fileURL)
            defer { try? fh.close() }
            try fh.seekToEnd()
            for record in records {
                fh.write(Data((line(record) + "\n").utf8))
            }
            try fh.synchronize()
        }

        // Main spawns sub-live and ends its turn to wait for sub-live.
        try append(
            ["type": "USER_INPUT", "status": "DONE", "created_at": "2026-12-30T10:00:00Z", "content": "<USER_REQUEST>Delegate script</USER_REQUEST>"],
            ["type": "PLANNER_RESPONSE", "status": "DONE", "created_at": "2026-12-30T10:00:01Z", "tool_calls": [
                ["name": "invoke_subagent", "args": ["Role": "\"Script Runner\"", "TypeName": "\"self\"", "Prompt": "\"Run build.sh\""]],
            ]],
            ["type": "GENERIC", "status": "DONE", "created_at": "2026-12-30T10:00:02Z", "content": "Created At: 2026-12-30T10:00:02Z\n" + created("sub-live")],
            ["type": "PLANNER_RESPONSE", "status": "DONE", "created_at": "2026-12-30T10:00:03Z", "content": "Waiting for Script Runner."],
            to: mainLog
        )

        let waitSubAttached = ContinuousClock.now.advanced(by: .seconds(5))
        while !session.logFollower.followedSubagentLogPaths.contains(PathUtils.canonicalPath(subLog.path)),
              ContinuousClock.now < waitSubAttached
        {
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(session.logFollower.followedSubagentLogPaths.contains(PathUtils.canonicalPath(subLog.path)))

        // Subagent runs build.sh in background and ends its turn to wait for completion.
        try append(
            ["type": "SYSTEM_MESSAGE", "status": "DONE", "created_at": "2026-12-30T10:00:02Z", "content": "[Message] timestamp=2026-12-30T10:00:02Z sender=parent-live content=Run build.sh"],
            ["type": "PLANNER_RESPONSE", "status": "DONE", "created_at": "2026-12-30T10:00:04Z", "tool_calls": [
                ["name": "run_command", "args": ["CommandLine": "\"./build.sh\""]],
            ]],
            ["type": "GENERIC", "status": "RUNNING", "created_at": "2026-12-30T10:00:05Z", "content": "Created At: 2026-12-30T10:00:05Z\nTool is running as a background task with task id: sub-live/task-1\nTask Description: ./build.sh"],
            ["type": "PLANNER_RESPONSE", "status": "DONE", "created_at": "2026-12-30T10:00:06Z", "content": "Build running in background, waiting."],
            to: subLog
        )

        let waitActivity = ContinuousClock.now.advanced(by: .seconds(5))
        while session.subagents.first(where: { $0.id == "sub-live" })?.activity != "./build.sh",
              ContinuousClock.now < waitActivity
        {
            try await Task.sleep(for: .milliseconds(20))
        }

        // Subagent stays running & visible, and main tab dot stays yellow running (NOT gray neutral!).
        let subNode = try #require(session.subagents.first(where: { $0.id == "sub-live" }))
        #expect(subNode.state == .running)
        #expect(subNode.activity == "./build.sh")
        #expect(store.snapshots[0].listedSubagents(inInbox: false).map(\.id) == ["sub-live"])
        #expect(session.status == .idle)
        #expect(session.hasCompletedTurn == false)
        #expect(StatusDotPresentation.forTab(store.snapshots[0]) == .running)
        #expect(store.isPreventingSleep == true)
        #expect(store.shouldConfirmClosing(session: session, ignoreIdleAgents: true) == true)

        // Script finishes -> subagent wakes and finishes its final reply -> subagent transitions to `.done`.
        try append(
            ["type": "SYSTEM_MESSAGE", "status": "DONE", "created_at": "2026-12-30T10:05:00Z", "content": "[Message] timestamp=2026-12-30T10:05:00Z sender=sub-live/task-1 content=Task id \"sub-live/task-1\" finished with result:\nCommand exited with code 0."],
            ["type": "PLANNER_RESPONSE", "status": "DONE", "created_at": "2026-12-30T10:05:05Z", "content": "Build succeeded."],
            to: subLog
        )

        let waitDone = ContinuousClock.now.advanced(by: .seconds(5))
        while session.subagents.first(where: { $0.id == "sub-live" })?.state != .done,
              ContinuousClock.now < waitDone
        {
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(session.subagents.first(where: { $0.id == "sub-live" })?.state == .done)
    }

    @Test("Manual /compact finishes on CHECKPOINT(DONE) while mid-turn auto-compact CHECKPOINT keeps the turn running")
    func manualCompactFinishesOnCheckpointWhileAutoCompactStaysRunning() throws {
        let tempDir = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let settings = MewtySettings(configFileURL: tempDir.appendingPathComponent("settings.json"))
        let session = TerminalSession(
            profile: TabLaunchProfile(agentKind: .agy, command: "/bin/cat"),
            settings: settings
        )
        defer { session.terminate() }
        let store = TabStore(settings: settings) { _ in session }
        _ = store.createTab(profile: TabLaunchProfile(agentKind: .agy, command: "/bin/cat"))

        let localParser = AgyLogAdapter().makeSessionParser(
            mainTranscriptPath: "/Users/dev/.gemini/antigravity-cli/brain/conv-compact/.system_generated/logs/transcript.jsonl"
        )
        func feed(_ records: [String: Any]...) {
            let events = records.flatMap { localParser.parseMainTranscriptLine(line($0)) }
            session.logFollower.receive(AgentLogBatch(events, origin: .liveLog))
        }

        // 1. Standalone manual `/compact`: USER_INPUT -> running, CHECKPOINT(DONE) -> idle/completed.
        feed(["type": "USER_INPUT", "status": "DONE", "content": "<USER_REQUEST>\n/compact\n</USER_REQUEST>"])
        #expect(session.status == .running)

        feed(["type": "CHECKPOINT", "status": "DONE", "source": "SYSTEM", "content": "# Resuming from a compaction"])
        #expect(session.status == .idle)
        #expect(session.hasCompletedTurn == true)
        #expect(StatusDotPresentation.forTab(store.snapshots[0]) == .completed)

        // 2. Normal prompt triggering mid-turn auto-compact CHECKPOINT must stay `.running` until PLANNER_RESPONSE(DONE).
        feed(["type": "USER_INPUT", "status": "DONE", "content": "<USER_REQUEST>Explain the architecture</USER_REQUEST>"])
        #expect(session.status == .running)

        feed(["type": "CHECKPOINT", "status": "DONE", "source": "SYSTEM", "content": "# Resuming from a compaction"])
        #expect(session.status == .running)
        #expect(StatusDotPresentation.forTab(store.snapshots[0]) == .running)

        feed(["type": "PLANNER_RESPONSE", "status": "DONE", "content": "Here is the overview."])
        #expect(session.status == .idle)
        #expect(session.hasCompletedTurn == true)

        // 3. Manual `/compact` while a background task is active returns cleanly to waitingBackground (static yellow).
        feed(
            ["type": "USER_INPUT", "status": "DONE", "content": "<USER_REQUEST>Start script</USER_REQUEST>"],
            ["type": "GENERIC", "status": "RUNNING", "content": "Created At: 2027-01-01T00:00:00Z\nTool is running as a background task with task id: conv-compact/task-1\nTask Description: ./train.sh"],
            ["type": "PLANNER_RESPONSE", "status": "DONE", "content": "Waiting."]
        )
        #expect(StatusDotPresentation.forTab(store.snapshots[0]) == .waitingBackground)

        feed(["type": "USER_INPUT", "status": "DONE", "content": "<USER_REQUEST>/compact</USER_REQUEST>"])
        #expect(session.status == .running)
        feed(["type": "CHECKPOINT", "status": "DONE", "source": "SYSTEM", "content": "# Resuming from a compaction"])
        #expect(session.status == .idle)
        #expect(session.hasCompletedTurn == false)
        #expect(StatusDotPresentation.forTab(store.snapshots[0]) == .waitingBackground)
    }
}
