import Darwin
import Foundation

/// Single source of truth for open terminal/agent tabs, active selection, and Hook event routing.
@MainActor
public final class TabStore {
    public typealias SessionFactory = @MainActor (TabLaunchProfile) -> any TabSessionProviding

    public private(set) var sessions: [any TabSessionProviding] = []
    public private(set) var activeTabID: UUID?

    public var onChange: (() -> Void)?
    public var onLastTabClosed: (() -> Void)?

    private let sessionFactory: SessionFactory
    private let settings: MewtySettings
    private var sleepAssertionActivity: NSObjectProtocol?

    public init(
        settings: MewtySettings = .shared,
        sessionFactory: @escaping SessionFactory = { profile in
            TerminalSession(profile: profile)
        }
    ) {
        self.settings = settings
        self.sessionFactory = sessionFactory
    }

    public convenience init(socketPath: String?, settings: MewtySettings = .shared) {
        self.init(settings: settings, sessionFactory: { profile in
            TerminalSession(profile: profile, socketPath: socketPath)
        })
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
                projectName: session.projectName,
                workingDirectory: session.workingDirectory,
                gitBranch: session.gitBranch,
                agentKind: session.agentKind,
                status: session.status,
                ttyName: session.ttyName,
                foregroundPid: session.foregroundPid,
                trackedAgentPID: session.trackedAgentPID,
                sessionID: session.sessionID,
                transcriptPath: session.transcriptPath,
                promptHistory: session.promptHistory,
                latestNotification: session.latestNotification,
                hasUnreadNotification: session.hasUnreadNotification,
                subagents: session.subagents,
                isSubagentTreeExpanded: session.isSubagentTreeExpanded,
                isActive: session.id == activeTabID
            )
        }
    }

    /// Number of tabs currently needing user attention (waiting for input, unread alert, or waiting subagent).
    public var attentionCount: Int {
        sessions.reduce(into: 0) { count, session in
            let hasWaitingSubagent = session.subagents.contains { !$0.isFinished && $0.status == .waitingInput }
            if session.status == .waitingInput || session.hasUnreadNotification || hasWaitingSubagent {
                count += 1
            }
        }
    }

    @discardableResult
    public func createTab(profile: TabLaunchProfile = .shell()) -> any TabSessionProviding {
        var resolved = profile
        if resolved.workingDirectory == nil {
            switch settings.values.workingDirectoryMode {
            case .inheritActiveTab:
                resolved.workingDirectory = activeSession?.resolvedWorkingDirectory
            case .homeDirectory:
                resolved.workingDirectory = NSHomeDirectory()
            case .customPath:
                let custom = (settings.values.customWorkingDirectory as NSString).expandingTildeInPath
                resolved.workingDirectory = custom.isEmpty ? NSHomeDirectory() : custom
            }
        }

        let session = sessionFactory(resolved)
        session.onChange = { [weak self] _ in
            self?.syncSleepPrevention()
            self?.onChange?()
        }
        session.onExited = { [weak self] exitedSession in
            self?.removeSession(id: exitedSession.id, terminateSession: false)
        }

        sessions.append(session)
        activeTabID = session.id
        syncSelectionFlags()
        syncSleepPrevention()
        onChange?()
        return session
    }

    /// Launches every tab defined inside a saved Workspace Recipe.
    public func launchRecipe(_ recipe: MewtyRecipe) {
        for item in recipe.tabs {
            createTab(profile: item.makeLaunchProfile())
        }
    }

    /// Returns whether closing a single tab should prompt the user based on Otty's close rules.
    public func shouldConfirmClosing(session: any TabSessionProviding, ignoreIdleAgents: Bool) -> Bool {
        if session.status == .running {
            return true
        }
        if !ignoreIdleAgents && session.agentKind != .shell {
            return true
        }
        return false
    }

    /// Returns whether closing the window should warn the user based on Otty's close rules.
    public func hasActiveRunningSessions(ignoreIdleAgents: Bool) -> Bool {
        sessions.contains { shouldConfirmClosing(session: $0, ignoreIdleAgents: ignoreIdleAgents) }
    }

    /// Acquires or releases macOS `idleSystemSleepDisabled` activity whenever any tab is running
    /// and `Prevent Sleep While Processing` is enabled (zero polling).
    public func syncSleepPrevention() {
        let shouldPrevent = settings.values.preventSleepWhileProcessing
            && sessions.contains(where: { $0.status == .running })

        if shouldPrevent && sleepAssertionActivity == nil {
            sleepAssertionActivity = ProcessInfo.processInfo.beginActivity(
                options: [.idleSystemSleepDisabled],
                reason: "Mewty coding agent is processing"
            )
        } else if !shouldPrevent, let activity = sleepAssertionActivity {
            ProcessInfo.processInfo.endActivity(activity)
            sleepAssertionActivity = nil
        }
    }

    public func selectTab(id: UUID) {
        guard let target = sessions.first(where: { $0.id == id }) else { return }
        let wasActive = (activeTabID == id)
        activeTabID = id
        syncSelectionFlags()
        let hadUnread = target.hasUnreadNotification
        target.markNotificationsRead()
        if !wasActive || hadUnread {
            onChange?()
        }
    }

    @discardableResult
    public func jumpToPrompt(tabID: UUID, promptID: String) -> Bool {
        guard let target = sessions.first(where: { $0.id == tabID }) else { return false }
        if activeTabID != tabID {
            selectTab(id: tabID)
        }
        return target.jumpToPrompt(id: promptID)
    }

    /// 1-based index selection (`1...sessions.count`).
    public func selectTab(atOneBasedIndex index: Int) {
        guard index >= 1, index <= sessions.count else { return }
        selectTab(id: sessions[index - 1].id)
    }

    /// Selects the last open tab (Ghostty `super+9 = last_tab`).
    public func selectLastTab() {
        guard let last = sessions.last else { return }
        selectTab(id: last.id)
    }

    /// Ghostty-aligned `⌘1`–`⌘9` tab shortcut handler:
    /// `1...8` selects the exact 1-based tab slot; `9` jumps to the last tab (`last_tab`).
    public func selectTabShortcut(slot: Int) {
        if slot == 9 {
            selectLastTab()
        } else {
            selectTab(atOneBasedIndex: slot)
        }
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

    /// Jumps to the next tab currently waiting for user input (or hosting a waiting subagent) (`⌘⇧U`).
    @discardableResult
    public func selectNextWaitingTab() -> Bool {
        guard !sessions.isEmpty else { return false }
        let startIndex: Int
        if let activeTabID, let current = sessions.firstIndex(where: { $0.id == activeTabID }) {
            startIndex = (current + 1) % sessions.count
        } else {
            startIndex = 0
        }

        for offset in 0 ..< sessions.count {
            let candidate = sessions[(startIndex + offset) % sessions.count]
            let hasWaitingSubagent = candidate.subagents.contains { !$0.isFinished && $0.status == .waitingInput }
            if candidate.status == .waitingInput || hasWaitingSubagent {
                selectTab(id: candidate.id)
                return true
            }
        }
        return false
    }

    /// Routes a decoded Hook event to its owning tab using:
    /// 1. Exact `tab_id` match (O(1) via injected `MEWTY_TAB_ID`), or
    /// 2. Fallback match by `pid` (tracked agent / foreground process ancestry), or
    /// 3. Fallback match by `cwd` (preferring active tab and matching agent kind).
    @discardableResult
    public func handleHookEvent(_ event: HookEvent) -> UUID? {
        guard let target = resolveTargetSession(for: event) else {
            return nil
        }
        target.applyHookEvent(event)
        return target.id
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

    /// Expands or collapses the active tab's subagent tree (`⌘⇧E`).
    public func toggleActiveSubagentTree() {
        guard let activeTabID else { return }
        toggleSubagentTree(for: activeTabID)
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
        syncSleepPrevention()
        onChange?()
    }

    // MARK: - Private Routing Helpers

    private func resolveTargetSession(for event: HookEvent) -> (any TabSessionProviding)? {
        if let tabID = event.tabID {
            return sessions.first { $0.id == tabID }
        }

        if let pid = event.pid, pid > 1 {
            if let direct = sessions.first(where: { $0.trackedAgentPID == pid || $0.foregroundPid == pid }) {
                return direct
            }
            if let ancestorMatch = sessions.first(where: { session in
                if let tracked = session.trackedAgentPID, ProcessInspector.isDescendant(pid: pid, of: tracked) {
                    return true
                }
                if let fg = session.foregroundPid, ProcessInspector.isDescendant(pid: pid, of: fg) {
                    return true
                }
                return false
            }) {
                return ancestorMatch
            }
        }

        if let rawCwd = event.cwd, !rawCwd.isEmpty {
            let normalizedCwd = Self.normalizePath(rawCwd)
            let cwdMatches = sessions.filter {
                Self.normalizePath($0.workingDirectory) == normalizedCwd
                    || Self.normalizePath($0.resolvedWorkingDirectory) == normalizedCwd
            }
            if !cwdMatches.isEmpty {
                if let eventAgent = event.agent,
                   let agentAndActive = cwdMatches.first(where: { $0.agentKind == eventAgent && $0.id == activeTabID }) {
                    return agentAndActive
                }
                if let eventAgent = event.agent,
                   let agentMatch = cwdMatches.first(where: { $0.agentKind == eventAgent }) {
                    return agentMatch
                }
                if let activeMatch = cwdMatches.first(where: { $0.id == activeTabID }) {
                    return activeMatch
                }
                return cwdMatches.first
            }
        }

        return nil
    }

    private static func normalizePath(_ path: String) -> String {
        var normalized = path
        while normalized.count > 1 && normalized.hasSuffix("/") {
            normalized.removeLast()
        }
        return normalized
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
        syncSelectionFlags()

        syncSleepPrevention()
        onChange?()
        if sessions.isEmpty {
            onLastTabClosed?()
        }
    }

    private func syncSelectionFlags() {
        for session in sessions {
            session.isTabSelected = (session.id == activeTabID)
        }
    }
}
