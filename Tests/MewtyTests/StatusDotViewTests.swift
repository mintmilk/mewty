import AppKit
import Testing
@testable import MewtyCore

@Suite("Status Dot")
@MainActor
struct StatusDotViewTests {
    private let theme = ThemeManager.fallbackOneDark

    @Test("A dot in a hidden view does not breathe")
    func hiddenDot() {
        let parent = NSView(frame: NSRect(x: 0, y: 0, width: 100, height: 100))
        let dot = StatusDotView(diameter: 6)
        parent.addSubview(dot)

        dot.configure(tone: .running, theme: theme)
        #expect(dot.isBreathing == true)

        parent.isHidden = true
        dot.configure(tone: .running, theme: theme)
        #expect(dot.layer?.animation(forKey: StatusDotView.breathingAnimationKey) == nil)

        parent.isHidden = false
        dot.viewDidUnhide()
        if !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            #expect(dot.layer?.animation(forKey: StatusDotView.breathingAnimationKey) != nil)
        }
    }

    @Test("Only the dot of something running breathes, with zero decorative glow across all tones")
    func breathingAndUnifiedDotWithoutGlow() {
        let dot = StatusDotView(diameter: 6)
        dot.configure(tone: .running, theme: theme)
        #expect(dot.isBreathing == true)
        #expect(dot.layer?.shadowOpacity == 0)
        if !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            let anim = dot.layer?.animation(forKey: StatusDotView.breathingAnimationKey)
            #expect(anim != nil)
            #expect(anim?.duration == StatusDotView.breathingHalfCycleDuration)
            #expect(anim?.autoreverses == true)
        }

        // Waiting on background script/timer output uses static yellow (no breathing, zero glow).
        dot.configure(tone: .waitingBackground, theme: theme)
        #expect(dot.isBreathing == false)
        #expect(dot.layer?.backgroundColor == theme.warning.cgColor)
        #expect(dot.layer?.shadowOpacity == 0)
        #expect(dot.layer?.animation(forKey: StatusDotView.breathingAnimationKey) == nil)

        // Confirmed completion uses static green with zero glow.
        dot.configure(tone: .completed, theme: theme)
        #expect(dot.isBreathing == false)
        #expect(dot.layer?.shadowOpacity == 0)
        #expect(dot.layer?.animation(forKey: StatusDotView.breathingAnimationKey) == nil)

        // Attention uses static red with zero glow.
        dot.configure(tone: .attention, theme: theme)
        #expect(dot.isBreathing == false)
        #expect(dot.layer?.shadowOpacity == 0)
        #expect(dot.layer?.animation(forKey: StatusDotView.breathingAnimationKey) == nil)

        // Neutral uses static neutral color with zero glow.
        dot.configure(tone: .neutral, theme: theme)
        #expect(dot.isBreathing == false)
        #expect(dot.layer?.shadowOpacity == 0)

        // Subagent running breathes; finished subagent stops breathing.
        dot.configure(subagentState: .running, theme: theme)
        #expect(dot.isBreathing == true)
        #expect(dot.layer?.shadowOpacity == 0)
        dot.configure(subagentState: .done, theme: theme)
        #expect(dot.isBreathing == false)
        #expect(dot.layer?.shadowOpacity == 0)
        #expect(dot.layer?.animation(forKey: StatusDotView.breathingAnimationKey) == nil)
    }

    @Test("StatusDotPresentation never maps fresh idle agents to green and separates normal vs Inbox tone")
    func sharedDotPresentationSemantics() {
        // Plain shell -> neutral
        let shell = TabSnapshot(
            id: UUID(),
            displayTitle: "shell",
            projectName: "shell",
            workingDirectory: "/tmp",
            agentKind: .shell,
            status: .idle,
            subagents: [],
            isSubagentTreeExpanded: true,
            isActive: false
        )
        #expect(StatusDotPresentation.forTab(shell) == .neutral)

        // Fresh idle coding agent (never completed a turn) -> neutral (NOT green!)
        let freshClaude = TabSnapshot(
            id: UUID(),
            displayTitle: "repo · claude",
            projectName: "repo",
            workingDirectory: "/tmp/repo",
            agentKind: .claude,
            status: .idle,
            hasCompletedTurn: false,
            subagents: [],
            isSubagentTreeExpanded: true,
            isActive: false
        )
        #expect(StatusDotPresentation.forTab(freshClaude) == .neutral)
        #expect(StatusDotPresentation.forTab(freshClaude).accessibilityLabel == "idle")

        // Confirmed completion -> green
        let completedClaude = TabSnapshot(
            id: UUID(),
            displayTitle: "repo · claude",
            projectName: "repo",
            workingDirectory: "/tmp/repo",
            agentKind: .claude,
            status: .idle,
            hasCompletedTurn: true,
            subagents: [],
            isSubagentTreeExpanded: true,
            isActive: false
        )
        #expect(StatusDotPresentation.forTab(completedClaude) == .completed)
        #expect(StatusDotPresentation.forTab(completedClaude).accessibilityLabel == "completed")

        // Parent completed + subagent waiting -> normal list shows green for parent, Inbox shows red!
        let parentDoneSubagentWaiting = TabSnapshot(
            id: UUID(),
            displayTitle: "repo · claude",
            projectName: "repo",
            workingDirectory: "/tmp/repo",
            agentKind: .claude,
            status: .idle,
            hasCompletedTurn: true,
            subagents: [SubagentNode(id: "rev", name: "Reviewer", task: "Approve push?", state: .waitingInput)],
            isSubagentTreeExpanded: true,
            isActive: false
        )
        #expect(StatusDotPresentation.forTab(parentDoneSubagentWaiting) == .completed)
        #expect(StatusDotPresentation.forInboxTab(parentDoneSubagentWaiting) == .attention)
        #expect(StatusDotPresentation.forSubagent(.waitingInput) == .attention)

        // Idle coding agent waiting only on background script/timer -> static yellow (waitingBackground).
        let backgroundCommandActive = TabSnapshot(
            id: UUID(),
            displayTitle: "repo · agy",
            projectName: "repo",
            workingDirectory: "/tmp/repo",
            agentKind: .agy,
            status: .idle,
            hasCompletedTurn: false,
            subagents: [],
            activeBackgroundTasks: [BackgroundTaskInfo(id: "conv/task-1", summary: "Timer: 8m 55s")],
            isSubagentTreeExpanded: true,
            isActive: false
        )
        #expect(StatusDotPresentation.forTab(backgroundCommandActive) == .waitingBackground)
        #expect(StatusDotPresentation.forTab(backgroundCommandActive).isBreathing == false)

        // Idle coding agent with a running subagent (even alongside background scripts) -> breathing yellow (running).
        let runningSubagentActive = TabSnapshot(
            id: UUID(),
            displayTitle: "repo · agy",
            projectName: "repo",
            workingDirectory: "/tmp/repo",
            agentKind: .agy,
            status: .idle,
            hasCompletedTurn: false,
            subagents: [SubagentNode(id: "w1", name: "Worker", state: .running)],
            activeBackgroundTasks: [BackgroundTaskInfo(id: "conv/task-1", summary: "Timer: 8m 55s")],
            isSubagentTreeExpanded: true,
            isActive: false
        )
        #expect(StatusDotPresentation.forTab(runningSubagentActive) == .running)
        #expect(StatusDotPresentation.forTab(runningSubagentActive).isBreathing == true)

        // Main waitingInput always takes precedence over active background tasks -> attention (red).
        let waitingWithBackground = TabSnapshot(
            id: UUID(),
            displayTitle: "repo · agy",
            projectName: "repo",
            workingDirectory: "/tmp/repo",
            agentKind: .agy,
            status: .waitingInput,
            hasCompletedTurn: false,
            subagents: [],
            activeBackgroundTasks: [BackgroundTaskInfo(id: "conv/task-1", summary: "ssh audit.py")],
            isSubagentTreeExpanded: true,
            isActive: false
        )
        #expect(StatusDotPresentation.forTab(waitingWithBackground) == .attention)
    }
}
