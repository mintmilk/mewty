import Darwin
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
/// navigation, power assertion hygiene, and cross-session-isolated Hook event routing.
@MainActor
public final class TabStore {
    public typealias SessionFactory = @MainActor (TabLaunchProfile) -> any TabSessionProviding

    public private(set) var sessions: [any TabSessionProviding] = []
    public private(set) var activeTabID: UUID?
    public private(set) var selectedSubagentByTab: [UUID: String] = [:]
    public private(set) var groups: [TabGroup] = []

    private var tagByTab: [UUID: TabTag] = [:]
    private var groupIDByTab: [UUID: UUID] = [:]
    private var customTitleByTab: [UUID: String] = [:]
    private var isMutatingSessionMetadata = false

    /// Currently highlighted subagent ID for the active tab (cleared when switching tabs or
    /// clicking a main tab row directly).
    public var selectedSubagentID: String? {
        guard let activeTabID else { return nil }
        return selectedSubagentByTab[activeTabID]
    }

    public weak var sessionPresenter: (any TerminalSessionPresenter)? {
        didSet {
            for session in terminalSessions {
                session.presenter = sessionPresenter
            }
        }
    }

    public var onChange: (() -> Void)?
    public var onScopedChange: ((TabStoreChangeScope) -> Void)?
    public var onLastTabClosed: (() -> Void)?

    private let customSessionFactory: SessionFactory?
    private let settings: MewtySettings
    private let themeManager: ThemeManager
    private let runtimeOverride: GhosttyRuntime?
    private let socketPath: String?
    private let hostProcessID: pid_t
    private let sleepAssertion = SleepAssertionGuard()
    private nonisolated(unsafe) var settingsObserver: (any NSObjectProtocol)?

    /// Exposes current macOS sleep-prevention assertion state for unit tests.
    public var isPreventingSleepForTesting: Bool {
        sleepAssertion.isActive
    }

