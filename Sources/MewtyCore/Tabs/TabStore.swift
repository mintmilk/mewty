import AppKit
import Foundation

/// Granular scope describing what changed inside `TabStore`, enabling UI controllers
/// to skip unnecessary terminal stage or details re-syncs when only a background tab updated.
public enum TabStoreChangeScope: Equatable, Sendable {
    case structural
    case activeSelection
    case tabMetadata(tabID: UUID? = nil)
    case subagents(tabID: UUID? = nil)

    public var affectedTabID: UUID? {
        switch self {
        case .structural, .activeSelection: nil
        case let .tabMetadata(tabID), let .subagents(tabID): tabID
        }
    }
}

/// Exact destination for dragging a tab in the sidebar, supporting intra-group reorder,
/// moving into or across groups at a specific member slot, and detaching to top-level.
public enum TabDropTarget: Equatable, Sendable {
    /// Ungrouped top-level slot indexed among top-level blocks remaining after removing the dragged tab.
    case topLevel(index: Int)
    /// Inside an existing group at a member slot indexed among that group's remaining members.
    case inGroup(groupID: UUID, index: Int)
}

/// Holds a power assertion while an agent is processing and always releases it in `deinit`.
/// Used exclusively on the main actor, so no lock is required.
@MainActor
private final class SleepAssertionGuard {
    private nonisolated(unsafe) var activity: NSObjectProtocol?

    var isActive: Bool {
        activity != nil
    }

