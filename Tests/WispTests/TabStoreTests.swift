import Foundation
import Testing
@testable import WispCore

@MainActor
private final class FakeTabSession: TabSessionProviding {
    let id: UUID
    var workingDirectory: String
    var resolvedWorkingDirectory: String
    var agentKind: AgentKind
    var status: AgentStatus
    var displayTitle: String
    var subagents: [SubagentNode] = []
    var isSubagentTreeExpanded: Bool = true
    var hasExited: Bool = false
    var terminateCallCount: Int = 0

    var onChange: ((any TabSessionProviding) -> Void)?
    var onExited: ((any TabSessionProviding) -> Void)?

    init(profile: TabLaunchProfile) {
        self.id = UUID()
        let dir = profile.workingDirectory ?? "/tmp/default"
        self.workingDirectory = dir
        self.resolvedWorkingDirectory = dir
        self.agentKind = profile.agentKind
        self.status = profile.agentKind == .shell ? .idle : .running
        self.displayTitle = profile.titleOverride ?? (dir as NSString).lastPathComponent
    }

    func terminate() {
        terminateCallCount += 1
        hasExited = true
    }

    func simulateSpontaneousExit() {
        hasExited = true
        onExited?(self)
    }
}

@Suite("TabStore")
@MainActor
struct TabStoreTests {
    @Test("Creates tabs, activates newest, and inherits active tab CWD")
    func createsAndInheritsWorkingDirectory() {
        var createdProfiles: [TabLaunchProfile] = []
        let store = TabStore { profile in
            createdProfiles.append(profile)
            return FakeTabSession(profile: profile)
        }

        let first = store.createTab(profile: .shell(workingDirectory: "/Users/dev/project-a")) as! FakeTabSession
        first.resolvedWorkingDirectory = "/Users/dev/project-a/subdir"

        let second = store.createTab(profile: .agent(.claude)) as! FakeTabSession

        #expect(store.sessions.count == 2)
        #expect(store.activeTabID == second.id)
        #expect(createdProfiles.count == 2)
        #expect(createdProfiles[1].workingDirectory == "/Users/dev/project-a/subdir")
        #expect(second.agentKind == .claude)
        #expect(second.status == .running)
    }

    @Test("Switches tabs by 1-based index and wraps with next/previous")
    func switchesTabsAndWraps() {
        let store = TabStore { FakeTabSession(profile: $0) }
        let a = store.createTab(profile: .shell(workingDirectory: "/a"))
        let b = store.createTab(profile: .shell(workingDirectory: "/b"))
        let c = store.createTab(profile: .shell(workingDirectory: "/c"))

        store.selectTab(atOneBasedIndex: 1)
        #expect(store.activeTabID == a.id)

        store.selectPreviousTab()
        #expect(store.activeTabID == c.id)

        store.selectNextTab()
        #expect(store.activeTabID == a.id)

        store.selectTab(atOneBasedIndex: 2)
        #expect(store.activeTabID == b.id)

        // Out-of-bounds selection is a no-op.
        store.selectTab(atOneBasedIndex: 9)
        #expect(store.activeTabID == b.id)
    }

    @Test("Closes active tab, terminates session, selects neighbor, and notifies when empty")
    func closesTabsAndNotifiesWhenLastCloses() {
        var lastTabClosedCount = 0
        let store = TabStore { FakeTabSession(profile: $0) }
        store.onLastTabClosed = { lastTabClosedCount += 1 }

        let a = store.createTab(profile: .shell(workingDirectory: "/a")) as! FakeTabSession
        let b = store.createTab(profile: .shell(workingDirectory: "/b")) as! FakeTabSession

        store.closeActiveTab()
        #expect(b.terminateCallCount == 1)
        #expect(store.sessions.count == 1)
        #expect(store.activeTabID == a.id)
        #expect(lastTabClosedCount == 0)

        // Spontaneous exit removes session without double-terminating.
        a.simulateSpontaneousExit()
        #expect(a.terminateCallCount == 0)
        #expect(store.sessions.isEmpty)
        #expect(store.activeTabID == nil)
        #expect(lastTabClosedCount == 1)
    }

    @Test("Toggles subagent tree expansion per tab")
    func togglesSubagentTree() {
        let store = TabStore { FakeTabSession(profile: $0) }
        let tab = store.createTab()
        #expect(tab.isSubagentTreeExpanded == true)

        store.toggleSubagentTree(for: tab.id)
        #expect(tab.isSubagentTreeExpanded == false)
    }
}
