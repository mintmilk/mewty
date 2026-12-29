import AppKit
import Foundation

/// Granular scope describing what changed inside `TabStore`, enabling UI controllers
/// to skip unnecessary terminal stage re-syncs on metadata-only or subagent updates.
public enum TabStoreChangeScope: Equatable, Sendable {
    case structural
    case activeSelection
    case tabMetadata
    case subagents
}

/// Lock-protected power assertion guard so `idleSystemSleepDisabled` is always released
/// safely from `deinit` under Swift 6 strict concurrency without leaking IOPM assertions.
private final class SleepAssertionGuard: @unchecked Sendable {
    private let lock = NSLock()
    private var activity: NSObjectProtocol?

    var isActive: Bool {
        lock.lock()
        defer { lock.unlock() }
        return activity != nil
    }

    func setActive(_ active: Bool, reason: String) {
        lock.lock()
        defer { lock.unlock() }
        if active && activity == nil {
            activity = ProcessInfo.processInfo.beginActivity(
                options: [.idleSystemSleepDisabled],
                reason: reason
            )
        } else if !active, let existing = activity {
            ProcessInfo.processInfo.endActivity(existing)
            activity = nil
        }
    }

    func release() {
        lock.lock()
        let existing = activity
        activity = nil
        lock.unlock()
        if let existing {
            ProcessInfo.processInfo.endActivity(existing)
        }
    }

    deinit {
        release()
    }
}

/// Single source of truth for open terminal/agent tabs, active selection, subagent click
/// navigation, and power assertion hygiene.
@MainActor
public final class TabStore {
    public typealias SessionFactory = @MainActor (TabLaunchProfile) -> any TabSessionProviding

    public private(set) var sessions: [any TabSessionProviding] = []
    public private(set) var activeTabID: UUID?
    public private(set) var groups: [TabGroup] = []

    private var selectedSubagent: (tabID: UUID, subagentID: String)?
    private var groupIDByTab: [UUID: UUID] = [:]
    private var customTitleOverrides: [UUID: String] = [:]
    private var isMutatingSessionMetadata = false

    /// Currently highlighted subagent ID for the active tab (cleared when switching tabs or
    /// clicking a main tab row directly).
    public var selectedSubagentID: String? {
        guard let activeTabID,
              let selectedSubagent,
              selectedSubagent.tabID == activeTabID
        else { return nil }
        return selectedSubagent.subagentID
    }

    public weak var sessionPresenter: (any TerminalSessionPresenter)? {
        didSet {
            for session in terminalSessions {
                session.presenter = sessionPresenter
            }
        }
    }

    public var onScopedChange: ((TabStoreChangeScope) -> Void)?
    public var onLastTabClosed: (() -> Void)?

    private let customSessionFactory: SessionFactory?
    private let settings: MewtySettings
    private let runtimeOverride: GhosttyRuntime?
    private let sleepAssertion = SleepAssertionGuard()
    private nonisolated(unsafe) var settingsObserver: (any NSObjectProtocol)?

    /// Exposes current macOS sleep-prevention assertion state for unit tests.
    public var isPreventingSleepForTesting: Bool {
        sleepAssertion.isActive
    }

    public init(
        settings: MewtySettings = .shared,
        runtime: GhosttyRuntime? = nil,
        sessionPresenter: (any TerminalSessionPresenter)? = nil,
        sessionFactory: SessionFactory? = nil
    ) {
        self.settings = settings
        self.runtimeOverride = runtime
        self.sessionPresenter = sessionPresenter
        self.customSessionFactory = sessionFactory

        self.settingsObserver = NotificationCenter.default.addObserver(
            forName: .mewtySettingsDidChange,
            object: settings,
            queue: nil
        ) { [weak self] _ in
            guard let store = self else { return }
            if Thread.isMainThread {
                MainActor.assumeIsolated {
                    store.handleSettingsDidChange()
                }
            } else {
                Task { @MainActor [weak store] in
                    store?.handleSettingsDidChange()
                }
            }
        }
    }