    func setActive(_ active: Bool, reason: String) {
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

    nonisolated func release() {
        if let existing = activity {
            activity = nil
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
    private var lastAutoDiscoverTranscriptPrompts: Bool
    private nonisolated(unsafe) var settingsObserver: (any NSObjectProtocol)?

    public var isPreventingSleep: Bool {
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
        self.lastAutoDiscoverTranscriptPrompts = settings.values.autoDiscoverTranscriptPrompts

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

    /// Lightweight single-tab snapshot for scoped background-tab updates.
    public func snapshot(forTabID id: UUID) -> TabSnapshot? {
        guard let session = sessions.first(where: { $0.id == id }) else { return nil }
        return makeSnapshot(for: session, isActive: session.id == activeTabID)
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
        let activeSubagentID: String? = (isActive && selectedSubagent?.tabID == session.id)
            ? selectedSubagent?.subagentID
            : nil
        let resolvedGroup: TabGroup? = groupIDByTab[session.id].flatMap { gid in
            groupsByID?[gid] ?? groups.first(where: { $0.id == gid })
        }
        return TabSnapshot(
            id: session.id,
            displayTitle: session.displayTitle,
            customTitle: session.customTitle,
            agentTitle: session.agentTitle,
            projectName: session.projectName,
            workingDirectory: session.workingDirectory,
            gitBranch: session.gitBranch,
            agentKind: session.agentKind,
            sshConnection: session.sshConnection,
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
            activeBackgroundTasks: session.activeBackgroundTasks,
            isSubagentTreeExpanded: session.isSubagentTreeExpanded,
            selectedSubagentID: activeSubagentID,
            group: resolvedGroup,
            isActive: isActive
        )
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

    /// Unified attention evaluation for a session (`TabAttention` single source of truth).
    public static func sessionAttention(_ session: any TabSessionProviding) -> TabAttentionState? {
        TabAttention.evaluate(
            status: session.status,
            latestNotification: session.latestNotification,
            hasUnreadNotification: session.hasUnreadNotification,
            subagents: session.subagents
        )
    }

    public static func sessionNeedsAttention(_ session: any TabSessionProviding) -> Bool {
        sessionAttention(session) != nil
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
        guard settings.values.autoDiscoverTranscriptPrompts else { return [] }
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

        session.onChange = { [weak self] changedSession in
            guard let self else { return }
            if let sel = self.selectedSubagent,
               sel.tabID == changedSession.id,
               !changedSession.subagents.contains(where: { $0.id == sel.subagentID })
            {
                self.selectedSubagent = nil
            }
            self.syncSleepPrevention()
            self.emitChange(.tabMetadata(tabID: changedSession.id))
        }
        session.onExited = { [weak self] exitedSession in
            self?.removeSession(id: exitedSession.id, terminate: false)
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

    /// Returns whether closing a single tab should prompt the user based on Mewty's close rules.
    public func shouldConfirmClosing(session: any TabSessionProviding, ignoreIdleAgents: Bool) -> Bool {
        guard !session.hasExited else { return false }
        if session.status == .running
            || session.status == .waitingInput
            || session.subagents.contains(where: \.isActive)
            || !session.activeBackgroundTasks.isEmpty
        {
            return true
        }
        if session.agentKind != .shell || session.trackedAgentPID != nil {
            return !ignoreIdleAgents
        }
        return session.foregroundPID.map(ProcessInspector.hasForegroundJob) ?? false
    }

    /// Returns every open tab that requires user confirmation prior to closing the window or quitting.
    public func sessionsRequiringCloseConfirmation(ignoreIdleAgents: Bool) -> [any TabSessionProviding] {
        sessions.filter { shouldConfirmClosing(session: $0, ignoreIdleAgents: ignoreIdleAgents) }
    }

    /// Acquires or releases macOS `idleSystemSleepDisabled` activity whenever any tab or active
    /// background subagent is running and `Prevent Sleep While Processing` is enabled (zero polling).
    public func syncSleepPrevention() {
        let shouldPrevent = settings.values.preventSleepWhileProcessing
            && sessions.contains(where: { session in
                !session.hasExited
                    && (session.status == .running
                        || session.subagents.contains(where: { $0.state == .running })
                        || !session.activeBackgroundTasks.isEmpty)
            })
        sleepAssertion.setActive(shouldPrevent, reason: "Mewty coding agent is processing")
    }

    private func handleSettingsDidChange() {
        let nextTrackTranscripts = settings.values.autoDiscoverTranscriptPrompts
        let trackSettingChanged = (nextTrackTranscripts != lastAutoDiscoverTranscriptPrompts)
        var didChangeState = false

        if trackSettingChanged {
            lastAutoDiscoverTranscriptPrompts = nextTrackTranscripts
            for session in terminalSessions {
                if session.syncTranscriptDiscoverySetting(notify: false) {
                    didChangeState = true
                }
            }
            if !nextTrackTranscripts && selectedSubagent != nil {
                selectedSubagent = nil
                didChangeState = true
            }
        }

        // Commit updated state first, then synchronize power assertions, Dock badge, and views.
        syncSleepPrevention()
        if didChangeState {
            emitChange(.tabMetadata(tabID: nil))
        }
    }

    public func selectTab(id: UUID) {
        selectTab(id: id, markRead: true)
    }

    /// Activates `id`, expanding any collapsed group first. Pass `markRead: false` when the caller
    /// wants to locate/reveal the tab in the UI before acknowledging unread state.
    public func selectTab(id: UUID, markRead: Bool) {
        guard let target = sessions.first(where: { $0.id == id }) else { return }
        let wasActive = (activeTabID == id)
        let hadSelectedSubagent = (selectedSubagent != nil)
        let groupExpanded = expandGroupContaining(tabID: id)
        activeTabID = id
        selectedSubagent = nil
        syncSelectionFlags()
        let attentionChanged = markRead && target.markNotificationsRead(notify: false)
        if groupExpanded {
            emitChange(.structural)
        } else if !wasActive || attentionChanged || hadSelectedSubagent {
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

    /// L1 subagent click navigation: expands collapsed group & subagent tree if needed, activates
    /// `tabID`, records `selectedSubagentID` for visual feedback, optionally defers read ack so
    /// the UI can scroll the target into view BEFORE marking read, and jumps scrollback to the subagent.
    @discardableResult
    public func jumpToSubagent(
        tabID: UUID,
        subagentID: String,
        expandTreeIfNeeded: Bool = false,
        markRead: Bool = true
    ) -> Bool {
        guard let target = sessions.first(where: { $0.id == tabID }) else { return false }
        var expanded = expandGroupContaining(tabID: tabID)
        if expandTreeIfNeeded && !target.isSubagentTreeExpanded {
            target.setSubagentTreeExpanded(true, notify: false)
            expanded = true
        }
        activeTabID = tabID
        selectedSubagent = (tabID, subagentID)
        syncSelectionFlags()
        if markRead {
            target.markNotificationsRead(notify: false)
        }
        emitChange(expanded ? .structural : .activeSelection)
        return target.jumpToSubagent(id: subagentID)
    }

    /// Acknowledges read notifications on `tabID` (clearing unread completions and unseen finished
    /// subagent failures while leaving still-waiting items in attention/Inbox).
    public func acknowledgeTabRead(tabID: UUID) {
        guard let target = sessions.first(where: { $0.id == tabID }) else { return }
        if target.markNotificationsRead(notify: false) {
            emitChange(.tabMetadata(tabID: tabID))
        }
    }

    /// Target returned by `nextAttentionTarget()` so callers can locate, expand, and scroll to
    /// the exact tab & optional subagent before acknowledging read state.
    public struct AttentionTarget: Equatable, Sendable {
        public let tabID: UUID
        public let subagentID: String?
    }

    /// The tab that `⌘1`–`⌘9` go to, which is the one that shows the number.
    public func tabID(forShortcutSlot slot: Int) -> UUID? {
        sessions.indices.contains(slot - 1) ? sessions[slot - 1].id : nil
    }

    /// Resolves the next tab ID when cycling forward.
    public func nextTabID() -> UUID? {
        guard sessions.count > 1,
              let activeTabID,
              let currentIndex = sessions.firstIndex(where: { $0.id == activeTabID })
        else { return nil }
        return sessions[(currentIndex + 1) % sessions.count].id
    }

    /// Resolves the previous tab ID when cycling backward.
    public func previousTabID() -> UUID? {
        guard sessions.count > 1,
              let activeTabID,
              let currentIndex = sessions.firstIndex(where: { $0.id == activeTabID })
        else { return nil }
        return sessions[(currentIndex - 1 + sessions.count) % sessions.count].id
    }

    /// Computes the next attention target (`⌘⇧U`) ordered by `TabAttentionState.Priority`
    /// (main waiting > subagent intervention > unread) while cycling forward from the active tab
    /// within the same priority tier and preferring another tab before falling back to the active one.
    public func nextAttentionTarget() -> AttentionTarget? {
        guard !sessions.isEmpty else { return nil }
        let startIndex: Int
        if let activeTabID, let current = sessions.firstIndex(where: { $0.id == activeTabID }) {
            startIndex = (current + 1) % sessions.count
        } else {
            startIndex = 0
        }

        var otherCandidates: [(priority: TabAttentionState.Priority, order: Int, target: AttentionTarget)] = []
        var activeCandidate: (priority: TabAttentionState.Priority, target: AttentionTarget)?

        for offset in 0 ..< sessions.count {
            let candidate = sessions[(startIndex + offset) % sessions.count]
            guard let attention = Self.sessionAttention(candidate) else { continue }
            let target = AttentionTarget(tabID: candidate.id, subagentID: attention.targetSubagentID)
            if candidate.id == activeTabID {
                activeCandidate = (attention.priority, target)
            } else {
                otherCandidates.append((attention.priority, offset, target))
            }
        }

        if let bestOther = otherCandidates.min(by: { lhs, rhs in
            if lhs.priority != rhs.priority { return lhs.priority < rhs.priority }
            return lhs.order < rhs.order
        }) {
            return bestOther.target
        }
        return activeCandidate?.target
    }

    public func closeTab(id: UUID) {
        removeSession(id: id, terminate: true)
    }

    /// Sets or clears a custom user-defined title for a tab.
    /// Passing `nil` or whitespace restores dynamic auto-titling.
    public func renameTab(id: UUID, title: String?) {
        guard let session = sessions.first(where: { $0.id == id }) else { return }
        let resolved = StringSanitizers.sanitizedSingleLineName(title)
        guard session.customTitle != resolved else { return }
        session.setCustomTitle(resolved)
    }

    private enum ReorderUnit: Hashable {
        case tab(UUID)
        case group(UUID)
    }

    /// Moves a tab to a position among its siblings: the tabs of its group, or, outside of a group,
    /// the other such tabs and whole groups. It never enters or leaves a group this way.
    public func moveTab(id: UUID, to index: Int) {
        guard sessions.contains(where: { $0.id == id }) else { return }
        reorderUnit(.tab(id), withinGroup: groupIDByTab[id], to: index)
    }

    /// Moves a tab to an exact top-level (ungrouped) slot or into a specific member slot of a group.
    /// Automatically expands a collapsed target group only if `id` is the active tab, and prunes
    /// any group left empty.
    public func moveTab(id: UUID, to target: TabDropTarget) {
        guard let sourceIndex = sessions.firstIndex(where: { $0.id == id }) else { return }
        let previousOrder = sessions.map(\.id)
        let previousGroupID = groupIDByTab[id]

        let dragged = sessions[sourceIndex]
        var remaining = sessions
        remaining.remove(at: sourceIndex)
        var nextGroupIDByTab = groupIDByTab

        switch target {
        case let .topLevel(index):
            nextGroupIDByTab.removeValue(forKey: id)
            var blocks: [[any TabSessionProviding]] = []
            var blockIndexByGroup: [UUID: Int] = [:]
            for session in remaining {
                if let gid = nextGroupIDByTab[session.id] {
                    if let existing = blockIndexByGroup[gid] {
                        blocks[existing].append(session)
                    } else {
                        blockIndexByGroup[gid] = blocks.count
                        blocks.append([session])
                    }
                } else {
                    blocks.append([session])
                }
            }
            let clamped = min(max(index, 0), blocks.count)
            blocks.insert([dragged], at: clamped)
            let nextSessions = blocks.flatMap { $0 }

            guard nextSessions.map(\.id) != previousOrder || previousGroupID != nil else { return }
            sessions = nextSessions
            groupIDByTab = nextGroupIDByTab

        case let .inGroup(groupID, index):
            guard groups.contains(where: { $0.id == groupID }) else { return }
            nextGroupIDByTab[id] = groupID

            let remainingMemberIndices = remaining.indices.filter { nextGroupIDByTab[remaining[$0].id] == groupID }
            if remainingMemberIndices.isEmpty {
                // `dragged` is the sole member of `groupID` — staying in the same group is a no-op.
                return
            }
            let clamped = min(max(index, 0), remainingMemberIndices.count)
            let insertionIndex = clamped == remainingMemberIndices.count
                ? remainingMemberIndices[remainingMemberIndices.count - 1] + 1
                : remainingMemberIndices[clamped]
            remaining.insert(dragged, at: insertionIndex)

            guard remaining.map(\.id) != previousOrder || previousGroupID != groupID else { return }
            sessions = remaining
            groupIDByTab = nextGroupIDByTab
            if id == activeTabID {
                _ = expandGroupContaining(tabID: id)
            }
        }

        reconcileGroupOrderingAndPrune()
        emitChange(.structural)
    }

    /// Moves a whole group to a position among top-level siblings (other groups and ungrouped tabs),
    /// preserving the group's member order, collapsed state, and active tab.
    public func moveGroup(id: UUID, to index: Int) {
        guard groups.contains(where: { $0.id == id }) else { return }
        reorderUnit(.group(id), withinGroup: nil, to: index)
    }

    private func reorderUnit(_ target: ReorderUnit, withinGroup groupID: UUID?, to index: Int) {
        func unit(of tabID: UUID) -> ReorderUnit {
            if groupID == nil, let gid = groupIDByTab[tabID] {
                return .group(gid)
            }
            return .tab(tabID)
        }

        let affected = sessions.indices.filter { groupID == nil || groupIDByTab[sessions[$0].id] == groupID }
        let members = Dictionary(grouping: affected.map { sessions[$0] }) { unit(of: $0.id) }
        var known = Set<ReorderUnit>()
        let siblings = affected.map { unit(of: sessions[$0].id) }.filter { known.insert($0).inserted }
        guard siblings.contains(target) else { return }

        var reordered = siblings.filter { $0 != target }
        reordered.insert(target, at: min(max(index, 0), reordered.count))
        guard reordered != siblings else { return }

        for (slot, session) in zip(affected, reordered.flatMap { members[$0] ?? [] }) {
            sessions[slot] = session
        }
        reconcileGroupOrderingAndPrune()
        emitChange(.structural)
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

    /// Renames a group; empty or whitespace-only names keep the existing name.
    public func renameGroup(id: UUID, name: String) {
        guard let index = groups.firstIndex(where: { $0.id == id }),
              let resolved = StringSanitizers.sanitizedSingleLineName(name),
              groups[index].name != resolved
        else { return }
        groups[index].name = resolved
        emitChange(.tabMetadata(tabID: nil))
    }

    /// Changes the color of a group.
    public func setGroupColor(id: UUID, color: TabGroupColor) {
        guard let index = groups.firstIndex(where: { $0.id == id }),
              groups[index].color != color
        else { return }
        groups[index].color = color
        emitChange(.tabMetadata(tabID: nil))
    }

    public func toggleSubagentTree(for id: UUID) {
        guard let session = sessions.first(where: { $0.id == id }) else { return }
        session.setSubagentTreeExpanded(!session.isSubagentTreeExpanded, notify: false)
        emitChange(.subagents(tabID: id))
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
        for session in all {
            session.onChange = nil
            session.onExited = nil
            session.terminate()
        }
        syncSleepPrevention()
        emitChange(.structural)
    }

    // MARK: - Internal Helpers

    private func removeSession(id: UUID, terminate: Bool) {
        guard let index = sessions.firstIndex(where: { $0.id == id }) else { return }
        let removed = sessions.remove(at: index)
        if selectedSubagent?.tabID == id {
            selectedSubagent = nil
        }
        groupIDByTab.removeValue(forKey: id)
        removed.onChange = nil
        removed.onExited = nil
        if terminate {
            removed.terminate()
        }

        reconcileGroupOrderingAndPrune()

        if activeTabID == id {
            selectedSubagent = nil
            // The tab that took the closed one's place, or the last one.
            let neighbor = sessions.isEmpty ? nil : sessions[min(index, sessions.count - 1)]
            activeTabID = neighbor?.id
            if let neighbor {
                _ = expandGroupContaining(tabID: neighbor.id)
                if NSApp?.isActive == true, sessionPresenter?.isTerminalWindowFocused != false {
                    neighbor.markNotificationsRead(notify: false)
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
        let preferred = (session.agentKind == .shell ? session.sshConnection?.host : nil)
            ?? session.projectName
        let base = StringSanitizers.sanitizedSingleLineName(preferred)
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

    /// Enforces group invariants in strictly O(N) linear passes:
    /// 1. Same-group tabs remain strictly contiguous in `sessions` preserving relative order.
    /// 2. Empty groups with zero members are automatically pruned.
    /// 3. `groups` order mirrors top-to-bottom first-appearance order in `sessions`.
    private func reconcileGroupOrderingAndPrune() {
        guard !groups.isEmpty else {
            groupIDByTab.removeAll()
            return
        }

        let groupsByID = Dictionary(uniqueKeysWithValues: groups.map { ($0.id, $0) })
        var membersByGroup: [UUID: [any TabSessionProviding]] = [:]
        membersByGroup.reserveCapacity(groups.count)
        for session in sessions {
            if let gid = groupIDByTab[session.id], groupsByID[gid] != nil {
                membersByGroup[gid, default: []].append(session)
            }
        }

        var orderedSessions: [any TabSessionProviding] = []
        orderedSessions.reserveCapacity(sessions.count)
        var placedGroupIDs = Set<UUID>()
        placedGroupIDs.reserveCapacity(groups.count)
        var orderedGroups: [TabGroup] = []
        orderedGroups.reserveCapacity(groups.count)

        for session in sessions {
            if let gid = groupIDByTab[session.id], let group = groupsByID[gid] {
                guard placedGroupIDs.insert(gid).inserted else { continue }
                orderedGroups.append(group)
                if let members = membersByGroup[gid] {
                    orderedSessions.append(contentsOf: members)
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
