import Foundation
import Testing
@testable import MewtyCore

@Suite("Agent Status Telemetry")
struct AgentStatusTelemetryTests {
    @Test("Notifications are read by whole words and with negations")
    func notificationWords() {
        #expect(AgentStatusTelemetry.classifyNotification(title: "Claude", body: "Task unblocked and completed") == .idle)
        #expect(AgentStatusTelemetry.classifyNotification(title: "Claude", body: "No approval needed, task done") == .idle)
        #expect(AgentStatusTelemetry.classifyNotification(title: "Claude", body: "Shallow copy finished") == .idle)
        #expect(AgentStatusTelemetry.classifyNotification(title: "Claude", body: "Completed and confirmed all checks") == .idle)
        #expect(AgentStatusTelemetry.classifyNotification(title: "Claude", body: "Permission required to run Bash") == .waitingInput)
        #expect(AgentStatusTelemetry.classifyNotification(title: "Done", body: "Task complete: fixed error in prompt") == .idle)
    }

    @Test("A numbered list on the screen is not a question")
    func listOnScreen() {
        // "2. Node..." must NOT match `.contains("no")` as a waiting-for-input prompt!
        let nodeListScreen = """
        Summary of changes:
        1. Allow configuring custom themes
        2. Node runtime detection improved
        """
        #expect(AgentStatusTelemetry.classifyScreenTail(nodeListScreen, agentKind: .claude) != .waitingInput)
    }

    @Test("A title about work is not a spinner")
    func titleInProse() {
        let titleSignal = AgentStatusTelemetry.classifyTitle("Working on auth refactor", previouslyHadSpinner: false)
        #expect(titleSignal.hasActiveSpinner == false)
    }

    @Test("Pi spinners drawn inside the input top border are recognized as running")
    func piBorderSpinnerIsRecognized() {
        let workingScreen = """
        Here is my plan.
        ──────────────────────────
        ── ⠹ Working ─────────────
        ──────────────────────────
        """
        let retryingScreen = """
        Request rate limited
        ── ⠋ Retrying (1/3) in 2s... ──────
        """
        #expect(AgentStatusTelemetry.classifyScreenTail(workingScreen, agentKind: .pi) == .running)
        #expect(AgentStatusTelemetry.classifyScreenTail(retryingScreen, agentKind: .pi) == .running)
    }
}
