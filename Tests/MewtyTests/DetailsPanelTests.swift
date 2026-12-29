import AppKit
import Testing
@testable import MewtyCore

@Suite("Details Panel")
@MainActor
struct DetailsPanelTests {
    @Test("The panel has neither a theme section nor a divider, and its prompts do not overlap")
    func layout() {
        let host = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 220, height: 520),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        host.isReleasedWhenClosed = false
        defer { host.close() }

        let details = DetailsPanelView(theme: ThemeManager.fallbackOneDark)
        details.frame = NSRect(x: 0, y: 0, width: 220, height: 520)
        host.contentView = details
        details.setPanelVisible(true)

        let t0 = Date(timeIntervalSince1970: 1_700_000_000)
        let prompts = [
            PromptHistoryEntry(id: "p1", text: "逐项检查一下目前的所有实现，是否还有不够优雅的地方", timestamp: t0, source: .transcript, agentKind: .agy),
            PromptHistoryEntry(id: "p2", text: "test", timestamp: t0 + 60, source: .transcript, agentKind: .agy),
            PromptHistoryEntry(id: "p3", text: "另外还有个bug，现在的subagent会显示所有会话的subagent，和我们只显示对应subagent的初衷违背", timestamp: t0 + 120, source: .transcript, agentKind: .agy),
            PromptHistoryEntry(id: "p4", text: "按照L1就行", timestamp: t0 + 180, source: .transcript, agentKind: .agy),
        ]
        let snap = TabSnapshot(
            id: UUID(),
            displayTitle: "mewty · agy",
            projectName: "mewty",
            workingDirectory: "/tmp/mewty-test",
            gitBranch: "main",
            agentKind: .agy,
            status: .running,
            promptHistory: prompts,
            subagents: [
                SubagentNode(id: "sub-1", name: "Explore", task: "Inspect UI layout", state: .running),
            ],
            isSubagentTreeExpanded: true,
            isActive: true
        )

        details.update(snapshot: snap)
        host.layoutIfNeeded()
        details.layoutSubtreeIfNeeded()

        #expect(!labels(in: details).contains("THEME"))
        #expect(!details.subviews.contains { $0.frame.height == 1 && $0.frame.width > 100 })

        details.selectTab(.prompts)
        host.layoutIfNeeded()
        details.layoutSubtreeIfNeeded()
        host.layoutIfNeeded()
        details.layoutSubtreeIfNeeded()

        let rows = views(of: PromptHistoryRowView.self, in: details).filter { !$0.isHidden }
        #expect(rows.count == 4)
        for row in rows {
            #expect(row.frame.minX == 0)
            #expect(row.frame.width >= 200)
            #expect(row.frame.height >= 40)
            let textFields = row.subviews.compactMap { $0 as? NSTextField }
            #expect(textFields.count == 3)
            // indexLabel (#1) and timeLabel (HH:mm) must never intersect!
            #expect(!textFields[0].frame.intersects(textFields[1].frame))
            #expect(!textFields[0].frame.intersects(textFields[2].frame))
        }
        // Adjacent rows must not overlap vertically.
        let sortedByY = rows.sorted { $0.frame.minY < $1.frame.minY }
        for idx in 1 ..< sortedByY.count {
            #expect(sortedByY[idx].frame.minY >= sortedByY[idx - 1].frame.maxY)
        }
    }
}
