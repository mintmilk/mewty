import AppKit
import Testing
@testable import MewtyCore

@Suite("Status Dot")
@MainActor
struct StatusDotViewTests {
    private let theme = ThemeManager.fallbackNord

    @Test("A dot in a hidden view does not breathe")
    func hiddenDot() {
        let parent = NSView(frame: NSRect(x: 0, y: 0, width: 100, height: 100))
        let dot = StatusDotView(diameter: 6)
        parent.addSubview(dot)

        dot.configure(status: .running, theme: theme, indicatorStyle: .glowDot, agentKind: .claude)
        #expect(dot.isBreathing == true)

        parent.isHidden = true
        dot.configure(status: .running, theme: theme, indicatorStyle: .glowDot, agentKind: .claude)
        #expect(dot.layer?.animation(forKey: StatusDotView.breathingAnimationKey) == nil)

        parent.isHidden = false
        dot.viewDidUnhide()
        if !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            #expect(dot.layer?.animation(forKey: StatusDotView.breathingAnimationKey) != nil)
        }
    }

    @Test("Only the dot of something running breathes")
    func breathing() {
        let dot = StatusDotView(diameter: 6)
        dot.configure(status: .running, theme: theme, indicatorStyle: .glowDot, agentKind: .claude)
        #expect(dot.isBreathing == true)
        if !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            let anim = dot.layer?.animation(forKey: StatusDotView.breathingAnimationKey)
            #expect(anim != nil)
            #expect(anim?.duration == StatusDotView.breathingHalfCycleDuration)
            #expect(anim?.autoreverses == true)
        }

        // Transitioning to completed (.idle) stops breathing and removes animation cleanly.
        dot.configure(status: .idle, theme: theme, indicatorStyle: .glowDot, agentKind: .claude)
        #expect(dot.isBreathing == false)
        #expect(dot.layer?.animation(forKey: StatusDotView.breathingAnimationKey) == nil)

        // Transitioning to intervention (.waitingInput) stays crisp static red (non-breathing).
        dot.configure(status: .waitingInput, theme: theme, indicatorStyle: .glowDot, agentKind: .claude)
        #expect(dot.isBreathing == false)
        #expect(dot.layer?.animation(forKey: StatusDotView.breathingAnimationKey) == nil)

        // Subagent active running breathes; finished subagent stops breathing.
        dot.configure(subagentState: .running, theme: theme, indicatorStyle: .glowDot)
        #expect(dot.isBreathing == true)
        dot.configure(subagentState: .done, theme: theme, indicatorStyle: .glowDot)
        #expect(dot.isBreathing == false)
        #expect(dot.layer?.animation(forKey: StatusDotView.breathingAnimationKey) == nil)
    }
}