    public init(
        settings: MewtySettings = .shared,
        themeManager: ThemeManager = .shared,
        runtime: GhosttyRuntime? = nil,
        socketPath: String? = nil,
        sessionPresenter: (any TerminalSessionPresenter)? = nil,
        hostProcessID: pid_t = getpid(),
        sessionFactory: SessionFactory? = nil
    ) {
        self.settings = settings
        self.themeManager = themeManager
        self.runtimeOverride = runtime
        self.socketPath = socketPath
        self.sessionPresenter = sessionPresenter
        self.hostProcessID = hostProcessID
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

    public convenience init(
        socketPath: String?,
        settings: MewtySettings,
        themeManager: ThemeManager = .shared,
        runtime: GhosttyRuntime? = nil,
        sessionPresenter: (any TerminalSessionPresenter)? = nil
    ) {
        self.init(
            settings: settings,
            themeManager: themeManager,
            runtime: runtime,
            socketPath: socketPath,
            sessionPresenter: sessionPresenter,
            sessionFactory: nil
        )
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

    public var snapshots: [TabSnapshot] {
        let groupsByID = Dictionary(uniqueKeysWithValues: groups.map { ($0.id, $0) })
        return sessions.map { session in
            let isActive = (session.id == activeTabID)
            let customTitle = customTitleByTab[session.id] ?? session.customTitle
            let resolvedDisplayTitle = customTitle ?? session.displayTitle
            let group = groupIDByTab[session.id].flatMap { groupsByID[$0] }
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
                subagents: session.subagents,
                isSubagentTreeExpanded: session.isSubagentTreeExpanded,
                selectedSubagentID: isActive ? selectedSubagentByTab[session.id] : nil,
                tag: tagByTab[session.id],
                groupID: group?.id,
                groupName: group?.name,
                groupColor: group?.color,
                isActive: isActive
            )
        }
    }

    /// Returns the effective display title for a session, honoring user renames even on stub sessions.
    public func displayTitle(for session: any TabSessionProviding) -> String {
        customTitleByTab[session.id] ?? session.displayTitle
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

    /// Number of tabs currently needing user attention (waiting for input, unread alert, or waiting subagent).
    public var attentionCount: Int {
        sessions.reduce(into: 0) { count, session in
            if session.status == .waitingInput
                || session.hasUnreadNotification
                || session.subagents.contains(where: \.isWaitingInput)
            {
                count += 1
            }
        }
    }

    /// Returns canonical transcript paths already bound to other open tabs so zero-hook
    /// transcript discovery never steals a transcript owned by another tab.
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
    public func createTab(
        profile: TabLaunchProfile = .shell(),
        inGroup groupID: UUID? = nil
    ) -> any TabSessionProviding {
        createTabInternal(profile: profile, inGroup: groupID, notify: true)
    }

    @discardableResult
    private func createTabInternal(
        profile: TabLaunchProfile,
        inGroup groupID: UUID? = nil,
        notify: Bool
    ) -> any TabSessionProviding {
        var resolved = profile
        if let explicitDir = resolved.workingDirectory {
            let expanded = PathUtils.expandTilde(explicitDir)
            resolved.workingDirectory = expanded.isEmpty ? nil : expanded
        }
        if resolved.workingDirectory == nil {
            switch settings.values.workingDirectoryMode {
            case .inheritActiveTab:
                if let groupID,
                   let active = activeSession,
                   groupIDByTab[active.id] == groupID
                {
                    resolved.workingDirectory = active.resolvedWorkingDirectory
                } else if let groupID,
                          let groupMember = sessions.last(where: { groupIDByTab[$0.id] == groupID })
                {
                    resolved.workingDirectory = groupMember.resolvedWorkingDirectory
                } else {
                    resolved.workingDirectory = activeSession?.resolvedWorkingDirectory
                }
            case .homeDirectory:
                resolved.workingDirectory = NSHomeDirectory()
            case .customPath:
                let custom = PathUtils.expandTilde(settings.values.customWorkingDirectory)
                resolved.workingDirectory = custom.isEmpty ? NSHomeDirectory() : custom
            }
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
                socketPath: socketPath,
                settings: settings,
                themeManager: themeManager,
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
            self?.removeSession(id: exitedSession.id, terminateSession: false)
        }

        if let groupID, let groupIndex = groups.firstIndex(where: { $0.id == groupID }) {
            groupIDByTab[session.id] = groupID
            groups[groupIndex].isCollapsed = false
            if let lastMemberIdx = sessions.lastIndex(where: { groupIDByTab[$0.id] == groupID }) {
                sessions.insert(session, at: lastMemberIdx + 1)
            } else {
                sessions.append(session)
            }
            reconcileGroupOrderingAndPrune()
        } else {
            sessions.append(session)
        }
        activeTabID = session.id
        selectedSubagentByTab.removeAll()
        if notify {
            syncSelectionFlags()
            syncSleepPrevention()
            emitChange(.structural)
        }
        return session
    }

    /// Launches a batch of tab profiles with a single coalesced UI update & sleep-assertion sync.
    public func launchProfiles(_ profiles: [TabLaunchProfile]) {
        guard !profiles.isEmpty else { return }
        for profile in profiles {
            _ = createTabInternal(profile: profile, notify: false)
        }
        syncSelectionFlags()
        syncSleepPrevention()
        emitChange(.structural)
    }

    /// Launches every tab defined inside a saved Workspace Recipe as a single coalesced batch.
    public func launchRecipe(_ recipe: MewtyRecipe) {
        launchProfiles(recipe.tabs.map { $0.makeLaunchProfile() })
    }

    /// Returns whether closing a single tab should prompt the user based on Mewty's close rules:
    /// - Never prompts for an already-exited session.
    /// - Always prompts when the session is running, waiting for input, or has active subagents.
    /// - Prompts for any live coding agent session (`agentKind != .shell` or `trackedAgentPID != nil`)
    ///   unless `ignoreIdleAgents` is `true`.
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
                        || session.subagents.contains(where: { !$0.isFinished && $0.status == .running }))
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
        let hadSelectedSubagent = !selectedSubagentByTab.isEmpty
        let didExpandGroup = expandGroupContaining(tabID: id)
        activeTabID = id
        selectedSubagentByTab.removeAll()
        syncSelectionFlags()
        let hadUnread = target.hasUnreadNotification
        target.markNotificationsRead(notify: false)
        if didExpandGroup {
            emitChange(.structural)
        } else if !wasActive || hadUnread || hadSelectedSubagent {
            emitChange(.activeSelection)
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

    /// L1 subagent click navigation: activates `tabID`, records `selectedSubagentID` for visual
    /// feedback, emits a single change notification, and jumps scrollback to the subagent.
    @discardableResult
    public func jumpToSubagent(tabID: UUID, subagentID: String) -> Bool {
        guard let target = sessions.first(where: { $0.id == tabID }) else { return false }
        let didExpandGroup = expandGroupContaining(tabID: tabID)
        activeTabID = tabID
        selectedSubagentByTab = [tabID: subagentID]
        syncSelectionFlags()
        target.markNotificationsRead(notify: false)
        emitChange(didExpandGroup ? .structural : .activeSelection)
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
            if candidate.status == .waitingInput || candidate.subagents.contains(where: \.isWaitingInput) {
                selectTab(id: candidate.id)
                return true
            }
        }
        return false
    }

    /// Routes a decoded Hook event to its owning tab with strict cross-session isolation:
    /// 1. Exact `tab_id` match (never falls back if provided and missing).
    /// 2. Exact `session_id` or canonical `transcript_path` match.
    /// 3. Single-walk PID / ancestry match (rejects external terminal PIDs not under Mewty).
    /// 4. Canonical CWD match guarded against conflicting bound `session_id` / `transcript_path`.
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

    /// Closes multiple tabs in one coalesced structural update (e.g. closing all tabs in a layer group).
    public func closeTabs(ids: [UUID]) {
        let targetIDs = Set(ids)
        guard !targetIDs.isEmpty else { return }
        let existingIndices = sessions.indices.filter { targetIDs.contains(sessions[$0].id) }
        guard !existingIndices.isEmpty else { return }

        let firstRemovedIndex = existingIndices[0]
        let activeWasRemoved = activeTabID.map { targetIDs.contains($0) } ?? false

        var removedSessions: [any TabSessionProviding] = []
        removedSessions.reserveCapacity(existingIndices.count)

        sessions.removeAll { session in
            guard targetIDs.contains(session.id) else { return false }
            removedSessions.append(session)
            return true
        }

        for removed in removedSessions {
            selectedSubagentByTab.removeValue(forKey: removed.id)
            tagByTab.removeValue(forKey: removed.id)
            groupIDByTab.removeValue(forKey: removed.id)
            customTitleByTab.removeValue(forKey: removed.id)
            removed.onChange = nil
            removed.onExited = nil
            removed.terminate()
        }

        reconcileGroupOrderingAndPrune()

        if activeWasRemoved {
            selectedSubagentByTab.removeAll()
            if sessions.isEmpty {
                activeTabID = nil
            } else {
                let nextIndex = min(firstRemovedIndex, sessions.count - 1)
                let nextActive = sessions[nextIndex]
                activeTabID = nextActive.id
                _ = expandGroupContaining(tabID: nextActive.id)
                nextActive.markNotificationsRead(notify: false)
            }
        }

        syncSelectionFlags()
        syncSleepPrevention()
        emitChange(.structural)
        if sessions.isEmpty {
            onLastTabClosed?()
        }
    }

    // MARK: - Rename, Tags & Adobe Illustrator-Style Layer Groups

    /// Sets or clears a custom user-defined title for a tab.
    /// Passing `nil` or whitespace restores dynamic auto-titling.
    public func renameTab(id: UUID, title: String?) {
        guard let session = sessions.first(where: { $0.id == id }) else { return }
        let resolved = Self.sanitizedSingleLineName(title)
        let previousEffective = customTitleByTab[id] ?? session.customTitle
        guard previousEffective != resolved else { return }

        if let resolved {
            customTitleByTab[id] = resolved
        } else {
            customTitleByTab.removeValue(forKey: id)
        }

        isMutatingSessionMetadata = true
        session.setCustomTitle(resolved)
        isMutatingSessionMetadata = false

        emitChange(.tabMetadata)
    }

    /// Assigns or clears the vertical leading color tag for a tab.
    public func setTag(_ tag: TabTag?, forTab id: UUID) {
        guard sessions.contains(where: { $0.id == id }) else { return }
        guard tagByTab[id] != tag else { return }
        if let tag {
            tagByTab[id] = tag
        } else {
            tagByTab.removeValue(forKey: id)
        }
        emitChange(.tabMetadata)
    }

    /// Returns the next Adobe Illustrator-style default color for a newly created layer group.
    public func nextDefaultGroupColor(preferring preferred: TabTagColor? = nil) -> TabTagColor {
        if let preferred {
            return preferred
        }
        let used = Set(groups.map(\.color))
        if let unused = TabTagColor.defaultCycle.first(where: { !used.contains($0) }) {
            return unused
        }
        return TabTagColor.defaultCycle[groups.count % TabTagColor.defaultCycle.count]
    }

    /// Returns the next unique Illustrator-style default group name (`Layer 1`, `Layer 2`, …).
    public func nextDefaultGroupName() -> String {
        let existingLower = Set(groups.map { $0.name.lowercased() })
        var index = 1
        while existingLower.contains("layer \(index)") {
            index += 1
        }
        return "Layer \(index)"
    }

    /// Creates a new vector-layer-style group containing the specified tabs and keeps all group
    /// members contiguous in `sessions`.
    @discardableResult
    public func createGroup(
        name: String? = nil,
        color: TabTagColor? = nil,
        tabIDs: [UUID]
    ) -> TabGroup? {
        var seen = Set<UUID>()
        let uniqueValidIDs = tabIDs.filter { id in
            guard seen.insert(id).inserted else { return false }
            return sessions.contains(where: { $0.id == id })
        }
        guard !uniqueValidIDs.isEmpty else { return nil }

        let resolvedName = Self.sanitizedSingleLineName(name) ?? nextDefaultGroupName()
        let inheritedColor = (uniqueValidIDs.count == 1) ? tagByTab[uniqueValidIDs[0]]?.color : nil
        let resolvedColor = color ?? nextDefaultGroupColor(preferring: inheritedColor)

        let group = TabGroup(name: resolvedName, color: resolvedColor, isCollapsed: false)
        groups.append(group)
        for id in uniqueValidIDs {
            groupIDByTab[id] = group.id
        }

        reconcileGroupOrderingAndPrune()
        emitChange(.structural)
        return groups.first(where: { $0.id == group.id })
    }

    /// Moves a tab into an existing layer group, preserving contiguous group ordering.
    public func assignTab(id: UUID, toGroup groupID: UUID) {
        guard let currentIndex = sessions.firstIndex(where: { $0.id == id }),
              let targetGroupIndex = groups.firstIndex(where: { $0.id == groupID })
        else { return }
        guard groupIDByTab[id] != groupID else { return }

        let session = sessions.remove(at: currentIndex)
        groupIDByTab[id] = groupID
        groups[targetGroupIndex].isCollapsed = false

        if let lastMemberIndex = sessions.lastIndex(where: { groupIDByTab[$0.id] == groupID }) {
            sessions.insert(session, at: lastMemberIndex + 1)
        } else {
            sessions.insert(session, at: min(currentIndex, sessions.count))
        }

        reconcileGroupOrderingAndPrune()
        emitChange(.structural)
    }

    /// Removes a single tab from its group while keeping remaining members of that group contiguous.
    public func removeTabFromGroup(id: UUID) {
        guard groupIDByTab[id] != nil else { return }
        groupIDByTab.removeValue(forKey: id)
        reconcileGroupOrderingAndPrune()
        emitChange(.structural)
    }

    /// Toggles collapse/expand state for a layer group.
    public func toggleGroupCollapsed(id: UUID) {
        guard let index = groups.firstIndex(where: { $0.id == id }) else { return }
        groups[index].isCollapsed.toggle()
        emitChange(.structural)
    }

    /// Sets collapse/expand state explicitly for a layer group.
    public func setGroupCollapsed(id: UUID, collapsed: Bool) {
        guard let index = groups.firstIndex(where: { $0.id == id }) else { return }
        guard groups[index].isCollapsed != collapsed else { return }
        groups[index].isCollapsed = collapsed
        emitChange(.structural)
    }

    /// Renames an existing layer group (empty/whitespace names are ignored).
    public func renameGroup(id: UUID, name: String) {
        guard let index = groups.firstIndex(where: { $0.id == id }),
              let resolved = Self.sanitizedSingleLineName(name),
              groups[index].name != resolved
        else { return }
        groups[index].name = resolved
        emitChange(.tabMetadata)
    }

    /// Updates the Illustrator vector-layer color of a group.
    public func setGroupColor(id: UUID, color: TabTagColor) {
        guard let index = groups.firstIndex(where: { $0.id == id }),
              groups[index].color != color
        else { return }
        groups[index].color = color
        emitChange(.tabMetadata)
    }

    /// Dissolves a group without closing any of its member tabs.
    public func ungroup(id: UUID) {
        guard groups.contains(where: { $0.id == id }) else { return }
        for session in sessions where groupIDByTab[session.id] == id {
            groupIDByTab.removeValue(forKey: session.id)
        }
        groups.removeAll { $0.id == id }
        emitChange(.structural)
    }

    /// Returns member tab IDs belonging to `groupID` in display order.
    public func tabIDs(inGroup groupID: UUID) -> [UUID] {
        sessions.compactMap { session in
            groupIDByTab[session.id] == groupID ? session.id : nil
        }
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
        selectedSubagentByTab.removeAll()
        groups.removeAll()
        tagByTab.removeAll()
        groupIDByTab.removeAll()
        customTitleByTab.removeAll()
        for session in all {
            session.onChange = nil
            session.onExited = nil
            session.terminate()
        }
        syncSleepPrevention()
        emitChange(.structural)
    }

    // MARK: - Private Routing Helpers

    private func resolveTargetSession(for event: HookEvent) -> (any TabSessionProviding)? {
        // Priority 1: Exact tab_id match — never fall back to another tab when tab_id was specified.
        if let tabID = event.tabID {
            return sessions.first { $0.id == tabID }
        }

        // Priority 2: Exact session_id or canonical transcript_path match across open tabs.
        let eventSessionID = event.sessionID?.trimmingCharacters(in: .whitespacesAndNewlines)
        let normalizedEventSessionID = (eventSessionID?.isEmpty == false) ? eventSessionID : nil

        let canonicalEventTranscript: String? = event.transcriptPath.flatMap { raw in
            let canonical = PathUtils.canonicalPath(raw)
            return canonical.isEmpty ? nil : canonical
        }

        if let normalizedEventSessionID,
           let sessionMatch = sessions.first(where: { $0.sessionID == normalizedEventSessionID })
        {
            return sessionMatch
        }

        if let canonicalEventTranscript,
           let transcriptMatch = sessions.first(where: { session in
               guard let existing = session.transcriptPath, !existing.isEmpty else { return false }
               return PathUtils.canonicalPath(existing) == canonicalEventTranscript
           })
        {
            return transcriptMatch
        }

        // Priority 3: Single-walk PID / process-ancestry match + external-terminal rejection guard.
        if let pid = event.pid, pid > 1 {
            if let direct = sessions.first(where: { $0.trackedAgentPID == pid || $0.foregroundPID == pid }) {
                return direct
            }
            var ancestors = ProcessInspector.ancestorPIDs(of: pid)
            // When `mewty-hook` ran inside a short-lived wrapper shell (`/bin/sh -c`) that already
            // exited, turned zombie, or was reparented to PID 1 before socket delivery, `proc_pidinfo`
            // cannot walk its live parents (`ancestors.count <= 1`); fall back to the live ancestry
            // captured by `mewty-hook` before exit (external terminals still never contain `hostProcessID`).
            if !ancestors.contains(hostProcessID), ancestors.count <= 1, !event.ancestorPIDs.isEmpty {
                ancestors.formUnion(event.ancestorPIDs)
            }
            if let ancestorMatch = sessions.first(where: { session in
                if let tracked = session.trackedAgentPID, ancestors.contains(tracked) {
                    return true
                }
                if let fg = session.foregroundPID, ancestors.contains(fg) {
                    return true
                }
                return false
            }) {
                return ancestorMatch
            }

            // CRITICAL ISOLATION GUARD: if the hook carried a PID that matched no tab AND does
            // not descend from this Mewty process, it came from an external terminal (iTerm,
            // Terminal.app, VS Code, etc.) — reject immediately so it cannot leak via CWD!
            let hostPID = hostProcessID
            if !ancestors.contains(hostPID) {
                return nil
            }
        }

        // Priority 4: Canonical CWD fallback guarded against conflicting bound session/transcript.
        if let rawCwd = event.cwd, !rawCwd.isEmpty {
            let canonicalCwd = PathUtils.canonicalPath(rawCwd)
            guard !canonicalCwd.isEmpty else { return nil }

            let compatibleSessions = sessions.filter { session in
                if let normalizedEventSessionID,
                   let tabSID = session.sessionID, !tabSID.isEmpty,
                   tabSID != normalizedEventSessionID
                {
                    return false
                }
                if let canonicalEventTranscript,
                   let tabTranscript = session.transcriptPath, !tabTranscript.isEmpty
                {
                    let canonicalTabTranscript = PathUtils.canonicalPath(tabTranscript)
                    if !canonicalTabTranscript.isEmpty && canonicalTabTranscript != canonicalEventTranscript {
                        return false
                    }
                }
                return true
            }
            guard !compatibleSessions.isEmpty else { return nil }

            // Match cached `workingDirectory` first to avoid O(N) `proc_pidinfo` on MainActor.
            var cwdMatches = compatibleSessions.filter {
                PathUtils.canonicalPath($0.workingDirectory) == canonicalCwd
            }
            if cwdMatches.isEmpty {
                cwdMatches = compatibleSessions.filter {
                    PathUtils.canonicalPath($0.resolvedWorkingDirectory) == canonicalCwd
                }
            }

            if !cwdMatches.isEmpty {
                if let eventAgent = event.agent,
                   let agentAndActive = cwdMatches.first(where: { $0.agentKind == eventAgent && $0.id == activeTabID })
                {
                    return agentAndActive
                }
                if let eventAgent = event.agent,
                   let agentMatch = cwdMatches.first(where: { $0.agentKind == eventAgent })
                {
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

    private func removeSession(id: UUID, terminateSession: Bool) {
        guard let index = sessions.firstIndex(where: { $0.id == id }) else { return }
        let removed = sessions.remove(at: index)
        selectedSubagentByTab.removeValue(forKey: id)
        tagByTab.removeValue(forKey: id)
        groupIDByTab.removeValue(forKey: id)
        customTitleByTab.removeValue(forKey: id)
        removed.onChange = nil
        removed.onExited = nil
        if terminateSession {
            removed.terminate()
        }

        reconcileGroupOrderingAndPrune()

        if activeTabID == id {
            selectedSubagentByTab.removeAll()
            if sessions.isEmpty {
                activeTabID = nil
            } else {
                let nextIndex = min(index, sessions.count - 1)
                let nextActive = sessions[nextIndex]
                activeTabID = nextActive.id
                _ = expandGroupContaining(tabID: nextActive.id)
                nextActive.markNotificationsRead(notify: false)
            }
        }
        syncSelectionFlags()

        syncSleepPrevention()
        emitChange(.structural)
        if sessions.isEmpty {
            onLastTabClosed?()
        }
    }

    /// Enforces three invariants in one linear pass:
    /// 1. Every group's member tabs stay strictly contiguous in `sessions`.
    /// 2. Empty groups with zero remaining tabs are pruned automatically.
    /// 3. `groups` order matches top-to-bottom first-appearance order in `sessions`.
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

    private static func sanitizedSingleLineName(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let cleaned = raw
            .replacingOccurrences(of: "\r\n", with: " ")
            .replacingOccurrences(of: "\n", with: " ")
            .replacingOccurrences(of: "\r", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return cleaned.isEmpty ? nil : cleaned
    }

    private func syncSelectionFlags() {
        for session in sessions {
            session.isTabSelected = (session.id == activeTabID)
        }
    }

    private func emitChange(_ scope: TabStoreChangeScope) {
        onScopedChange?(scope)
        onChange?()
    }
}
