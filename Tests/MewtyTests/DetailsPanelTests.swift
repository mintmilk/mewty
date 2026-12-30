import AppKit
import Testing
@testable import MewtyCore

@Suite("Details Panel")
@MainActor
struct DetailsPanelTests {
    @Test("Info shows working directory with conditional Git branch, no FILES list or duplicate status, and prompts do not overlap")
    func layoutAndStreamlinedInfo() {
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
            PromptHistoryEntry(id: "p1", text: "逐项检查一下目前的所有实现，是否还有不够优雅的地方", timestamp: t0, agentKind: .agy),
            PromptHistoryEntry(id: "p2", text: "test", timestamp: t0 + 60, agentKind: .agy),
            PromptHistoryEntry(id: "p3", text: "另外还有个bug，现在的subagent会显示所有会话的subagent，和我们只显示对应subagent的初衷违背", timestamp: t0 + 120, agentKind: .agy),
            PromptHistoryEntry(id: "p4", text: "按照L1就行", timestamp: t0 + 180, agentKind: .agy),
        ]
        let snapWithBranch = TabSnapshot(
            id: UUID(),
            displayTitle: "mewty · agy",
            projectName: "mewty",
            workingDirectory: "/tmp/mewty-test ",
            gitBranch: "main",
            agentKind: .agy,
            status: .running,
            ttyName: "/dev/ttys009",
            sessionID: "sess-1234567890",
            promptHistory: prompts,
            subagents: [
                SubagentNode(id: "sub-1", name: "Explore", task: "Inspect UI layout", state: .running),
            ],
            isSubagentTreeExpanded: true,
            isActive: true
        )

        details.update(snapshot: snapWithBranch)
        host.layoutIfNeeded()
        details.layoutSubtreeIfNeeded()

        let infoLabels = labels(in: details.infoTabView)
        #expect(infoLabels.contains("WORKING DIRECTORY"))
        #expect(infoLabels.contains("/tmp/mewty-test "))
        #expect(infoLabels.contains("main"))
        // FILES list, persistent Copy/Open/Tab buttons, and duplicate status banner are all gone!
        #expect(!infoLabels.contains("FILES"))
        #expect(!infoLabels.contains("THEME"))
        #expect(!infoLabels.contains("Copy"))
        #expect(!infoLabels.contains("Open"))
        #expect(!infoLabels.contains("Tab"))
        #expect(!infoLabels.contains("Agy · Working"))
        #expect(!details.subviews.contains { $0.frame.height == 1 && $0.frame.width > 100 })

        // Technical details (TTY / Session ID) start collapsed on demand and expand on click.
        #expect(!details.isTechnicalDetailsExpanded)
        #expect(!infoLabels.contains("/dev/ttys009"))
        details.infoTabView.setTechnicalDetailsExpanded(true)
        host.layoutIfNeeded()
        let expandedLabels = labels(in: details.infoTabView)
        #expect(expandedLabels.contains("/dev/ttys009"))
        #expect(expandedLabels.contains("TTY"))
        #expect(expandedLabels.contains("Session"))

        // Without a Git branch, no branch text is shown.
        let snapNoBranch = TabSnapshot(
            id: snapWithBranch.id,
            displayTitle: "mewty · shell",
            workingDirectory: "/tmp/plain-dir",
            gitBranch: nil,
            agentKind: .shell,
            status: .idle,
            promptHistory: prompts,
            subagents: [],
            isSubagentTreeExpanded: false,
            isActive: true
        )
        details.update(snapshot: snapNoBranch)
        host.layoutIfNeeded()
        #expect(!labels(in: details.infoTabView).contains("main"))
        #expect(labels(in: details.infoTabView).contains("/tmp/plain-dir"))

