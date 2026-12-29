import AppKit
import Foundation
import QuartzCore

@MainActor
private final class LayoutNotifyingStackView: NSStackView {
    var onDidLayout: (() -> Void)?

    override func layout() {
        super.layout()
        onDidLayout?()
    }
}

/// Narrow collapsible left conversation rail (`188pt` default width):
/// - Quiet chrome at rest; hovering reveals `+` (New Tab / Agent menu), `Bell` (Inbox view),
///   and `Hide Sidebar` (`⌘\`) pixel-aligned with macOS traffic lights.
/// - Supports solid colors, translucent tints, and native macOS vibrancy/glass via `TranslucentPanelBackdropView`.
/// - Reuses `TabRowView` and `SubagentRowView` instances by ID and skips stack/spacing work when structure is unchanged.
@MainActor
public final class TabRailView: NSView {
    private struct SubagentRowKey: Hashable {
        let tabID: UUID
        let subagentID: String
    }

    private enum RailItemKey: Hashable {
        case groupHeader(UUID)
        case tab(UUID)
        case subagent(SubagentRowKey)
    }

    private struct GroupRenderStats {
        var memberCount = 0
        var hasWaiting = false
        var hasRunning = false
        var hasUnreadCompleted = false
        var hasActiveMember = false
        var lastTabID: UUID?
    }

    public static let defaultWidth: CGFloat = 188

    public var onSelectTab: ((UUID) -> Void)?
    public var onSelectSubagent: ((UUID, String) -> Void)?
    public var onCreateTab: ((TabLaunchProfile) -> Void)?
    public var onHideSidebar: (() -> Void)?
    public var onToggleSubagentTree: ((UUID) -> Void)?
    public var onCloseTab: ((UUID) -> Void)?
    public var onRenameTab: ((UUID, String?) -> Void)?
    public var onSetTabTag: ((UUID, TabTag?) -> Void)?
    public var onRequestNewGroup: ((UUID) -> Void)?
    public var onAssignTabToGroup: ((UUID, UUID) -> Void)?
    public var onRemoveTabFromGroup: ((UUID) -> Void)?
    public var onToggleGroupCollapsed: ((UUID) -> Void)?
    public var onRenameGroup: ((UUID, String) -> Void)?
    public var onRequestRenameGroup: ((UUID) -> Void)?
    public var onSetGroupColor: ((UUID, TabTagColor) -> Void)?
    public var onUngroup: ((UUID) -> Void)?
    public var onCreateTabInGroup: ((UUID) -> Void)?
    public var onCloseGroupTabs: ((UUID) -> Void)?
    public var onCopyWorkingDirectory: ((UUID) -> Void)?
    public var onFinishInlineRename: (() -> Void)?

    public private(set) var isInboxMode = false

    private var theme: MewtyTheme
    private var displayPreferences: ChromeDisplayPreferences

    private let backdropView = TranslucentPanelBackdropView()
    private let dragHeader = WindowDragHeaderView()
    private let hoverToolbar = NSStackView()
    let addButton: IconButton
    let inboxButton: IconButton
    let hideSidebarButton: IconButton
    private let idleAttentionDot = StatusDotView(diameter: 6)

    private let inboxBanner = NSView()
    private let inboxTitleField = NSTextField(labelWithString: "INBOX")
    private let emptyInboxLabel = NSTextField(labelWithString: "All caught up")

    private let scrollView = NSScrollView()
    private let documentContainer = FlippedView()
    private let stackView = LayoutNotifyingStackView()

    private var dragHeaderHeightConstraint: NSLayoutConstraint?
    private var hoverToolbarCenterYConstraint: NSLayoutConstraint?
    private var idleAttentionDotCenterYConstraint: NSLayoutConstraint?
    private var inboxBannerHeightConstraint: NSLayoutConstraint?
    private var groupHeaderViewsByID: [UUID: TabGroupHeaderView] = [:]
    private var rowViewsByID: [UUID: TabRowView] = [:]
    private var subagentViewsByKey: [SubagentRowKey: SubagentRowView] = [:]
    private var itemWidthConstraints: [RailItemKey: NSLayoutConstraint] = [:]
    private var orderedItems: [RailItemKey] = []
    private var orderedGroupMembership: [UUID?] = []
    private var latestSnapshots: [TabSnapshot] = []
    private var latestGroups: [TabGroup] = []
    private var hasWaitingAttention = false
    private var hasAttentionItems = false
    private var isRailHovered = false
    private var needsRowHoverSyncAfterLayout = false
    private var trackingArea: NSTrackingArea?

    public init(
        theme: MewtyTheme,
        displayPreferences: ChromeDisplayPreferences = .default
    ) {
        self.theme = theme
        self.displayPreferences = displayPreferences
        self.addButton = IconButton(
            symbolName: "plus",
            accessibilityDescription: "New Tab",
            theme: theme
        )
        self.inboxButton = IconButton(
            symbolName: "bell",
            accessibilityDescription: "Notifications & Inbox",
            theme: theme
        )
        self.hideSidebarButton = IconButton(
            symbolName: "sidebar.left",
            accessibilityDescription: "Hide Sidebar",
            theme: theme
        )
        super.init(frame: .zero)
        setup()
        applyTheme(theme, opacityPercent: displayPreferences.backgroundOpacityPercent)
    }