    deinit {
        if let observer = settingsObserver {
            NotificationCenter.default.removeObserver(observer)
            settingsObserver = nil
        }
        sleepAssertion.release()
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

    /// Lightweight single-tab snapshot for callers that only inspect the active tab.
    public var activeSnapshot: TabSnapshot? {
        guard let session = activeSession else { return nil }
        return makeSnapshot(for: session, isActive: true)
    }

    public var snapshots: [TabSnapshot] {
        let groupsByID = Dictionary(uniqueKeysWithValues: groups.map { ($0.id, $0) })
        return sessions.map { session in
            makeSnapshot(for: session, isActive: session.id == activeTabID, groupsByID: groupsByID)
        }
    }

    private func makeSnapshot(
        for session: any TabSessionProviding,
        isActive: Bool,
        groupsByID: [UUID: TabGroup]? = nil
    ) -> TabSnapshot {
        let customTitle = customTitleOverrides[session.id] ?? session.customTitle
        let resolvedDisplayTitle = customTitle ?? session.displayTitle
        let activeSubagentID: String? = (isActive && selectedSubagent?.tabID == session.id)
            ? selectedSubagent?.subagentID
            : nil
        let resolvedGroup: TabGroup? = groupIDByTab[session.id].flatMap { gid in
            groupsByID?[gid] ?? groups.first(where: { $0.id == gid })
        }
        return TabSnapshot(
            id: session.id,
            displayTitle: resolvedDisplayTitle,
            customTitle: customTitle,
            agentTitle: session.agentTitle,
            projectName: session.projectName,
            workingDirectory: session.workingDirectory,
            gitBranch: session.gitBranch,
            agentKind: session.agentKind,
            status: session.status,
            ttyName: session.ttyName,
            foregroundPID: session.foregroundPID,
            trackedAgentPID: session.trackedAgentPID,
            sessionID: session.sessionID,
            transcriptPath: session.transcriptPath,
            promptHistory: session.promptHistory,
            latestNotification: session.latestNotification,
            hasUnreadNotification: session.hasUnreadNotification,
            hasCompletedTurn: session.hasCompletedTurn,
            subagents: session.subagents,
            isSubagentTreeExpanded: session.isSubagentTreeExpanded,
            selectedSubagentID: activeSubagentID,
            group: resolvedGroup,
            isActive: isActive
        )
    }

    /// Returns the effective display title for a session, honoring user renames.
    public func displayTitle(for session: any TabSessionProviding) -> String {
        customTitleOverrides[session.id] ?? session.displayTitle
    }

    /// Returns the live working directory path for copying to the clipboard (`resolvedWorkingDirectory`
    /// with fallback to cached `workingDirectory`), preserving legitimate leading/trailing spaces.
    public func workingDirectoryForCopy(tabID: UUID) -> String? {
        guard let session = sessions.first(where: { $0.id == tabID }) else { return nil }
        let resolved = session.resolvedWorkingDirectory.trimmingCharacters(in: .newlines)
        if !resolved.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return resolved
        }
        let fallback = session.workingDirectory.trimmingCharacters(in: .newlines)
        return fallback.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : fallback
    }

    public static func sessionNeedsAttention(_ session: any TabSessionProviding) -> Bool {
        TabAttention.isNeeded(
            status: session.status,
            hasUnreadNotification: session.hasUnreadNotification,
            subagents: session.subagents
        )
    }

    /// Number of tabs currently needing user attention (waiting for input, unread alert, or waiting/errored subagent).
    public var attentionCount: Int {
        attentionCount(excludingActiveTab: false)
    }

    /// Number of tabs needing attention, optionally excluding the actively viewed tab when
    /// the application is frontmost so the Dock badge does not linger while staring at that tab.
    public func attentionCount(excludingActiveTab: Bool) -> Int {
        sessions.reduce(into: 0) { count, session in
            if excludingActiveTab && session.id == activeTabID {
                return
            }
            if Self.sessionNeedsAttention(session) {
                count += 1
            }
        }
    }

    /// Returns canonical transcript paths already bound to other open tabs so transcript
    /// discovery never steals a transcript owned by another tab.
    public func claimedTranscriptPaths(excludingTabID: UUID) -> Set<String> {
        var claimed = Set<String>()
        for session in sessions where session.id != excludingTabID {
            if let path = session.transcriptPath, !path.isEmpty {
                let canonical = PathUtils.canonicalPath(path)
                if !canonical.isEmpty {
                    claimed.insert(canonical)
                }
            }
        }
        return claimed
    }