        // Switching to Prompts renders all rows with zero overlap.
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
            #expect(!textFields[0].frame.intersects(textFields[1].frame))
            #expect(!textFields[0].frame.intersects(textFields[2].frame))
        }
        let sortedByY = rows.sorted { $0.frame.minY < $1.frame.minY }
        for idx in 1 ..< sortedByY.count {
            #expect(sortedByY[idx].frame.minY >= sortedByY[idx - 1].frame.maxY)
        }
    }

    @Test("Working directory click copies exact path and right-click supports new tab and VS Code -> Finder fallback")
    func directoryClickAndContextMenu() throws {
        let details = DetailsPanelView(theme: ThemeManager.fallbackOneDark)
        details.setPanelVisible(true)

        var copiedPath: String?
        var newTabPath: String?
        var openedPath: String?
        details.infoTabView.copyPathHandler = { copiedPath = $0 }
        details.onNewTabInDirectory = { newTabPath = $0 }
        details.infoTabView.openDirectoryHandler = { openedPath = $0 }

        let targetDir = "/tmp/trailing-space "
        details.update(snapshot: TabSnapshot(
            id: UUID(),
            displayTitle: "test",
            workingDirectory: targetDir,
            agentKind: .shell,
            status: .idle,
            subagents: [],
            isSubagentTreeExpanded: false,
            isActive: true
        ))

        // Left-click copies exact path including trailing space.
        details.infoTabView.directoryRow.triggerCopy()
        #expect(copiedPath == targetDir)

        // Right-click menu offers Copy, New Tab in Directory, and Open in VS Code / Reveal in Finder.
        let menu = details.infoTabView.directoryRow.buildContextMenu()
        let newTabItem = try #require(menu.items.first { $0.title == "New Tab in Directory" })
        _ = newTabItem.target?.perform(newTabItem.action, with: newTabItem)
        #expect(newTabPath == targetDir)

        let openItem = try #require(menu.items.first { $0.title == "Open in VS Code" || $0.title == "Reveal in Finder" })
        _ = openItem.target?.perform(openItem.action, with: openItem)
        #expect(openedPath == targetDir)

        // WorkingDirectoryOpener opens VS Code when installed, falling back to Finder when absent.
        let fakeVSCode = URL(fileURLWithPath: "/Applications/Visual Studio Code.app")
        var openedInApp: (URL, URL)?
        var revealedInFinder: URL?

        let outcomeWithVSCode = WorkingDirectoryOpener.openInVSCodeOrFinder(
            path: targetDir,
            findApplication: { $0 == WorkingDirectoryOpener.vsCodeBundleIdentifier ? fakeVSCode : nil },
            openWithApplication: { urls, app in openedInApp = (urls[0], app) },
            revealInFinder: { revealedInFinder = $0.first }
        )
        #expect(outcomeWithVSCode == .openedInVSCode(applicationURL: fakeVSCode, targetURL: URL(fileURLWithPath: targetDir)))
        #expect(openedInApp?.0.path == targetDir)
        #expect(openedInApp?.1 == fakeVSCode)
        #expect(revealedInFinder == nil)

        let outcomeFallbackFinder = WorkingDirectoryOpener.openInVSCodeOrFinder(
            path: targetDir,
            findApplication: { _ in nil },
            openWithApplication: { _, _ in Issue.record("Should not open app when VS Code is absent") },
            revealInFinder: { revealedInFinder = $0.first }
        )
        #expect(outcomeFallbackFinder == .revealedInFinder(targetURL: URL(fileURLWithPath: targetDir)))
        #expect(revealedInFinder?.path == targetDir)
    }

    @Test("Hidden DetailsPanelView defers theme & snapshot updates and reflects latest state immediately when shown")
    func deferredRefreshOnShowAndTabSwitch() throws {
        let darkTheme = ThemeManager.fallbackOneDark
        let altTheme = ThemeManager.inkMist

        let details = DetailsPanelView(theme: darkTheme)
        details.setPanelVisible(false)

        let snapA = TabSnapshot(
            id: UUID(),
            displayTitle: "alpha",
            workingDirectory: "/tmp/alpha",
            gitBranch: "feat-a",
            agentKind: .claude,
            status: .running,
            subagents: [],
            isSubagentTreeExpanded: false,
            isActive: true
        )
        details.applyTheme(altTheme, accessibility: .standard)
        details.update(snapshot: snapA)

        // While hidden, Info view was NOT eagerly rebuilt with snapA or Ink Mist frosted backdrop.
        #expect(!labels(in: details.infoTabView).contains("/tmp/alpha"))
        #expect(details.materialBackdrop.activeVisualEffectView == nil)

        // Showing the panel flushes both deferred theme (Ink Mist frosted glass) and latest snapshot immediately.
        details.setPanelVisible(true)
        #expect(labels(in: details.infoTabView).contains("/tmp/alpha"))
        #expect(labels(in: details.infoTabView).contains("feat-a"))
        #expect(details.materialBackdrop.activeVisualEffectView?.material == .sidebar)

        // Switching to a new tab and switching Info <-> Prompts stays in sync.
        let snapB = TabSnapshot(
            id: UUID(),
            displayTitle: "beta",
            workingDirectory: "/tmp/beta",
            agentKind: .pi,
            status: .idle,
            promptHistory: [
                PromptHistoryEntry(id: "p1", text: "Fix restore sync", timestamp: Date(), agentKind: .pi),
            ],
            subagents: [],
            isSubagentTreeExpanded: false,
            isActive: true
        )
        details.update(snapshot: snapB)
        #expect(labels(in: details.infoTabView).contains("/tmp/beta"))
        details.selectTab(.prompts)
        #expect(labels(in: details.promptsTabView).contains("Fix restore sync"))
        details.selectTab(.info)
        #expect(labels(in: details.infoTabView).contains("/tmp/beta"))
    }

    @Test("Session ID row copies full untruncated UUID on click and right-click, and active background tasks render when present")
    func sessionIDClickToCopyAndBackgroundTasksSection() throws {
        let details = DetailsPanelView(theme: ThemeManager.fallbackOneDark)
        details.setPanelVisible(true)

        var copiedSessionID: String?
        details.infoTabView.copySessionIDHandler = { copiedSessionID = $0 }

        let fullSessionID = "df7b49cf-0e09-4d31-a2dc-cc10e7615249"
        details.update(snapshot: TabSnapshot(
            id: UUID(),
            displayTitle: "gtex · agy",
            workingDirectory: "/tmp/gtex",
            agentKind: .agy,
            status: .idle,
            sessionID: fullSessionID,
            subagents: [],
            activeBackgroundTasks: [
                BackgroundTaskInfo(id: "\(fullSessionID)/task-40", summary: "wait_job.py 6421026"),
            ],
            isSubagentTreeExpanded: false,
            isActive: true
        ))

        details.infoTabView.setTechnicalDetailsExpanded(true)

        // Displays compact truncated prefix visually, but click copies full UUID and shows Copied badge.
        let sessionLabels = labels(in: details.infoTabView.sessionIDRow)
        #expect(sessionLabels.contains("Session"))
        #expect(sessionLabels.contains("df7b49cf-0e09-…"))
        #expect(details.infoTabView.sessionIDRow.toolTip?.contains(fullSessionID) == true)

        details.infoTabView.sessionIDRow.triggerCopy()
        #expect(copiedSessionID == fullSessionID)
        #expect(details.infoTabView.sessionIDRow.isCopiedBadgeVisible == true)

        // Right-click menu also copies full UUID.
        copiedSessionID = nil
        let menu = details.infoTabView.sessionIDRow.buildContextMenu()
        let copyItem = try #require(menu.items.first { $0.title == "Copy Session ID" })
        _ = copyItem.target?.perform(copyItem.action, with: copyItem)
        #expect(copiedSessionID == fullSessionID)

        // Active background tasks appear in Info tab when running.
        let infoLabels = labels(in: details.infoTabView)
        #expect(infoLabels.contains("BACKGROUND TASKS (1)"))
        #expect(infoLabels.contains("wait_job.py 6421026"))
    }
}