    @available(*, unavailable)
    public required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    deinit {
        NotificationCenter.default.removeObserver(self)
    }

    private func setup() {
        wantsLayer = true
        setAccessibilityIdentifier("tabRail.container")

        addSubview(backdropView)

        dragHeader.translatesAutoresizingMaskIntoConstraints = false
        addSubview(dragHeader)

        // Hover-revealed top controls: `+`, `Bell` (Notifications/Inbox), `Hide Sidebar`.
        updateAddButtonTooltip()
        addButton.setAccessibilityIdentifier("tabRail.addButton")
        addButton.onClick = { [weak self] in
            self?.onCreateTab?(.shell())
        }
        addButton.rightClickMenuProvider = { [weak self] in
            self?.makeNewTabMenu() ?? NSMenu()
        }

        inboxButton.setAccessibilityIdentifier("tabRail.inboxButton")
        inboxButton.toolTip = "Notifications & Inbox (⌘⇧I)"
        inboxButton.onClick = { [weak self] in
            self?.toggleInboxMode()
        }

        hideSidebarButton.setAccessibilityIdentifier("tabRail.hideSidebarButton")
        hideSidebarButton.toolTip = "Hide Sidebar (⌘\\)"
        hideSidebarButton.onClick = { [weak self] in
            self?.onHideSidebar?()
        }

        hoverToolbar.orientation = .horizontal
        hoverToolbar.alignment = .centerY
        hoverToolbar.spacing = 2
        hoverToolbar.alphaValue = 0
        hoverToolbar.translatesAutoresizingMaskIntoConstraints = false
        hoverToolbar.addArrangedSubview(addButton)
        hoverToolbar.addArrangedSubview(inboxButton)
        hoverToolbar.addArrangedSubview(hideSidebarButton)
        dragHeader.addSubview(hoverToolbar)

        // Subtle attention dot visible at rest when an agent needs input while hover toolbar is hidden.
        idleAttentionDot.isHidden = true
        dragHeader.addSubview(idleAttentionDot)

        // Inbox mini section header (visible only in Inbox mode).
        inboxBanner.translatesAutoresizingMaskIntoConstraints = false
        inboxBanner.isHidden = true
        inboxTitleField.font = UITypography.microLabel
        inboxTitleField.translatesAutoresizingMaskIntoConstraints = false
        inboxBanner.addSubview(inboxTitleField)
        addSubview(inboxBanner)

        emptyInboxLabel.font = UITypography.caption
        emptyInboxLabel.alignment = .center
        emptyInboxLabel.isHidden = true
        emptyInboxLabel.translatesAutoresizingMaskIntoConstraints = false

        scrollView.drawsBackground = false
        scrollView.hasVerticalScroller = false
        scrollView.hasHorizontalScroller = false
        scrollView.autohidesScrollers = true
        scrollView.borderType = .noBorder
        scrollView.translatesAutoresizingMaskIntoConstraints = false
        addSubview(scrollView)
        addSubview(emptyInboxLabel)

        documentContainer.translatesAutoresizingMaskIntoConstraints = false
        scrollView.documentView = documentContainer
        scrollView.contentView.postsBoundsChangedNotifications = true
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleScrollViewBoundsDidChange(_:)),
            name: NSView.boundsDidChangeNotification,
            object: scrollView.contentView
        )

        stackView.orientation = .vertical
        stackView.alignment = .leading
        stackView.spacing = 2
        stackView.translatesAutoresizingMaskIntoConstraints = false
        stackView.onDidLayout = { [weak self] in
            guard let self, self.needsRowHoverSyncAfterLayout else { return }
            self.needsRowHoverSyncAfterLayout = false
            self.refreshVisibleRowHoverStatesIfKey(rebuildTrackingAreas: true)
        }
        documentContainer.addSubview(stackView)

        let dragHeight = dragHeader.heightAnchor.constraint(equalToConstant: WindowChromeMetrics.defaultHeaderHeight)
        let toolbarCenterY = hoverToolbar.centerYAnchor.constraint(
            equalTo: dragHeader.topAnchor,
            constant: WindowChromeMetrics.defaultTrafficLightCenterY
        )
        let dotCenterY = idleAttentionDot.centerYAnchor.constraint(
            equalTo: dragHeader.topAnchor,
            constant: WindowChromeMetrics.defaultTrafficLightCenterY
        )
        let bannerHeight = inboxBanner.heightAnchor.constraint(equalToConstant: 0)
        dragHeaderHeightConstraint = dragHeight
        hoverToolbarCenterYConstraint = toolbarCenterY
        idleAttentionDotCenterYConstraint = dotCenterY
        inboxBannerHeightConstraint = bannerHeight

        NSLayoutConstraint.activate([
            backdropView.topAnchor.constraint(equalTo: topAnchor),
            backdropView.leadingAnchor.constraint(equalTo: leadingAnchor),
            backdropView.trailingAnchor.constraint(equalTo: trailingAnchor),
            backdropView.bottomAnchor.constraint(equalTo: bottomAnchor),

            dragHeader.topAnchor.constraint(equalTo: topAnchor),
            dragHeader.leadingAnchor.constraint(equalTo: leadingAnchor),
            dragHeader.trailingAnchor.constraint(equalTo: trailingAnchor),
            dragHeight,

            hoverToolbar.trailingAnchor.constraint(equalTo: dragHeader.trailingAnchor, constant: -8),
            toolbarCenterY,

            idleAttentionDot.trailingAnchor.constraint(equalTo: dragHeader.trailingAnchor, constant: -14),
            dotCenterY,

            inboxBanner.topAnchor.constraint(equalTo: dragHeader.bottomAnchor),
            inboxBanner.leadingAnchor.constraint(equalTo: leadingAnchor),
            inboxBanner.trailingAnchor.constraint(equalTo: trailingAnchor),
            bannerHeight,

            inboxTitleField.leadingAnchor.constraint(equalTo: inboxBanner.leadingAnchor, constant: 14),
            inboxTitleField.centerYAnchor.constraint(equalTo: inboxBanner.centerYAnchor),

            scrollView.topAnchor.constraint(equalTo: inboxBanner.bottomAnchor, constant: 2),
            scrollView.leadingAnchor.constraint(equalTo: leadingAnchor),
            scrollView.trailingAnchor.constraint(equalTo: trailingAnchor),
            scrollView.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -8),

            emptyInboxLabel.centerXAnchor.constraint(equalTo: scrollView.centerXAnchor),
            emptyInboxLabel.topAnchor.constraint(equalTo: scrollView.topAnchor, constant: 24),

            documentContainer.topAnchor.constraint(equalTo: scrollView.contentView.topAnchor),
            documentContainer.leadingAnchor.constraint(equalTo: scrollView.contentView.leadingAnchor),
            documentContainer.trailingAnchor.constraint(equalTo: scrollView.contentView.trailingAnchor),

            stackView.topAnchor.constraint(equalTo: documentContainer.topAnchor),
            stackView.leadingAnchor.constraint(equalTo: documentContainer.leadingAnchor, constant: 8),
            stackView.trailingAnchor.constraint(equalTo: documentContainer.trailingAnchor, constant: -8),
            stackView.bottomAnchor.constraint(equalTo: documentContainer.bottomAnchor),
        ])
    }

    public func applyChromeLayout(_ layout: WindowChromeMetrics.Layout) {
        dragHeaderHeightConstraint?.constant = layout.headerHeight
        hoverToolbarCenterYConstraint?.constant = layout.trafficLightCenterY
        idleAttentionDotCenterYConstraint?.constant = layout.trafficLightCenterY
    }

    // MARK: - Testing Accessors

    /// Exposes the top-bar `+ / Inbox / Hide Sidebar` stack for layout alignment verification.
    public var headerControlsViewForTesting: NSView { hoverToolbar }

    /// Exposes currently mounted group header IDs in display order for deterministic UI tests.
    public var visibleGroupIDsForTesting: [UUID] {
        orderedItems.compactMap { item in
            if case let .groupHeader(id) = item { return id }
            return nil
        }
    }

    /// Exposes currently mounted tab row IDs in display order for deterministic UI tests.
    public var visibleTabIDsForTesting: [UUID] {
        orderedItems.compactMap { item in
            if case let .tab(id) = item { return id }
            return nil
        }
    }

    /// Exposes currently mounted subagent row IDs in display order for deterministic UI tests.
    public var visibleSubagentIDsForTesting: [String] {
        orderedItems.compactMap { item in
            if case let .subagent(key) = item { return key.subagentID }
            return nil
        }
    }

    var groupHeaderViewsForTesting: [UUID: TabGroupHeaderView] {
        groupHeaderViewsByID
    }

    var rowViewsForTesting: [UUID: TabRowView] {
        rowViewsByID
    }

    var scrollViewForTesting: NSScrollView {
        scrollView
    }

    public func beginInlineRename(forTabID id: UUID) {
        guard let row = rowViewsByID[id] else { return }
        row.scrollToVisible(row.bounds)
        row.beginInlineRename()
    }

    @discardableResult
    public func beginInlineRename(forGroupID id: UUID) -> Bool {
        guard let header = groupHeaderViewsByID[id] else { return false }
        header.scrollToVisible(header.bounds)
        header.beginInlineRename()
        return true
    }

    var subagentViewsForTesting: [SubagentRowView] {
        orderedItems.compactMap { item in
            if case let .subagent(key) = item { return subagentViewsByKey[key] }
            return nil
        }
    }

    func subagentRowViewForTesting(tabID: UUID, subagentID: String) -> SubagentRowView? {
        subagentViewsByKey[SubagentRowKey(tabID: tabID, subagentID: subagentID)]
    }

    // MARK: - Theme & Preferences

    public func applyDisplayPreferences(_ preferences: ChromeDisplayPreferences) {
        guard displayPreferences != preferences else { return }
        let previous = displayPreferences
        displayPreferences = preferences

        if previous.backgroundOpacityPercent != preferences.backgroundOpacityPercent {
            backdropView.apply(
                theme: theme,
                role: .sidebar,
                opacityPercent: preferences.backgroundOpacityPercent
            )
        }
        if previous.defaultAgent != preferences.defaultAgent {
            updateAddButtonTooltip()
        }
        if previous.statusIndicatorStyle != preferences.statusIndicatorStyle
            || previous.showTabShortcutNumbers != preferences.showTabShortcutNumbers
        {
            renderRows()
        }
    }

    public func applyTheme(_ theme: MewtyTheme, opacityPercent: Int? = nil) {
        self.theme = theme
        if let opacityPercent {
            displayPreferences = displayPreferences.withBackgroundOpacityPercent(opacityPercent)
        }
        let resolvedOpacity = displayPreferences.backgroundOpacityPercent

        updateAddButtonTooltip()
        backdropView.apply(theme: theme, role: .sidebar, opacityPercent: resolvedOpacity)

        CATransaction.withoutActions {
            layer?.backgroundColor = NSColor.clear.cgColor
            inboxTitleField.textColor = theme.tertiary.nsColor
            emptyInboxLabel.textColor = theme.tertiary.nsColor
        }
        updateAttentionIndicatorColors()

        addButton.applyTheme(theme)
        inboxButton.applyTheme(theme)
        hideSidebarButton.applyTheme(theme)

        for header in groupHeaderViewsByID.values {
            header.applyTheme(theme)
        }
        for row in rowViewsByID.values {
            row.applyTheme(theme)
        }
        for subRow in subagentViewsByKey.values {
            subRow.applyTheme(theme)
        }
    }

    private func updateAddButtonTooltip() {
        let defaultAgent = displayPreferences.defaultAgent.displayName.capitalized
        addButton.toolTip = "New Tab (⌘T) · ⌘⇧T \(defaultAgent) · Right-click for Agents"
    }

    // MARK: - Inbox Mode & Snapshot Updates

    public func toggleInboxMode() {
        setInboxMode(!isInboxMode)
    }

    public func setInboxMode(_ enabled: Bool) {
        guard isInboxMode != enabled else { return }
        isInboxMode = enabled
        inboxButton.isActiveHighlight = enabled
        inboxButton.setSymbol(enabled ? "bell.fill" : "bell")
        inboxBanner.isHidden = !enabled
        inboxBannerHeightConstraint?.constant = enabled ? 22 : 0
        renderRows()
        updateHoverToolbarVisibility(animated: true)
    }

    public func update(snapshots: [TabSnapshot], groups: [TabGroup] = []) {
        latestSnapshots = snapshots
        latestGroups = groups
        hasWaitingAttention = snapshots.contains(where: \.isWaitingForIntervention)
        hasAttentionItems = snapshots.contains(where: \.needsAttention)
        inboxButton.showsBadgeDot = hasAttentionItems
        updateAttentionIndicatorColors()
        renderRows()
        updateHoverToolbarVisibility(animated: false)
    }

    private func updateAttentionIndicatorColors() {
        let dotColor: MewtyColor = hasWaitingAttention
            ? theme.danger.withAlpha(0.96)
            : theme.success.withAlpha(theme.isDark ? 0.92 : 0.94)
        idleAttentionDot.configure(color: dotColor.nsColor)
        inboxButton.badgeColor = dotColor
    }

    private func renderRows() {
        let groupsByID = Dictionary(uniqueKeysWithValues: latestGroups.map { ($0.id, $0) })

        let tabIndexByID: [UUID: Int] = Dictionary(
            uniqueKeysWithValues: latestSnapshots.enumerated().map { ($0.element.id, $0.offset + 1) }
        )
        let totalTabCount = latestSnapshots.count

        let candidateSnapshots: [TabSnapshot]
        if isInboxMode {
            let waiting = latestSnapshots.filter(\.isWaitingForIntervention)
            var includedIDs = Set(waiting.map(\.id))

            let unread = latestSnapshots.filter { snapshot in
                !includedIDs.contains(snapshot.id) && snapshot.hasUnreadNotification
            }
            includedIDs.formUnion(unread.map(\.id))

            let completed = latestSnapshots.filter { snapshot in
                !includedIDs.contains(snapshot.id) && snapshot.isCompletedAgent
            }
            includedIDs.formUnion(completed.map(\.id))

            let running = latestSnapshots.filter { snapshot in
                !includedIDs.contains(snapshot.id) && snapshot.isRunningOrActive
            }

            candidateSnapshots = waiting + unread + completed + running
            emptyInboxLabel.isHidden = !candidateSnapshots.isEmpty
        } else {
            candidateSnapshots = latestSnapshots
            emptyInboxLabel.isHidden = true
        }

        // Compute per-group stats (member count, collapsed attention/running indicators, last member).
        var groupStatsByID: [UUID: GroupRenderStats] = [:]
        if !isInboxMode {
            for snapshot in candidateSnapshots {
                guard let gid = snapshot.groupID, groupsByID[gid] != nil else { continue }
                var stats = groupStatsByID[gid] ?? GroupRenderStats()
                stats.memberCount += 1
                if snapshot.isWaitingForIntervention { stats.hasWaiting = true }
                if snapshot.isRunningOrActive { stats.hasRunning = true }
                if snapshot.hasUnreadNotification && !snapshot.isWaitingForIntervention {
                    stats.hasUnreadCompleted = true
                }
                if snapshot.isActive { stats.hasActiveMember = true }
                stats.lastTabID = snapshot.id
                groupStatsByID[gid] = stats
            }
        }

        // Build flattened ordered rail items (GroupHeader -> TabRow -> expanded SubagentRow tree).
        var nextItems: [RailItemKey] = []
        var nextGroupMembership: [UUID?] = []
        var renderedSnapshots: [TabSnapshot] = []
        var visibleSubagentCountByTab: [UUID: Int] = [:]
        var subagentItemsByKey: [SubagentRowKey: SubagentTreeItem] = [:]
        var subagentGroupColorByKey: [SubagentRowKey: TabTagColor] = [:]
        var subagentIsLastInGroupByKey: [SubagentRowKey: Bool] = [:]
        var selectedSubagentByTab: [UUID: String] = [:]
        var validGroupIDs = Set<UUID>()
        var validTabIDs = Set<UUID>()
        var validSubagentKeys = Set<SubagentRowKey>()
        var emittedGroupHeaders = Set<UUID>()

        for snapshot in candidateSnapshots {
            let activeGroup: TabGroup?
            if !isInboxMode, let gid = snapshot.groupID, let group = groupsByID[gid] {
                activeGroup = group
                if emittedGroupHeaders.insert(gid).inserted {
                    validGroupIDs.insert(gid)
                    nextItems.append(.groupHeader(gid))
                    nextGroupMembership.append(gid)
                }
                if group.isCollapsed {
                    continue
                }
            } else {
                activeGroup = nil
            }

            validTabIDs.insert(snapshot.id)
            renderedSnapshots.append(snapshot)
            nextItems.append(.tab(snapshot.id))
            nextGroupMembership.append(activeGroup?.id)
            if let selectedID = snapshot.selectedSubagentID {
                selectedSubagentByTab[snapshot.id] = selectedID
            }

            guard !snapshot.subagents.isEmpty else { continue }
            let treeItems: [SubagentTreeItem]
            if isInboxMode {
                let activeOnly = snapshot.subagents.filter(\.isActive)
                treeItems = (snapshot.isSubagentTreeExpanded || activeOnly.contains(where: \.isWaitingInput))
                    ? activeOnly.flattenedTreeItems()
                    : []
            } else {
                treeItems = snapshot.isSubagentTreeExpanded
                    ? snapshot.subagents.flattenedTreeItems()
                    : []
            }

            visibleSubagentCountByTab[snapshot.id] = treeItems.count
            let tabIsLastInGroup = activeGroup.map { groupStatsByID[$0.id]?.lastTabID == snapshot.id } ?? false

            for (subIdx, item) in treeItems.enumerated() {
                let key = SubagentRowKey(tabID: snapshot.id, subagentID: item.node.id)
                validSubagentKeys.insert(key)
                subagentItemsByKey[key] = item
                if let activeGroup {
                    subagentGroupColorByKey[key] = activeGroup.color
                    if tabIsLastInGroup && subIdx == treeItems.count - 1 {
                        subagentIsLastInGroupByKey[key] = true
                    }
                }
                nextItems.append(.subagent(key))
                nextGroupMembership.append(activeGroup?.id)
            }
        }

        // Prune removed group headers, tab rows & subagent rows cleanly.
        for (id, header) in groupHeaderViewsByID where !validGroupIDs.contains(id) {
            itemWidthConstraints.removeValue(forKey: .groupHeader(id))?.isActive = false
            stackView.removeArrangedSubview(header)
            header.removeFromSuperview()
            groupHeaderViewsByID.removeValue(forKey: id)
        }
        for (id, row) in rowViewsByID where !validTabIDs.contains(id) {
            itemWidthConstraints.removeValue(forKey: .tab(id))?.isActive = false
            stackView.removeArrangedSubview(row)
            row.removeFromSuperview()
            rowViewsByID.removeValue(forKey: id)
        }
        for (key, subRow) in subagentViewsByKey where !validSubagentKeys.contains(key) {
            itemWidthConstraints.removeValue(forKey: .subagent(key))?.isActive = false
            stackView.removeArrangedSubview(subRow)
            subRow.removeFromSuperview()
            subagentViewsByKey.removeValue(forKey: key)
        }

        let itemsChanged = (nextItems != orderedItems)
        let spacingChanged = itemsChanged || (nextGroupMembership != orderedGroupMembership)

        // Re-arrange stack ONLY when item structure actually changed.
        if itemsChanged {
            for subview in stackView.arrangedSubviews {
                stackView.removeArrangedSubview(subview)
            }
            for itemKey in nextItems {
                let view: NSView
                switch itemKey {
                case let .groupHeader(groupID):
                    if let existing = groupHeaderViewsByID[groupID] {
                        view = existing
                    } else {
                        let created = TabGroupHeaderView(
                            groupID: groupID,
                            theme: theme,
                            displayPreferences: displayPreferences,
                            onToggleCollapse: { [weak self] id in
                                self?.onToggleGroupCollapsed?(id)
                            },
                            onRename: { [weak self] id, name in
                                self?.onRenameGroup?(id, name)
                            },
                            onSetColor: { [weak self] id, color in
                                self?.onSetGroupColor?(id, color)
                            },
                            onUngroup: { [weak self] id in
                                self?.onUngroup?(id)
                            },
                            onCreateTabInGroup: { [weak self] id in
                                self?.onCreateTabInGroup?(id)
                            },
                            onCloseGroupTabs: { [weak self] id in
                                self?.onCloseGroupTabs?(id)
                            },
                            onFinishInlineRename: { [weak self] in
                                self?.onFinishInlineRename?()
                            }
                        )
                        groupHeaderViewsByID[groupID] = created
                        view = created
                    }
                case let .tab(id):
                    if let existing = rowViewsByID[id] {
                        view = existing
                    } else {
                        let created = TabRowView(
                            tabID: id,
                            theme: theme,
                            displayPreferences: displayPreferences,
                            onSelect: { [weak self] selectedID in
                                self?.onSelectTab?(selectedID)
                            },
                            onCloseTab: { [weak self] closedID in
                                self?.onCloseTab?(closedID)
                            },
                            onToggleSubagents: { [weak self] toggledID in
                                self?.onToggleSubagentTree?(toggledID)
                            },
                            onRenameTab: { [weak self] renamedID, newTitle in
                                self?.onRenameTab?(renamedID, newTitle)
                            },
                            onSetTag: { [weak self] taggedID, newTag in
                                self?.onSetTabTag?(taggedID, newTag)
                            },
                            onRequestNewGroup: { [weak self] tabID in
                                self?.onRequestNewGroup?(tabID)
                            },
                            onAssignToGroup: { [weak self] tabID, groupID in
                                self?.onAssignTabToGroup?(tabID, groupID)
                            },
                            onRemoveFromGroup: { [weak self] tabID in
                                self?.onRemoveTabFromGroup?(tabID)
                            },
                            onRequestRenameGroup: { [weak self] groupID in
                                guard let self else { return }
                                if !self.beginInlineRename(forGroupID: groupID) {
                                    self.onRequestRenameGroup?(groupID)
                                }
                            },
                            onSetGroupColor: { [weak self] groupID, color in
                                self?.onSetGroupColor?(groupID, color)
                            },
                            onUngroup: { [weak self] groupID in
                                self?.onUngroup?(groupID)
                            },
                            onCopyWorkingDirectory: { [weak self] tabID in
                                self?.onCopyWorkingDirectory?(tabID)
                            },
                            onFinishInlineRename: { [weak self] in
                                self?.onFinishInlineRename?()
                            },
                            availableGroupsProvider: { [weak self] in
                                self?.latestGroups ?? []
                            }
                        )
                        rowViewsByID[id] = created
                        view = created
                    }
                case let .subagent(key):
                    if let existing = subagentViewsByKey[key] {
                        view = existing
                    } else {
                        let created = SubagentRowView(
                            parentTabID: key.tabID,
                            subagentID: key.subagentID,
                            theme: theme,
                            displayPreferences: displayPreferences,
                            onSelectSubagent: { [weak self] tabID, subagentID in
                                guard let self else { return }
                                if let handler = self.onSelectSubagent {
                                    handler(tabID, subagentID)
                                } else {
                                    self.onSelectTab?(tabID)
                                }
                            },
                            onFocusTab: { [weak self] selectedID in
                                self?.onSelectTab?(selectedID)
                            },
                            onToggleTree: { [weak self] toggledID in
                                self?.onToggleSubagentTree?(toggledID)
                            }
                        )
                        subagentViewsByKey[key] = created
                        view = created
                    }
                }
                stackView.addArrangedSubview(view)
                if itemWidthConstraints[itemKey] == nil {
                    let constraint = view.widthAnchor.constraint(equalTo: stackView.widthAnchor)
                    constraint.isActive = true
                    itemWidthConstraints[itemKey] = constraint
                }
            }
            orderedItems = nextItems
        }

        if spacingChanged {
            orderedGroupMembership = nextGroupMembership
            // Keep layer group headers & their member tabs/subagents tightly bonded while adding
            // clear breathing room between separate groups and ungrouped tabs.
            for (index, itemKey) in orderedItems.enumerated() {
                let currentGroup = orderedGroupMembership[index]
                let nextKey = (index + 1 < orderedItems.count) ? orderedItems[index + 1] : nil
                let nextGroup = (index + 1 < orderedGroupMembership.count) ? orderedGroupMembership[index + 1] : nil

                switch (itemKey, nextKey) {
                case let (.groupHeader(gid), .tab):
                    if let view = groupHeaderViewsByID[gid] {
                        stackView.setCustomSpacing(0, after: view)
                    }
                case let (.groupHeader(gid), _):
                    if let view = groupHeaderViewsByID[gid] {
                        stackView.setCustomSpacing(4, after: view)
                    }
                case let (.tab(id), .subagent):
                    if let view = rowViewsByID[id] {
                        stackView.setCustomSpacing(currentGroup != nil ? 0 : 1, after: view)
                    }
                case let (.tab(id), .groupHeader):
                    if let view = rowViewsByID[id] {
                        stackView.setCustomSpacing(6, after: view)
                    }
                case let (.tab(id), .tab):
                    if let view = rowViewsByID[id] {
                        let spacing: CGFloat
                        if currentGroup != nil && currentGroup == nextGroup {
                            spacing = 0
                        } else if currentGroup != nil {
                            spacing = 6
                        } else {
                            spacing = 2
                        }
                        stackView.setCustomSpacing(spacing, after: view)
                    }
                case let (.tab(id), nil):
                    if let view = rowViewsByID[id] {
                        stackView.setCustomSpacing(2, after: view)
                    }
                case let (.subagent(key), .subagent):
                    if let view = subagentViewsByKey[key] {
                        stackView.setCustomSpacing(0, after: view)
                    }
                case let (.subagent(key), .tab):
                    if let view = subagentViewsByKey[key] {
                        let spacing: CGFloat = (currentGroup != nil && currentGroup == nextGroup) ? 0 : (currentGroup != nil ? 6 : 4)
                        stackView.setCustomSpacing(spacing, after: view)
                    }
                case let (.subagent(key), .groupHeader):
                    if let view = subagentViewsByKey[key] {
                        stackView.setCustomSpacing(6, after: view)
                    }
                case let (.subagent(key), nil):
                    if let view = subagentViewsByKey[key] {
                        stackView.setCustomSpacing(2, after: view)
                    }
                }
            }
        }

        for groupID in validGroupIDs {
            guard let group = groupsByID[groupID] else { continue }
            let stats = groupStatsByID[groupID] ?? GroupRenderStats()
            groupHeaderViewsByID[groupID]?.configure(
                group: group,
                memberCount: stats.memberCount,
                hasWaiting: stats.hasWaiting,
                hasRunning: stats.hasRunning,
                hasUnreadCompleted: stats.hasUnreadCompleted,
                hasActiveMember: stats.hasActiveMember,
                displayPreferences: displayPreferences
            )
        }

        var anyRowHeightChanged = false
        for snapshot in renderedSnapshots {
            let oneBasedIndex = tabIndexByID[snapshot.id] ?? 1
            let isLastInGroup = (!isInboxMode && snapshot.groupID.flatMap { groupStatsByID[$0]?.lastTabID } == snapshot.id)
            let hasVisibleSubagents = (visibleSubagentCountByTab[snapshot.id] ?? 0) > 0
            if rowViewsByID[snapshot.id]?.configure(
                snapshot: snapshot,
                index: oneBasedIndex,
                totalCount: totalTabCount,
                isInboxMode: isInboxMode,
                isLastInGroup: isLastInGroup,
                hasVisibleSubagents: hasVisibleSubagents,
                displayPreferences: displayPreferences
            ) == true {
                anyRowHeightChanged = true
            }
        }
        for (key, item) in subagentItemsByKey {
            let isSelected = (selectedSubagentByTab[key.tabID] == item.node.id)
            subagentViewsByKey[key]?.configure(
                item: item,
                isSelected: isSelected,
                groupColor: subagentGroupColorByKey[key],
                isLastInGroup: subagentIsLastInGroupByKey[key] ?? false,
                displayPreferences: displayPreferences
            )
        }

        if itemsChanged || spacingChanged || anyRowHeightChanged {
            needsRowHoverSyncAfterLayout = true
            stackView.needsLayout = true
        }
    }

    private func updateHoverToolbarVisibility(animated: Bool) {
        let showToolbar = isRailHovered || isInboxMode
        let targetAlpha: CGFloat = showToolbar ? 1.0 : 0.0
        idleAttentionDot.isHidden = showToolbar || !hasAttentionItems

        if animated {
            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = MotionTokens.hoverRevealDuration
                hoverToolbar.animator().alphaValue = targetAlpha
            }
        } else {
            hoverToolbar.alphaValue = targetAlpha
        }
    }

    private func makeNewTabMenu() -> NSMenu {
        let menu = NSMenu()

        let shellItem = NSMenuItem(
            title: "New Shell Tab",
            action: #selector(handleNewTabMenuItem(_:)),
            keyEquivalent: "t"
        )
        shellItem.keyEquivalentModifierMask = [.command]
        shellItem.target = self
        shellItem.representedObject = TabLaunchProfile.shell()
        menu.addItem(shellItem)

        menu.addItem(.separator())

        let defaultAgent = displayPreferences.defaultAgent
        let orderedAgents = AgentKind.orderedCodingAgents(defaultFirst: defaultAgent)

        for agent in orderedAgents {
            let isDefault = (agent == defaultAgent)
            let title = isDefault
                ? "\(agent.displayName.capitalized) (Default)"
                : agent.displayName.capitalized
            let item = NSMenuItem(
                title: title,
                action: #selector(handleNewTabMenuItem(_:)),
                keyEquivalent: isDefault ? "T" : ""
            )
            if isDefault {
                item.keyEquivalentModifierMask = [.command, .shift]
            }
            item.target = self
            item.representedObject = TabLaunchProfile.agent(agent)
            menu.addItem(item)
        }
        return menu
    }

    @objc private func handleNewTabMenuItem(_ sender: NSMenuItem) {
        guard let profile = sender.representedObject as? TabLaunchProfile else { return }
        onCreateTab?(profile)
    }

    // MARK: - Hover Tracking

    public func syncHoverStateFromCursor() {
        let inside = isCursorCurrentlyInside()
        if isRailHovered != inside {
            isRailHovered = inside
            updateHoverToolbarVisibility(animated: false)
        }
        addButton.refreshHoverStateFromCursor(rebuildTrackingArea: true)
        inboxButton.refreshHoverStateFromCursor(rebuildTrackingArea: true)
        hideSidebarButton.refreshHoverStateFromCursor(rebuildTrackingArea: true)
        refreshVisibleRowHoverStatesIfKey(rebuildTrackingAreas: true)
    }

    @objc private func handleScrollViewBoundsDidChange(_: Notification) {
        refreshVisibleRowHoverStatesIfKey(rebuildTrackingAreas: false)
    }

    private var isWindowEffectivelyKey: Bool {
        guard let window else { return false }
        if let override = HoverTrackingView.cursorOverrideForTesting(in: window) {
            return override.isKeyWindow
        }
        return window.isKeyWindow
    }

    private func refreshVisibleRowHoverStatesIfKey(rebuildTrackingAreas: Bool) {
        guard !isHiddenOrHasHiddenAncestor, isWindowEffectivelyKey else { return }
        for header in groupHeaderViewsByID.values {
            header.refreshHoverStateFromCursor(rebuildTrackingArea: rebuildTrackingAreas)
        }
        for row in rowViewsByID.values {
            if rebuildTrackingAreas {
                row.layoutSubtreeIfNeeded()
            }
            row.refreshHoverStateFromCursor(rebuildTrackingArea: rebuildTrackingAreas)
        }
        for subRow in subagentViewsByKey.values {
            subRow.refreshHoverStateFromCursor(rebuildTrackingArea: rebuildTrackingAreas)
        }
    }

    public override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let trackingArea {
            removeTrackingArea(trackingArea)
        }

        let inside = isCursorCurrentlyInside()
        if isRailHovered != inside {
            isRailHovered = inside
            updateHoverToolbarVisibility(animated: false)
        }

        var options: NSTrackingArea.Options = [
            .mouseEnteredAndExited,
            .activeAlways,
            .inVisibleRect,
        ]
        if inside {
            options.insert(.assumeInside)
        }

        let area = NSTrackingArea(
            rect: bounds,
            options: options,
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        trackingArea = area
    }

    private func isCursorCurrentlyInside() -> Bool {
        guard let window, !isHiddenOrHasHiddenAncestor, bounds.width > 0, bounds.height > 0 else {
            return false
        }
        let activeRect = bounds.intersection(visibleRect)
        guard !activeRect.isNull, !activeRect.isEmpty else { return false }
        let windowPoint = HoverTrackingView.cursorOverrideForTesting(in: window)?.pointInWindow
            ?? window.mouseLocationOutsideOfEventStream
        let point = convert(windowPoint, from: nil)
        return activeRect.contains(point)
    }

    public override func mouseEntered(with _: NSEvent) {
        guard !isRailHovered else { return }
        isRailHovered = true
        updateHoverToolbarVisibility(animated: true)
    }

    public override func mouseDown(with event: NSEvent) {
        window?.commitActiveTextEditor()
        super.mouseDown(with: event)
    }

    public override func mouseExited(with _: NSEvent) {
        guard isRailHovered else { return }
        isRailHovered = false
        updateHoverToolbarVisibility(animated: true)
    }
}