    @discardableResult
    public func createTab(profile: TabLaunchProfile = .shell()) -> any TabSessionProviding {
        let inheritedCwd = resolveInheritedWorkingDirectory()
        let joiningGroupID: UUID? = (profile.workingDirectory == nil)
            ? activeTabID.flatMap { groupIDByTab[$0] }
            : nil
        return createTabInternal(
            profile: profile,
            inheritedWorkingDirectory: inheritedCwd,
            joiningGroupID: joiningGroupID,
            notify: true
        )
    }

    private func resolveInheritedWorkingDirectory() -> String? {
        switch settings.values.workingDirectoryMode {
        case .inheritActiveTab:
            return activeSession?.resolvedWorkingDirectory
        case .homeDirectory:
            return NSHomeDirectory()
        case .customPath:
            let custom = PathUtils.expandTilde(settings.values.customWorkingDirectory)
            return custom.isEmpty ? NSHomeDirectory() : custom
        }
    }

    @discardableResult
    private func createTabInternal(
        profile: TabLaunchProfile,
        inheritedWorkingDirectory: String?,
        joiningGroupID: UUID? = nil,
        notify: Bool
    ) -> any TabSessionProviding {
        var resolved = profile
        if let explicitDir = resolved.workingDirectory {
            let expanded = PathUtils.expandTilde(explicitDir)
            resolved.workingDirectory = expanded.isEmpty ? nil : expanded
        }
        if resolved.workingDirectory == nil {
            resolved.workingDirectory = inheritedWorkingDirectory
        }

        let session: any TabSessionProviding
        if let customSessionFactory {
            session = customSessionFactory(resolved)
            if let term = session as? TerminalSession {
                if term.presenter == nil {
                    term.presenter = sessionPresenter
                }
                if term.claimedTranscriptPathsProvider == nil {
                    term.claimedTranscriptPathsProvider = { [weak self] excludingID in
                        self?.claimedTranscriptPaths(excludingTabID: excludingID) ?? []
                    }
                }
            }
        } else {
            session = TerminalSession(
                profile: resolved,
                runtime: runtimeOverride ?? .shared,
                settings: settings,
                presenter: sessionPresenter,
                claimedTranscriptPathsProvider: { [weak self] excludingID in
                    self?.claimedTranscriptPaths(excludingTabID: excludingID) ?? []
                }
            )
        }

        session.onChange = { [weak self] _ in
            guard let self, !self.isMutatingSessionMetadata else { return }
            self.syncSleepPrevention()
            self.emitChange(.tabMetadata)
        }
        session.onExited = { [weak self] exitedSession in
            self?.removeSessions(ids: [exitedSession.id], terminate: false)
        }

        if let gid = joiningGroupID,
           groups.contains(where: { $0.id == gid }),
           let lastMemberIndex = sessions.lastIndex(where: { groupIDByTab[$0.id] == gid })
        {
            sessions.insert(session, at: lastMemberIndex + 1)
            groupIDByTab[session.id] = gid
        } else {
            sessions.append(session)
        }
        activeTabID = session.id
        selectedSubagent = nil
        _ = expandGroupContaining(tabID: session.id)
        if notify {
            syncSelectionFlags()
            syncSleepPrevention()
            emitChange(.structural)
        }
        return session
    }

    /// Launches a batch of tab profiles with a single coalesced UI update & sleep-assertion sync,
    /// capturing the prior active working directory once so earlier profiles do not pollute later ones.
    public func launchProfiles(_ profiles: [TabLaunchProfile]) {
        guard !profiles.isEmpty else { return }
        let inheritedCwd = resolveInheritedWorkingDirectory()
        for profile in profiles {
            _ = createTabInternal(profile: profile, inheritedWorkingDirectory: inheritedCwd, notify: false)
        }
        syncSelectionFlags()
        syncSleepPrevention()
        emitChange(.structural)
    }

    /// Launches every tab defined inside a saved Workspace Recipe as a single coalesced batch.
    public func launchRecipe(_ recipe: MewtyRecipe) {
        launchProfiles(recipe.tabs.map { $0.makeLaunchProfile() })
    }

