import Foundation

/// Single source of truth for open terminal/agent tabs and active selection.
@MainActor
public final class TabStore {
    public typealias SessionFactory = @MainActor (TabLaunchProfile) -> any TabSessionProviding

    public private(set) var sessions: [any TabSessionProviding] = []
    public private(set) var activeTabID: UUID?

    public var onChange: (() -> Void)?
    public var onLastTabClosed: (() -> Void)?

    private let sessionFactory: SessionFactory

    public init(sessionFactory: @escaping SessionFactory = { profile in
        TerminalSession(profile: profile)
    }) {
        self.sessionFactory = sessionFactory
    }

    public var activeSession: (any TabSessionProviding)? {
        guard let activeTabID else { return nil }
        return sessions.first { $0.id == activeTabID }
    }

    public var activeTerminalSession: TerminalSession? {
        activeSession as? TerminalSession
    }

    public var terminalSessions: [TerminalSession] {
        sessions.compactMap { $0 as? TerminalSession }
    }

    public var snapshots: [TabSnapshot] {
        sessions.map { session in
            TabSnapshot(
                id: session.id,
                displayTitle: session.displayTitle,
                workingDirectory: session.workingDirectory,
                agentKind: session.agentKind,
                status: session.status,
                subagents: session.subagents,
                isSubagentTreeExpanded: session.isSubagentTreeExpanded,
                isActive: session.id == activeTabID
            )
        }
    }

    @discardableResult
    public func createTab(profile: TabLaunchProfile = .shell()) -> any TabSessionProviding {
        var resolved = profile
        if resolved.workingDirectory == nil {
            resolved.workingDirectory = activeSession?.resolvedWorkingDirectory
        }

        let session = sessionFactory(resolved)
        session.onChange = { [weak self] _ in
            self?.onChange?()
        }
        session.onExited = { [weak self] exitedSession in
            self?.removeSession(id: exitedSession.id, terminateSession: false)
        }

        sessions.append(session)
        activeTabID = session.id
        onChange?()
        return session
    }

    public func selectTab(id: UUID) {
        guard activeTabID != id, sessions.contains(where: { $0.id == id }) else { return }
        activeTabID = id
        onChange?()
    }

    /// 1-based index selection (`⌘1` through `⌘9`).
    public func selectTab(atOneBasedIndex index: Int) {
        guard index >= 1, index <= sessions.count else { return }
        selectTab(id: sessions[index - 1].id)
    }

    public func selectNextTab() {
        guard sessions.count > 1,
              let activeTabID,
              let currentIndex = sessions.firstIndex(where: { $0.id == activeTabID })
        else { return }
        let nextIndex = (currentIndex + 1) % sessions.count
        selectTab(id: sessions[nextIndex].id)
    }

    public func selectPreviousTab() {
        guard sessions.count > 1,
              let activeTabID,
              let currentIndex = sessions.firstIndex(where: { $0.id == activeTabID })
        else { return }
        let prevIndex = (currentIndex - 1 + sessions.count) % sessions.count
        selectTab(id: sessions[prevIndex].id)
    }

    public func closeActiveTab() {
        guard let activeTabID else { return }
        closeTab(id: activeTabID)
    }

    public func closeTab(id: UUID) {
        removeSession(id: id, terminateSession: true)
    }

    public func toggleSubagentTree(for id: UUID) {
        guard let session = sessions.first(where: { $0.id == id }) else { return }
        session.isSubagentTreeExpanded.toggle()
        onChange?()
    }

    public func terminateAll() {
        let all = sessions
        sessions.removeAll()
        activeTabID = nil
        for session in all {
            session.onChange = nil
            session.onExited = nil
            session.terminate()
        }
        onChange?()
    }

    private func removeSession(id: UUID, terminateSession: Bool) {
        guard let index = sessions.firstIndex(where: { $0.id == id }) else { return }
        let removed = sessions.remove(at: index)
        removed.onChange = nil
        removed.onExited = nil
        if terminateSession {
            removed.terminate()
        }

        if activeTabID == id {
            if sessions.isEmpty {
                activeTabID = nil
            } else {
                let nextIndex = min(index, sessions.count - 1)
                activeTabID = sessions[nextIndex].id
            }
        }

        onChange?()
        if sessions.isEmpty {
            onLastTabClosed?()
        }
    }
}
