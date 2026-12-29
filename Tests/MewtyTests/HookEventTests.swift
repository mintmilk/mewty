import Darwin
import Foundation
import Testing
@testable import MewtyCore

@Suite("HookEvent & HookSocketServer")
struct HookEventTests {
    @Test("Decodes native Mewty v1 NDJSON events including subagent payload")
    func decodesNativeMewtyPayload() {
        let tabID = UUID()
        let line = """
        {
          "v": 1,
          "tab_id": "\(tabID.uuidString)",
          "agent": "claude",
          "event": "subagent_start",
          "session_id": "sess-42",
          "transcript_path": "/tmp/sess-42.jsonl",
          "cwd": "/Users/dev/Mewty",
          "pid": 4321,
          "subagent": {
            "id": "agent-1",
            "name": "Explore",
            "task": "Inspect libghostty API",
            "state": "running",
            "transcript_path": "/tmp/subagents/agent-1.jsonl"
          }
        }
        """

        let decoded = HookEvent.decode(from: line)
        #expect(decoded != nil)
        #expect(decoded?.version == 1)
        #expect(decoded?.tabID == tabID)
        #expect(decoded?.agent == .claude)
        #expect(decoded?.event == .subagentStart)
        #expect(decoded?.sessionID == "sess-42")
        #expect(decoded?.transcriptPath == "/tmp/sess-42.jsonl")
        #expect(decoded?.cwd == "/Users/dev/Mewty")
        #expect(decoded?.pid == 4321)
        #expect(decoded?.subagent == HookSubagentPayload(
            id: "agent-1",
            name: "Explore",
            task: "Inspect libghostty API",
            state: .running,
            transcriptPath: "/tmp/subagents/agent-1.jsonl"
        ))
    }

    @Test("Decodes raw Claude Code hook payloads for lifecycle, permission, notification, and subagents")
    func decodesClaudeCodeHookPayloads() {
        let sessionStart = HookEvent.decode(from: """
        {"hook_event_name":"SessionStart","session_id":"abc","transcript_path":"/tmp/abc.jsonl","cwd":"/tmp"}
        """)
        #expect(sessionStart?.agent == .claude)
        #expect(sessionStart?.event == .idle)
        #expect(sessionStart?.sessionID == "abc")
        #expect(sessionStart?.transcriptPath == "/tmp/abc.jsonl")

        let preTool = HookEvent.decode(from: """
        {"hook_event_name":"PreToolUse","tool_name":"Bash"}
        """)
        #expect(preTool?.agent == .claude)
        #expect(preTool?.event == .running)

        let userPrompt = HookEvent.decode(from: """
        {"hook_event_name":"UserPromptSubmit","prompt":"Add right sidebar prompt jump","session_id":"abc"}
        """)
        #expect(userPrompt?.agent == .claude)
        #expect(userPrompt?.event == .running)
        #expect(userPrompt?.prompt == "Add right sidebar prompt jump")

        let permissionReq = HookEvent.decode(from: """
        {"hook_event_name":"PermissionRequest","tool_name":"Bash"}
        """)
        #expect(permissionReq?.event == .waitingInput)

        let notifPrompt = HookEvent.decode(from: """
        {"hook_event_name":"Notification","notification_type":"permission_prompt","title":"Claude","message":"Approve Bash command?"}
        """)
        #expect(notifPrompt?.event == .waitingInput)
        #expect(notifPrompt?.notificationTitle == "Claude")
        #expect(notifPrompt?.notificationMessage == "Approve Bash command?")

        let notifIdle = HookEvent.decode(from: """
        {"hook_event_name":"Notification","notification_type":"idle_prompt"}
        """)
        #expect(notifIdle?.event == .idle)

        let stop = HookEvent.decode(from: """
        {"hook_event_name":"Stop","session_id":"abc"}
        """)
        #expect(stop?.event == .idle)

        let subStart = HookEvent.decode(from: """
        {"hook_event_name":"SubagentStart","agent_id":"sub-9","agent_type":"Explore","agent_transcript_path":"/tmp/sub-9.jsonl"}
        """)
        #expect(subStart?.event == .subagentStart)
        #expect(subStart?.subagent?.id == "sub-9")
        #expect(subStart?.subagent?.name == "Explore")
        #expect(subStart?.subagent?.state == .running)
        #expect(subStart?.subagent?.transcriptPath == "/tmp/sub-9.jsonl")

        let subStop = HookEvent.decode(from: """
        {"hook_event_name":"SubagentStop","agent_id":"sub-9","agent_type":"Explore"}
        """)
        #expect(subStop?.event == .subagentStop)
        #expect(subStop?.subagent?.id == "sub-9")
        #expect(subStop?.subagent?.state == .done)
    }

    @Test("Decodes Codex notify payloads and safely ignores invalid JSON")
    func decodesCodexAndRejectsGarbage() {
        let codex = HookEvent.decode(from: """
        {"type":"agent-turn-complete","thread-id":"th-1","cwd":"/Users/dev/Mewty"}
        """)
        #expect(codex?.agent == .codex)
        #expect(codex?.event == .idle)
        #expect(codex?.sessionID == "th-1")
        #expect(codex?.cwd == "/Users/dev/Mewty")

        // Antigravity (`agy`) camelCase hook payloads (simulated, without touching user config)
        let agyPreInvoke = HookEvent.decode(from: """
        {
          "hookEventName": "PreInvocation",
          "conversationId": "conv-123",
          "transcriptPath": "/tmp/agy/transcript.jsonl",
          "cwd": "/Users/dev/Mewty",
          "lastUserInput": "Fix tab status indicators"
        }
        """)
        #expect(agyPreInvoke?.agent == .agy)
        #expect(agyPreInvoke?.event == .running)
        #expect(agyPreInvoke?.sessionID == "conv-123")
        #expect(agyPreInvoke?.transcriptPath == "/tmp/agy/transcript.jsonl")
        #expect(agyPreInvoke?.cwd == "/Users/dev/Mewty")
        #expect(agyPreInvoke?.prompt == "Fix tab status indicators")

        let agyStop = HookEvent.decode(from: """
        {"hookEventName":"Stop","conversationId":"conv-123","terminationReason":"NO_TOOL_CALL"}
        """)
        #expect(agyStop?.agent == .agy)
        #expect(agyStop?.event == .idle)

        #expect(HookEvent.decode(from: "not json") == nil)
        #expect(HookEvent.decode(from: "{}") == nil)
        #expect(HookEvent.decode(from: #"{"event":"unknown_thing"}"#) == nil)
    }

    @Test("HookSocketServer receives live NDJSON and EOF-terminated events over AF_UNIX with 0600 permissions")
    @MainActor
    func socketServerReceivesLiveEvents() async throws {
        let shortID = String(UUID().uuidString.prefix(8))
        let socketPath = "/tmp/mewty-test-\(shortID).sock"
        let server = HookSocketServer(socketPath: socketPath)

        var received: [HookEvent] = []
        server.onEvent = { event in
            received.append(event)
        }

        try server.start()
        defer { server.stop() }

        #expect(server.isRunning == true)

        // Verify socket file exists with 0600 permissions.
        var st = stat()
        #expect(stat(socketPath, &st) == 0)
        #expect((st.st_mode & 0o777) == 0o600)

        let tabID = UUID()
        // Send two newline-delimited events plus a third event without trailing newline.
        let payload = """
        {"v":1,"tab_id":"\(tabID.uuidString)","agent":"claude","event":"running"}
        {"v":1,"tab_id":"\(tabID.uuidString)","agent":"claude","event":"waiting_input"}
        {"v":1,"tab_id":"\(tabID.uuidString)","agent":"claude","event":"idle"}
        """
        try sendRawUnixMessage(socketPath: socketPath, text: payload)

        for _ in 0 ..< 50 {
            if received.count == 3 { break }
            try await Task.sleep(nanoseconds: 10_000_000)
        }

        #expect(received.count == 3)
        #expect(received.map(\.event) == [.running, .waitingInput, .idle])
        #expect(received.allSatisfy { $0.tabID == tabID && $0.agent == .claude })

        server.stop()
        #expect(server.isRunning == false)
        #expect(Darwin.access(socketPath, F_OK) != 0)
    }

    @Test("HookSocketServer end-to-end updates TabStore snapshot status within milliseconds")
    @MainActor
    func socketServerDrivesTabStoreStatus() async throws {
        final class MinimalSession: TabSessionProviding {
            let id = UUID()
            var workingDirectory = "/Users/dev/Mewty"
            var resolvedWorkingDirectory = "/Users/dev/Mewty"
            var projectName = "Mewty"
            var gitBranch: String? = "main"
            var agentKind: AgentKind = .shell
            var status: AgentStatus = .idle
            var displayTitle: String { agentKind == .shell ? projectName : "\(projectName) · \(agentKind.displayName)" }
            var ttyName: String?
            var foregroundPID: pid_t?
            var trackedAgentPID: pid_t?
            var sessionID: String?
            var transcriptPath: String?
            var promptHistory: [PromptHistoryEntry] = []
            var latestNotification: String?
            var hasUnreadNotification = false
            var isTabSelected = false
            var subagents: [SubagentNode] = []
            var isSubagentTreeExpanded = true
            var hasExited = false
            var onChange: ((any TabSessionProviding) -> Void)?
            var onExited: ((any TabSessionProviding) -> Void)?

            func applyHookEvent(_ event: HookEvent) {
                if let agent = event.agent, agent != .shell { agentKind = agent }
                switch event.event {
                case .running: status = .running
                case .waitingInput: status = .waitingInput
                case .idle, .sessionEnd: status = .idle
                case .subagentStart, .subagentStop: break
                }
                onChange?(self)
            }

            func markNotificationsRead() { hasUnreadNotification = false }
            func jumpToPrompt(id _: String) -> Bool { true }
            func currentProcessTree() -> [ProcessDescriptor] { [] }
            func terminate() { hasExited = true }
        }

        let shortID = String(UUID().uuidString.prefix(8))
        let socketPath = "/tmp/mewty-store-\(shortID).sock"
        let server = HookSocketServer(socketPath: socketPath)
        let store = TabStore { _ in MinimalSession() }
        let tab = store.createTab()

        server.onEvent = { [weak store] event in
            store?.handleHookEvent(event)
        }
        try server.start()
        defer { server.stop() }

        // Let the initial burst of parallel `@MainActor` test setups drain before
        // starting the end-to-end socket-to-TabStore latency stopwatch.
        for _ in 0 ..< 3 {
            await Task.yield()
        }

        let start = Date()
        try sendRawUnixMessage(
            socketPath: socketPath,
            text: """
            {"v":1,"tab_id":"\(tab.id.uuidString)","agent":"claude","event":"waiting_input"}\n
            """
        )

        for _ in 0 ..< 120 {
            if store.snapshots.first?.status == .waitingInput { break }
            try await Task.sleep(nanoseconds: 5_000_000)
        }

        let elapsedMs = Date().timeIntervalSince(start) * 1000
        #expect(store.snapshots.first?.status == .waitingInput)
        #expect(store.snapshots.first?.agentKind == .claude)
        #expect(elapsedMs < 600)
    }

    private func sendRawUnixMessage(socketPath: String, text: String) throws {
        let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        #expect(fd >= 0)
        defer { Darwin.close(fd) }

        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        addr.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
        let bytes = Array(socketPath.utf8)
        withUnsafeMutableBytes(of: &addr.sun_path) { raw in
            raw.initializeMemory(as: UInt8.self, repeating: 0)
            for (i, b) in bytes.enumerated() {
                raw[i] = b
            }
        }

        let rc = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                Darwin.connect(fd, sockPtr, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        #expect(rc == 0)

        let data = Data(text.utf8)
        data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            _ = Darwin.write(fd, base, data.count)
        }
    }
}