    /// Returns whether closing a single tab should prompt the user based on Mewty's close rules.
    public func shouldConfirmClosing(session: any TabSessionProviding, ignoreIdleAgents: Bool) -> Bool {
        guard !session.hasExited else { return false }
        if session.status == .running
            || session.status == .waitingInput
            || session.subagents.contains(where: \.isActive)
        {
            return true
        }
        if !ignoreIdleAgents && (session.agentKind != .shell || session.trackedAgentPID != nil) {
            return true
        }
        return false
    }

    /// Returns every open tab that requires user confirmation prior to closing the window or quitting.
    public func sessionsRequiringCloseConfirmation(ignoreIdleAgents: Bool) -> [any TabSessionProviding] {
        sessions.filter { shouldConfirmClosing(session: $0, ignoreIdleAgents: ignoreIdleAgents) }
    }

    /// Returns whether closing the window or quitting should warn the user based on Mewty's close rules.
    public func hasActiveRunningSessions(ignoreIdleAgents: Bool) -> Bool {
        !sessionsRequiringCloseConfirmation(ignoreIdleAgents: ignoreIdleAgents).isEmpty
    }

    /// Acquires or releases macOS `idleSystemSleepDisabled` activity whenever any tab or active
    /// background subagent is running and `Prevent Sleep While Processing` is enabled (zero polling).
    public func syncSleepPrevention() {
        let shouldPrevent = settings.values.preventSleepWhileProcessing
            && sessions.contains(where: { session in
                !session.hasExited
                    && (session.status == .running
                        || session.subagents.contains(where: { $0.state == .running }))
            })
        sleepAssertion.setActive(shouldPrevent, reason: "Mewty coding agent is processing")
    }

    private func handleSettingsDidChange() {
        syncSleepPrevention()
        for session in terminalSessions {
            session.syncTranscriptDiscoverySetting()
        }
    }

    public func selectTab(id: UUID) {
        guard let target = sessions.first(where: { $0.id == id }) else { return }
        let wasActive = (activeTabID == id)
        let hadSelectedSubagent = (selectedSubagent != nil)
        let groupExpanded = expandGroupContaining(tabID: id)
        activeTabID = id
        selectedSubagent = nil
        syncSelectionFlags()
        let hadUnread = target.hasUnreadNotification
        let neededAttention = Self.sessionNeedsAttention(target)
        target.markNotificationsRead(notify: false)
        let attentionChanged = neededAttention != Self.sessionNeedsAttention(target)
        if groupExpanded {
            emitChange(.structural)
        } else if !wasActive || hadUnread || attentionChanged || hadSelectedSubagent {
            emitChange(.activeSelection)
        }
    }

    @discardableResult
    public func jumpToPrompt(tabID: UUID, promptID: String) -> Bool {
        guard let target = sessions.first(where: { $0.id == tabID }) else { return false }
        if activeTabID != tabID {
            selectTab(id: tabID)
        } else if expandGroupContaining(tabID: tabID) {
            emitChange(.structural)
        }
        return target.jumpToPrompt(id: promptID)
    }

    /// L1 subagent click navigation: expands collapsed subagent tree if needed, activates `tabID`,
    /// records `selectedSubagentID` for visual feedback, emits a single change notification,
    /// and jumps scrollback to the subagent.
    @discardableResult
    public func jumpToSubagent(tabID: UUID, subagentID: String, expandTreeIfNeeded: Bool = false) -> Bool {
        guard let target = sessions.first(where: { $0.id == tabID }) else { return false }
        var expanded = expandGroupContaining(tabID: tabID)
        if expandTreeIfNeeded && !target.isSubagentTreeExpanded {
            target.setSubagentTreeExpanded(true, notify: false)
            expanded = true
        }
        activeTabID = tabID
        selectedSubagent = (tabID, subagentID)
        syncSelectionFlags()
        target.markNotificationsRead(notify: false)
        emitChange(expanded ? .structural : .activeSelection)
        return target.jumpToSubagent(id: subagentID)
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

    /// Jumps to the next tab that needs the user (`⌘⇧U`): every tab counted by the Dock badge is reachable.
    @discardableResult
    public func selectNextWaitingTab() -> Bool {
        guard !sessions.isEmpty else { return false }
        let startIndex: Int
        if let activeTabID, let current = sessions.firstIndex(where: { $0.id == activeTabID }) {
            startIndex = (current + 1) % sessions.count
        } else {
            startIndex = 0
        }

        // Prefer switching to another tab before falling back to the already-active one.
        var fallbackActiveMatch: UUID?
        for offset in 0 ..< sessions.count {
            let candidate = sessions[(startIndex + offset) % sessions.count]
            guard Self.sessionNeedsAttention(candidate) else { continue }
            if candidate.id == activeTabID {
                fallbackActiveMatch = candidate.id
                continue
            }
            selectTab(id: candidate.id)
            return true
        }
        if let fallbackActiveMatch {
            selectTab(id: fallbackActiveMatch)
            return true
        }
        return false
    }

    public func closeActiveTab() {
        guard let activeTabID else { return }
        closeTab(id: activeTabID)
    }

    public func closeTab(id: UUID) {
        removeSessions(ids: [id], terminate: true)
    }

    /// Closes multiple tabs in one coalesced structural update.
    public func closeTabs(ids: [UUID]) {
        removeSessions(ids: ids, terminate: true)
    }

    /// Sets or clears a custom user-defined title for a tab.
    /// Passing `nil` or whitespace restores dynamic auto-titling.
    public func renameTab(id: UUID, title: String?) {
        guard let session = sessions.first(where: { $0.id == id }) else { return }
        let resolved = StringSanitizers.sanitizedSingleLineName(title)
        let previousEffective = customTitleOverrides[id] ?? session.customTitle
        guard previousEffective != resolved else { return }

        isMutatingSessionMetadata = true
        session.setCustomTitle(resolved)
        isMutatingSessionMetadata = false

        // Keep an override fallback only for stub sessions whose `setCustomTitle` is a no-op.
        if session.customTitle == resolved {
            customTitleOverrides.removeValue(forKey: id)
        } else if let resolved {
            customTitleOverrides[id] = resolved
        } else {
            customTitleOverrides.removeValue(forKey: id)
        }

        emitChange(.tabMetadata)
    }

    // MARK: - Tab Groups

    /// Returns the group owning `tabID`, if any.
    public func group(forTabID tabID: UUID) -> TabGroup? {
        guard let gid = groupIDByTab[tabID] else { return nil }
        return groups.first { $0.id == gid }
    }

    /// Returns member tab IDs belonging to `groupID` in `sessions` order.
    public func tabIDs(inGroup groupID: UUID) -> [UUID] {
        sessions.compactMap { groupIDByTab[$0.id] == groupID ? $0.id : nil }
    }

    /// Creates a new group for `tabID` using its `projectName` (with case-insensitive duplicate
    /// suffixing like `mewty 2`) and the next unused cool color (`blue` -> `violet` -> `teal` -> `pink`,
    /// cycling when all four are in use; `gray` is never auto-assigned).
    /// If `tabID` was already in another group, it is removed from that group first.
    @discardableResult
    public func createGroup(forTabID tabID: UUID) -> TabGroup? {
        guard let session = sessions.first(where: { $0.id == tabID }) else { return nil }
        if groupIDByTab[tabID] != nil {
            detachTabFromGroupInternal(tabID: tabID)
        }

        let name = nextDefaultGroupName(for: session)
        let color = nextAutoGroupColor()
        let group = TabGroup(name: name, color: color, isCollapsed: false)
        groups.append(group)
        groupIDByTab[tabID] = group.id

        reconcileGroupOrderingAndPrune()
        emitChange(.structural)
        return groups.first { $0.id == group.id }
    }

    /// Moves `tabID` right after the last member of `groupID`.
    /// Expands `groupID` only if it was collapsed and `tabID` is the currently active tab.
    public func moveTabToGroup(tabID: UUID, groupID: UUID) {
        guard let currentIndex = sessions.firstIndex(where: { $0.id == tabID }),
              groups.contains(where: { $0.id == groupID }),
              groupIDByTab[tabID] != groupID
        else { return }

        let session = sessions.remove(at: currentIndex)
        if let lastMemberIndex = sessions.lastIndex(where: { groupIDByTab[$0.id] == groupID }) {
            sessions.insert(session, at: lastMemberIndex + 1)
        } else {
            sessions.insert(session, at: min(currentIndex, sessions.count))
        }
        groupIDByTab[tabID] = groupID

        if tabID == activeTabID {
            _ = expandGroupContaining(tabID: tabID)
        }

        reconcileGroupOrderingAndPrune()
        emitChange(.structural)
    }

    /// Removes `tabID` from its group and places it immediately after that group's remaining members.
    public func removeTabFromGroup(tabID: UUID) {
        guard detachTabFromGroupInternal(tabID: tabID) else { return }
        emitChange(.structural)
    }

    /// Dissolves a group without closing or reordering any tabs.
    public func ungroup(id: UUID) {
        guard groups.contains(where: { $0.id == id }) else { return }
        for (tabID, gid) in groupIDByTab where gid == id {
            groupIDByTab.removeValue(forKey: tabID)
        }
        groups.removeAll { $0.id == id }
        emitChange(.structural)
    }

    /// Toggles collapsed/expanded state of `id` without altering `activeTabID`.
    public func toggleGroupCollapsed(id: UUID) {
        guard let index = groups.firstIndex(where: { $0.id == id }) else { return }
        groups[index].isCollapsed.toggle()
        emitChange(.structural)
    }

    /// Explicitly sets collapsed/expanded state of `id`.
    public func setGroupCollapsed(id: UUID, collapsed: Bool) {
        guard let index = groups.firstIndex(where: { $0.id == id }),
              groups[index].isCollapsed != collapsed
        else { return }
        groups[index].isCollapsed = collapsed
        emitChange(.structural)
    }

    /// Renames a group; empty or whitespace-only names keep the existing name.
    public func renameGroup(id: UUID, name: String) {
        guard let index = groups.firstIndex(where: { $0.id == id }),
              let resolved = StringSanitizers.sanitizedSingleLineName(name),
              groups[index].name != resolved
        else { return }
        groups[index].name = resolved
        emitChange(.tabMetadata)
    }

    /// Changes the color of a group.
    public func setGroupColor(id: UUID, color: TabGroupColor) {
        guard let index = groups.firstIndex(where: { $0.id == id }),
              groups[index].color != color
        else { return }
        groups[index].color = color
        emitChange(.tabMetadata)
    }

    public func toggleSubagentTree(for id: UUID) {
        guard let session = sessions.first(where: { $0.id == id }) else { return }
        session.setSubagentTreeExpanded(!session.isSubagentTreeExpanded, notify: false)
        emitChange(.subagents)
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
        selectedSubagent = nil
        groups.removeAll()
        groupIDByTab.removeAll()
        customTitleOverrides.removeAll()
        for session in all {
            session.onChange = nil
            session.onExited = nil
            session.terminate()
        }
        syncSleepPrevention()
        emitChange(.structural)
    }

    // MARK: - Internal Helpers

    private func removeSessions(ids: [UUID], terminate: Bool) {
        let targetIDs = Set(ids)
        guard !targetIDs.isEmpty else { return }
        guard sessions.contains(where: { targetIDs.contains($0.id) }) else { return }

        let activeIndexBeforeRemoval = activeTabID.flatMap { activeID in
            sessions.firstIndex(where: { $0.id == activeID })
        }
        let activeWasRemoved = activeTabID.map { targetIDs.contains($0) } ?? false

        // Count how many removed tabs preceded the active tab so fallback lands on its direct neighbor.
        let removedBeforeActive: Int = if let activeIndexBeforeRemoval {
            sessions.prefix(activeIndexBeforeRemoval).reduce(into: 0) { count, session in
                if targetIDs.contains(session.id) { count += 1 }
            }
        } else {
            0
        }

        var removedSessions: [any TabSessionProviding] = []
        removedSessions.reserveCapacity(targetIDs.count)

        sessions.removeAll { session in
            guard targetIDs.contains(session.id) else { return false }
            removedSessions.append(session)
            return true
        }

        for removed in removedSessions {
            if selectedSubagent?.tabID == removed.id {
                selectedSubagent = nil
            }
            groupIDByTab.removeValue(forKey: removed.id)
            customTitleOverrides.removeValue(forKey: removed.id)
            removed.onChange = nil
            removed.onExited = nil
            if terminate {
                removed.terminate()
            }
        }

        reconcileGroupOrderingAndPrune()

        if activeWasRemoved {
            selectedSubagent = nil
            if sessions.isEmpty {
                activeTabID = nil
            } else {
                let targetIndex = max(0, (activeIndexBeforeRemoval ?? 0) - removedBeforeActive)
                let nextActive = sessions[min(targetIndex, sessions.count - 1)]
                activeTabID = nextActive.id
                _ = expandGroupContaining(tabID: nextActive.id)
                if NSApp?.isActive ?? false {
                    nextActive.markNotificationsRead(notify: false)
                }
            }
        }

        syncSelectionFlags()
        syncSleepPrevention()
        emitChange(.structural)
        if sessions.isEmpty {
            onLastTabClosed?()
        }
    }

    @discardableResult
    private func detachTabFromGroupInternal(tabID: UUID) -> Bool {
        guard let oldGroupID = groupIDByTab.removeValue(forKey: tabID),
              let currentIndex = sessions.firstIndex(where: { $0.id == tabID })
        else { return false }

        if sessions.contains(where: { groupIDByTab[$0.id] == oldGroupID }) {
            let session = sessions.remove(at: currentIndex)
            if let lastRemainingIndex = sessions.lastIndex(where: { groupIDByTab[$0.id] == oldGroupID }) {
                sessions.insert(session, at: lastRemainingIndex + 1)
            } else {
                sessions.insert(session, at: min(currentIndex, sessions.count))
            }
        }
        reconcileGroupOrderingAndPrune()
        return true
    }

    private func nextDefaultGroupName(for session: any TabSessionProviding) -> String {
        let base = StringSanitizers.sanitizedSingleLineName(session.projectName)
            ?? StringSanitizers.sanitizedSingleLineName(session.displayTitle)
            ?? "Group"
        let existingLower = Set(groups.map { $0.name.lowercased() })
        if !existingLower.contains(base.lowercased()) {
            return base
        }
        var suffix = 2
        var candidate = "\(base) \(suffix)"
        while existingLower.contains(candidate.lowercased()) {
            suffix += 1
            candidate = "\(base) \(suffix)"
        }
        return candidate
    }

    private func nextAutoGroupColor() -> TabGroupColor {
        let candidates = TabGroupColor.autoAssignable
        var counts: [TabGroupColor: Int] = [:]
        for group in groups where candidates.contains(group.color) {
            counts[group.color, default: 0] += 1
        }
        let minCount = candidates.map { counts[$0, default: 0] }.min() ?? 0
        return candidates.first { counts[$0, default: 0] == minCount } ?? .blue
    }

    /// Enforces group invariants in one linear pass:
    /// 1. Same-group tabs remain strictly contiguous in `sessions` preserving relative order.
    /// 2. Empty groups with zero members are automatically pruned.
    /// 3. `groups` order mirrors top-to-bottom first-appearance order in `sessions`.
    private func reconcileGroupOrderingAndPrune() {
        guard !groups.isEmpty else {
            groupIDByTab.removeAll()
            return
        }

        let groupsByID = Dictionary(uniqueKeysWithValues: groups.map { ($0.id, $0) })
        var orderedSessions: [any TabSessionProviding] = []
        orderedSessions.reserveCapacity(sessions.count)
        var placedGroupIDs = Set<UUID>()
        var orderedGroups: [TabGroup] = []

        for session in sessions {
            if let gid = groupIDByTab[session.id], let group = groupsByID[gid] {
                guard placedGroupIDs.insert(gid).inserted else { continue }
                orderedGroups.append(group)
                for member in sessions where groupIDByTab[member.id] == gid {
                    orderedSessions.append(member)
                }
            } else {
                groupIDByTab.removeValue(forKey: session.id)
                orderedSessions.append(session)
            }
        }

        sessions = orderedSessions
        groups = orderedGroups
    }

    @discardableResult
    private func expandGroupContaining(tabID: UUID) -> Bool {
        guard let gid = groupIDByTab[tabID],
              let idx = groups.firstIndex(where: { $0.id == gid }),
              groups[idx].isCollapsed
        else { return false }
        groups[idx].isCollapsed = false
        return true
    }

    private func syncSelectionFlags() {
        for session in sessions {
            session.isTabSelected = (session.id == activeTabID)
        }
    }

    private func emitChange(_ scope: TabStoreChangeScope) {
        onScopedChange?(scope)
    }
}
