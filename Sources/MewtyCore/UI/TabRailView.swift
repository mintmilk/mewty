import AppKit
import Foundation
import QuartzCore

@MainActor
final class LayoutNotifyingStackView: NSStackView {
    var onDidLayout: (() -> Void)?

    override func layout() {
        super.layout()
        onDidLayout?()
    }
}

/// Minimalist collapsible left conversation rail (`188pt` default width):
/// - Quiet chrome at rest; hovering reveals `+` (New Tab / Agent menu), `Bell` (Inbox view),
///   and `Hide Sidebar` (`⌘\`) pixel-aligned with macOS traffic lights.
/// - Flat tab rows with optional colored-subheading tab groups + collapsible `Main Agent -> Subagent` hierarchy.
/// - Dispatches all user interactions through a single typed `onAction: ((TabRailAction) -> Void)?`.
@MainActor
public final class TabRailView: NSView {
    public static let defaultWidth: CGFloat = 188

    public var onAction: ((TabRailAction) -> Void)?

    public private(set) var isInboxMode = false

    private var theme: MewtyTheme
    private var displayPreferences: ChromeDisplayPreferences

    let materialBackdrop = ChromeMaterialBackdropView(region: .sidebar)
    private let dragHeader = WindowDragHeaderView()
    let hoverToolbar = NSStackView()
    let addButton: IconButton
    let inboxButton: IconButton
    let hideSidebarButton: IconButton
    private let idleAttentionDot = StatusDotView(diameter: 6)

    private let inboxBanner = NSView()
    private let inboxTitleField = NSTextField(labelWithString: "INBOX")
    private let emptyInboxLabel = NSTextField(labelWithString: "All caught up")

    let scrollView = NSScrollView()
    private let documentContainer = FlippedView()
    let stackView = LayoutNotifyingStackView()
    /// Shows where a dragged tab or group goes if it is let go.
    let dropIndicator = NSView()
    private var drag: (item: TabRailContent.ReorderItem, pointInWindow: NSPoint)?
    private var dimmedDragRowIDs: Set<TabRailContent.EntryID> = []
    private var highlightedDropGroupID: UUID?

    private var dragHeaderHeightConstraint: NSLayoutConstraint?
    private var hoverToolbarCenterYConstraint: NSLayoutConstraint?
    private var idleAttentionDotCenterYConstraint: NSLayoutConstraint?
    private var inboxBannerHeightConstraint: NSLayoutConstraint?
    private lazy var rows = StackRowList<TabRailContent.EntryID>(in: stackView)
    private var latestSnapshots: [TabSnapshot] = []
    private var latestGroups: [TabGroup] = []
    private var hasWaitingAttention = false
    private var hasAttentionItems = false
    private let hover = HoverReveal()
    private var needsRowHoverSyncAfterLayout = false
    private var isRefreshingHoverInLayout = false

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
        applyTheme(theme)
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
        hover.onChange = { [weak self] in self?.updateHoverToolbarVisibility(animated: $0) }

        addSubview(materialBackdrop)
        NSLayoutConstraint.activate([
            materialBackdrop.topAnchor.constraint(equalTo: topAnchor),
            materialBackdrop.leadingAnchor.constraint(equalTo: leadingAnchor),
            materialBackdrop.trailingAnchor.constraint(equalTo: trailingAnchor),
            materialBackdrop.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])

        dragHeader.translatesAutoresizingMaskIntoConstraints = false
        addSubview(dragHeader)

        updateAddButtonTooltip()
        addButton.setAccessibilityIdentifier("tabRail.addButton")
        addButton.onClick = { [weak self] in
            self?.onAction?(.createTab(.shell()))
        }
        addButton.rightClickMenuProvider = { [weak self] in
            self?.makeNewTabMenu() ?? NSMenu()
        }

        inboxButton.setAccessibilityIdentifier("tabRail.inboxButton")
        inboxButton.toolTip = "Notifications & Inbox (\(Shortcut.toggleInbox))"
        inboxButton.onClick = { [weak self] in
            self?.toggleInboxMode()
        }

        hideSidebarButton.setAccessibilityIdentifier("tabRail.hideSidebarButton")
        hideSidebarButton.toolTip = "Hide Sidebar (\(Shortcut.toggleSidebar))"
        hideSidebarButton.onClick = { [weak self] in
            self?.onAction?(.hideSidebar)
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

        idleAttentionDot.isHidden = true
        dragHeader.addSubview(idleAttentionDot)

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
        scrollView.hasVerticalScroller = true
        scrollView.scrollerStyle = .overlay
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
            guard let self, self.needsRowHoverSyncAfterLayout, !self.isRefreshingHoverInLayout else { return }
            self.needsRowHoverSyncAfterLayout = false
            self.isRefreshingHoverInLayout = true
            defer { self.isRefreshingHoverInLayout = false }
            self.refreshVisibleRowHoverStatesIfKey(rebuildTrackingAreas: true)
        }
        documentContainer.addSubview(stackView)

        dropIndicator.wantsLayer = true
        dropIndicator.layer?.cornerRadius = 1
        dropIndicator.isHidden = true
        documentContainer.addSubview(dropIndicator)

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

    // MARK: - What Is Listed

    var visibleGroupIDs: [UUID] {
        rows.ids.compactMap { if case let .groupHeader(id) = $0 { id } else { nil } }
    }

    var visibleTabIDs: [UUID] {
        rows.ids.compactMap { if case let .tab(id) = $0 { id } else { nil } }
    }

    var visibleSubagentIDs: [String] {
        rows.ids.compactMap { if case let .subagent(_, id) = $0 { id } else { nil } }
    }

    var groupHeaderViewsByID: [UUID: TabGroupHeaderView] {
        Dictionary(uniqueKeysWithValues: visibleGroupIDs.compactMap { id in
            (rows[.groupHeader(id)] as? TabGroupHeaderView).map { (id, $0) }
        })
    }

    var rowViewsByID: [UUID: TabRowView] {
        Dictionary(uniqueKeysWithValues: visibleTabIDs.compactMap { id in
            (rows[.tab(id)] as? TabRowView).map { (id, $0) }
        })
    }

    private var rowViews: [any TabRailRow] {
        rows.views.compactMap { $0 as? any TabRailRow }
    }

    public func beginInlineRename(forTabID id: UUID) {
        guard let row = rows[.tab(id)] as? TabRowView else { return }
        row.scrollToVisible(row.bounds)
        row.beginInlineRename()
    }

    public func beginInlineRename(forGroupID id: UUID) {
        guard let header = rows[.groupHeader(id)] as? TabGroupHeaderView else { return }
        header.scrollToVisible(header.bounds)
        header.beginInlineRename()
    }

    func subagentRowView(tabID: UUID, subagentID: String) -> SubagentRowView? {
        rows[.subagent(tabID: tabID, subagentID: subagentID)] as? SubagentRowView
    }

    /// Scrolls the specified tab (or subagent row) into the visible scroll viewport after layout,
    /// without altering scroll position on unrelated background updates.
    public func revealEntry(tabID: UUID, subagentID: String? = nil) {
        layoutSubtreeIfNeeded()
        let entryID: TabRailContent.EntryID = if let subagentID,
            rows[.subagent(tabID: tabID, subagentID: subagentID)] != nil
        {
            .subagent(tabID: tabID, subagentID: subagentID)
        } else {
            .tab(tabID)
        }
        guard let targetRow = rows[entryID] else { return }
        let rowFrameInDoc = targetRow.convert(targetRow.bounds, to: documentContainer)
        documentContainer.scrollToVisible(rowFrameInDoc.insetBy(dx: 0, dy: -4))
        scrollView.reflectScrolledClipView(scrollView.contentView)
    }

    /// Returns whether `tabID` (and optional `subagentID`) is currently listed in the rail.
    public func containsVisibleEntry(tabID: UUID, subagentID: String? = nil) -> Bool {
        if let subagentID {
            return rows[.subagent(tabID: tabID, subagentID: subagentID)] != nil
        }
        return rows[.tab(tabID)] != nil
    }

    // MARK: - Theme & Preferences

    public func applyDisplayPreferences(_ preferences: ChromeDisplayPreferences) {
        guard displayPreferences != preferences else { return }
        let previous = displayPreferences
        displayPreferences = preferences

        if previous.defaultAgent != preferences.defaultAgent {
            updateAddButtonTooltip()
        }
        if previous.showTabShortcutNumbers != preferences.showTabShortcutNumbers {
            renderRows()
        }
    }

    public func applyTheme(
        _ theme: MewtyTheme,
        accessibility: AccessibilityDisplayOptions = .current
    ) {
        let changed = (self.theme != theme)
        self.theme = theme
        updateAddButtonTooltip()

        materialBackdrop.apply(theme: theme, accessibility: accessibility)
        CATransaction.withoutActions {
            layer?.backgroundColor = NSColor.clear.cgColor
            dropIndicator.layer?.backgroundColor = theme.accent.cgColor
            inboxTitleField.textColor = theme.tertiary.nsColor
            emptyInboxLabel.textColor = theme.tertiary.nsColor
        }
        updateAttentionIndicatorColors()

        guard changed || addButton.superview != nil else { return }
        addButton.applyTheme(theme)
        inboxButton.applyTheme(theme)
        hideSidebarButton.applyTheme(theme)

        for row in rowViews {
            row.applyTheme(theme)
        }
    }

    private func updateAddButtonTooltip() {
        let defaultAgent = displayPreferences.defaultAgent.displayTitle
        addButton.toolTip = "New Tab (\(Shortcut.newTab)) · \(Shortcut.newDefaultAgentTab) \(defaultAgent) · Right-click for Agents"
    }

    // MARK: - Inbox Mode & Snapshot Updates

    public func toggleInboxMode() {
        setInboxMode(!isInboxMode)
    }

    public func setInboxMode(_ enabled: Bool) {
        guard isInboxMode != enabled else { return }
        cancelDrag()
        isInboxMode = enabled
        inboxButton.isActiveHighlight = enabled
        inboxButton.setSymbol(enabled ? "bell.fill" : "bell")
        inboxBanner.isHidden = !enabled
        inboxBannerHeightConstraint?.constant = enabled ? 22 : 0
        renderRows()
        updateHoverToolbarVisibility(animated: true)
    }

    public func update(snapshots: [TabSnapshot]) {
        latestSnapshots = snapshots
        syncAttentionIndicators()
        renderRows()
        updateHoverToolbarVisibility(animated: false)
    }

    /// Fast path for a single-tab metadata update in normal mode when the rail is visible.
    /// Returns `false` when the caller should fall back to a full snapshot refresh (e.g. Inbox
    /// mode where priority ordering or membership may change, or an unknown tab ID).
    @discardableResult
    func updateTab(snapshot: TabSnapshot) -> Bool {
        guard !isHidden, !isInboxMode,
              let index = latestSnapshots.firstIndex(where: { $0.id == snapshot.id })
        else { return false }

        let previous = latestSnapshots[index]
        latestSnapshots[index] = snapshot
        syncAttentionIndicators()
        updateHoverToolbarVisibility(animated: false)

        let oldSubagents = previous.listedSubagents(inInbox: false)
        let newSubagents = snapshot.listedSubagents(inInbox: false)
        let oldShowsSubagents = !oldSubagents.isEmpty && previous.isSubagentTreeExpanded
        let newShowsSubagents = !newSubagents.isEmpty && snapshot.isSubagentTreeExpanded
        let structureChanged = previous.group != snapshot.group
            || oldShowsSubagents != newShowsSubagents
            || (newShowsSubagents && oldSubagents.inOrder.map(\.id) != newSubagents.inOrder.map(\.id))

        if structureChanged {
            renderRows()
            return true
        }

        if let group = snapshot.group, group.isCollapsed {
            let members = latestSnapshots.filter { $0.group?.id == group.id }
            (rows[.groupHeader(group.id)] as? TabGroupHeaderView)?.configure(
                group: group,
                memberCount: members.count,
                collapsedStatus: TabGroupHeaderView.collapsedStatus(for: members),
                hasActiveMember: members.contains(where: \.isActive)
            )
            return true
        }

        guard let tabRow = rows[.tab(snapshot.id)] as? TabRowView else {
            renderRows()
            return true
        }
        let heightChanged = tabRow.configure(
            snapshot: snapshot,
            index: index + 1,
            isInboxMode: false,
            availableGroups: latestGroups,
            displayableSubagentCount: newSubagents.count,
            effectiveSubagentExpanded: newShowsSubagents,
            displayPreferences: displayPreferences
        )
        if newShowsSubagents {
            let nodes = newSubagents.inOrder
            let lastID = nodes.last?.id
            for node in nodes {
                (rows[.subagent(tabID: snapshot.id, subagentID: node.id)] as? SubagentRowView)?.configure(
                    node: node,
                    isLast: node.id == lastID,
                    isSelected: snapshot.selectedSubagentID == node.id,
                    isParentTreeExpanded: snapshot.isSubagentTreeExpanded
                )
            }
        }
        if heightChanged {
            needsRowHoverSyncAfterLayout = true
            stackView.needsLayout = true
            if let drag {
                dragItem(drag.item, .moved(drag.pointInWindow))
            }
        }
        return true
    }

    private func syncAttentionIndicators() {
        hasWaitingAttention = latestSnapshots.contains(where: \.isWaitingForIntervention)
        hasAttentionItems = latestSnapshots.contains(where: \.needsAttention)
        inboxButton.showsBadgeDot = hasAttentionItems
        updateAttentionIndicatorColors()
    }

    private func updateAttentionIndicatorColors() {
        let tone: StatusDotTone = hasWaitingAttention ? .attention : .completed
        idleAttentionDot.configure(tone: tone, theme: theme)
        inboxButton.badgeColor = theme.dotColor(for: tone)
    }

    private func renderRows() {
        guard !isHidden else { return }
        let content = TabRailContent(tabs: latestSnapshots, isInbox: isInboxMode)
        latestGroups = content.groups
        emptyInboxLabel.isHidden = !isInboxMode || !content.entries.isEmpty

        var hasMovedRows = rows.show(content.entries.map(\.id), makeRow: makeRow)
        for (index, entry) in content.entries.enumerated()
            where rows.setSpacing(content.spacing(afterEntryAt: index), after: entry.id)
        {
            hasMovedRows = true
        }
        for entry in content.entries where configureRow(for: entry, in: content) {
            hasMovedRows = true
        }

        if hasMovedRows {
            needsRowHoverSyncAfterLayout = true
            stackView.needsLayout = true
        }
        if let drag {
            dragItem(drag.item, .moved(drag.pointInWindow))
        }
    }

    private func makeRow(for id: TabRailContent.EntryID) -> NSView {
        let onRailAction: (TabRailAction) -> Void = { [weak self] action in
            self?.onAction?(action)
        }
        return switch id {
        case let .groupHeader(groupID):
            TabGroupHeaderView(
                groupID: groupID,
                theme: theme,
                onRailAction: onRailAction,
                onReorder: { [weak self] in self?.dragItem(.group(groupID), $0) }
            )
        case let .tab(tabID):
            TabRowView(
                tabID: tabID,
                theme: theme,
                displayPreferences: displayPreferences,
                onRailAction: onRailAction,
                onReorder: { [weak self] in self?.dragItem(.tab(tabID), $0) }
            )
        case let .subagent(tabID, subagentID):
            SubagentRowView(
                parentTabID: tabID,
                subagentID: subagentID,
                theme: theme,
                onRailAction: onRailAction
            )
        }
    }

    // MARK: - Reordering by Drag

    private enum VisualTopLevelBlock {
        case ungroupedTab(id: UUID, frame: NSRect)
        case group(
            group: TabGroup,
            headerFrame: NSRect,
            frame: NSRect,
            members: [(tabID: UUID, frame: NSRect)]
        )

        var frame: NSRect {
            switch self {
            case let .ungroupedTab(_, frame): frame
            case let .group(_, _, frame, _): frame
            }
        }
    }

    private struct TabDropResolution {
        enum Visual {
            case line(y: CGFloat, indented: Bool, color: MewtyColor, highlightedGroupID: UUID?)
            case capsule(groupID: UUID)
        }

        let target: TabDropTarget
        let visual: Visual
    }

    @discardableResult
    func cancelDrag() -> Bool {
        guard let drag else { return false }
        (rows[drag.item.entryID] as? HoverTrackingView)?.setPressedState(false)
        endDrag()
        return true
    }

    private func dragItem(_ item: TabRailContent.ReorderItem, _ event: RailReorderEvent) {
        switch event {
        case let .moved(point):
            guard !isInboxMode, rows[item.entryID] != nil else { return endDrag() }
            let content = TabRailContent(tabs: latestSnapshots, isInbox: isInboxMode)
            let siblings = content.siblings(of: item)
            guard let current = siblings.firstIndex(where: { $0.item == item }) else { return endDrag() }
            drag = (item, point)
            updateDimmedDragRows(to: Set(siblings[current].rows))

            switch item {
            case let .tab(tabID):
                if let resolution = tabDropTarget(forTab: tabID, in: content, at: point) {
                    applyTabDropVisual(resolution.visual)
                } else {
                    dropIndicator.isHidden = true
                    updateDropGroupHighlight(nil)
                }
            case let .group(groupID):
                updateDropGroupHighlight(nil)
                let target = groupDropTarget(forGroup: groupID, in: content, siblings: siblings, current: current, at: point)
                dropIndicator.isHidden = target == nil
                if let target {
                    CATransaction.withoutActions {
                        dropIndicator.layer?.backgroundColor = theme.accent.cgColor
                    }
                    dropIndicator.frame = NSRect(x: stackView.frame.minX, y: target.lineY - 1, width: stackView.frame.width, height: 2)
                }
            }
        case let .released(point):
            guard drag?.item == item else { return }
            endDrag()
            let content = TabRailContent(tabs: latestSnapshots, isInbox: isInboxMode)
            switch item {
            case let .tab(tabID):
                if let resolution = tabDropTarget(forTab: tabID, in: content, at: point) {
                    onAction?(.moveTab(id: tabID, to: resolution.target))
                }
            case let .group(groupID):
                let siblings = content.siblings(of: item)
                if let current = siblings.firstIndex(where: { $0.item == item }),
                   let target = groupDropTarget(forGroup: groupID, in: content, siblings: siblings, current: current, at: point)
                {
                    onAction?(.moveGroup(id: groupID, to: target.index))
                }
            }
        case .cancelled:
            endDrag()
        }
    }

    private func applyTabDropVisual(_ visual: TabDropResolution.Visual) {
        switch visual {
        case let .line(y, indented, color, highlightedGroupID):
            let indent: CGFloat = indented ? 10 : 0
            CATransaction.withoutActions {
                dropIndicator.layer?.backgroundColor = color.cgColor
            }
            dropIndicator.isHidden = false
            dropIndicator.frame = NSRect(
                x: stackView.frame.minX + indent,
                y: y - 1,
                width: max(0, stackView.frame.width - indent),
                height: 2
            )
            updateDropGroupHighlight(highlightedGroupID.map { ($0, .subtle) })
        case let .capsule(groupID):
            dropIndicator.isHidden = true
            updateDropGroupHighlight((groupID, .capsule))
        }
    }

    private func updateDropGroupHighlight(_ next: (groupID: UUID, style: TabGroupHeaderView.DropHighlight)?) {
        if let previous = highlightedDropGroupID, previous != next?.groupID {
            (rows[.groupHeader(previous)] as? TabGroupHeaderView)?.setDropHighlight(.inactive)
        }
        if let next {
            (rows[.groupHeader(next.groupID)] as? TabGroupHeaderView)?.setDropHighlight(next.style)
            highlightedDropGroupID = next.groupID
        } else {
            highlightedDropGroupID = nil
        }
    }

    private func updateDimmedDragRows(to nextIDs: Set<TabRailContent.EntryID>) {
        for id in dimmedDragRowIDs where !nextIDs.contains(id) {
            rows[id]?.alphaValue = 1
        }
        for id in nextIDs {
            rows[id]?.alphaValue = 0.5
        }
        dimmedDragRowIDs = nextIDs
    }

    private func endDrag() {
        for id in dimmedDragRowIDs {
            rows[id]?.alphaValue = 1
        }
        dimmedDragRowIDs.removeAll()
        updateDropGroupHighlight(nil)
        drag = nil
        dropIndicator.isHidden = true
    }

    private func visualTopLevelBlocks(in content: TabRailContent) -> [VisualTopLevelBlock] {
        var blocks: [VisualTopLevelBlock] = []
        for entry in content.entries {
            guard let frame = frameInDocument(entry.id) else { continue }
            switch entry {
            case let .groupHeader(group, _):
                blocks.append(.group(group: group, headerFrame: frame, frame: frame, members: []))
            case let .tab(tab, _, _, _):
                if let group = tab.group,
                   case let .group(lastGroup, headerFrame, groupFrame, members) = blocks.last,
                   lastGroup.id == group.id
                {
                    blocks[blocks.count - 1] = .group(
                        group: lastGroup,
                        headerFrame: headerFrame,
                        frame: groupFrame.union(frame),
                        members: members + [(tab.id, frame)]
                    )
                } else {
                    blocks.append(.ungroupedTab(id: tab.id, frame: frame))
                }
            case let .subagent(_, _, tab):
                if let group = tab.group,
                   case let .group(lastGroup, headerFrame, groupFrame, members) = blocks.last,
                   lastGroup.id == group.id
                {
                    var updatedMembers = members
                    if let lastMemberIdx = updatedMembers.indices.last, updatedMembers[lastMemberIdx].tabID == tab.id {
                        updatedMembers[lastMemberIdx].frame = updatedMembers[lastMemberIdx].frame.union(frame)
                    }
                    blocks[blocks.count - 1] = .group(
                        group: lastGroup,
                        headerFrame: headerFrame,
                        frame: groupFrame.union(frame),
                        members: updatedMembers
                    )
                } else if case let .ungroupedTab(lastTabID, tabFrame) = blocks.last, lastTabID == tab.id {
                    blocks[blocks.count - 1] = .ungroupedTab(id: lastTabID, frame: tabFrame.union(frame))
                }
            }
        }
        return blocks
    }

    /// Resolves where a dragged tab lands:
    /// - Inside an expanded group (`header.minY + 5 ... group.maxY + 4`): indented group-colored line + subtle header wash.
    /// - On a collapsed group header's middle zone: capsule highlight on the header (no line), appending into that group.
    /// - Anywhere outside groups (including the 14pt section gaps): full-width accent line at the top-level ungrouped slot.
    private func tabDropTarget(
        forTab tabID: UUID,
        in content: TabRailContent,
        at pointInWindow: NSPoint
    ) -> TabDropResolution? {
        documentContainer.layoutSubtreeIfNeeded()
        let pointerY = documentContainer.convert(pointInWindow, from: nil).y
        let blocks = visualTopLevelBlocks(in: content)
        guard !blocks.isEmpty else { return nil }

        let sourceGroupID = latestSnapshots.first { $0.id == tabID }?.group?.id
        let sourceTopLevelIndex: Int? = if sourceGroupID == nil {
            blocks.firstIndex {
                if case let .ungroupedTab(id, _) = $0 { return id == tabID }
                return false
            }
        } else {
            nil
        }

        let maxLineY = max(1, documentContainer.bounds.height - 1)
        func clampedY(_ y: CGFloat) -> CGFloat {
            min(max(y, 1), maxLineY)
        }

        for block in blocks {
            guard case let .group(group, headerFrame, groupFrame, members) = block else { continue }
            if group.isCollapsed {
                let edgeMargin = min(5, headerFrame.height * 0.22)
                if pointerY >= headerFrame.minY + edgeMargin && pointerY <= headerFrame.maxY - edgeMargin {
                    return TabDropResolution(
                        target: .inGroup(groupID: group.id, index: Int.max),
                        visual: .capsule(groupID: group.id)
                    )
                }
                continue
            }

            let interiorTop = headerFrame.minY + 5
            let interiorBottom = groupFrame.maxY + 4
            guard pointerY >= interiorTop && pointerY <= interiorBottom else { continue }

            let remainingMembers = members.filter { $0.tabID != tabID }
            if remainingMembers.isEmpty {
                return nil
            }

            let index = remainingMembers.filter { $0.frame.midY < pointerY }.count
            if sourceGroupID == group.id,
               let currentIndex = members.firstIndex(where: { $0.tabID == tabID }),
               index == currentIndex
            {
                return nil
            }

            let rawLineY: CGFloat = if index == 0 {
                remainingMembers[0].frame.minY
            } else if index == remainingMembers.count {
                remainingMembers[remainingMembers.count - 1].frame.maxY + 1
            } else {
                (remainingMembers[index - 1].frame.maxY + remainingMembers[index].frame.minY) / 2
            }

            return TabDropResolution(
                target: .inGroup(groupID: group.id, index: index),
                visual: .line(
                    y: clampedY(rawLineY),
                    indented: true,
                    color: group.color.color(for: theme),
                    highlightedGroupID: group.id
                )
            )
        }

        let remainingBlocks = blocks.filter { block in
            switch block {
            case let .ungroupedTab(id, _):
                return id != tabID
            case let .group(group, _, _, members):
                if group.id == sourceGroupID {
                    return members.contains { $0.tabID != tabID }
                }
                return true
            }
        }
        let targetIndex = remainingBlocks.filter { $0.frame.midY < pointerY }.count
        if sourceGroupID == nil, targetIndex == sourceTopLevelIndex {
            return nil
        }

        let visualSlot = blocks.filter { $0.frame.midY < pointerY }.count
        let rawLineY: CGFloat = if visualSlot == 0 {
            1
        } else if visualSlot == blocks.count {
            maxLineY
        } else {
            (blocks[visualSlot - 1].frame.maxY + blocks[visualSlot].frame.minY) / 2
        }

        return TabDropResolution(
            target: .topLevel(index: targetIndex),
            visual: .line(
                y: clampedY(rawLineY),
                indented: false,
                color: theme.accent,
                highlightedGroupID: nil
            )
        )
    }

    /// Where a dragged group goes if it is let go: past every top-level sibling whose middle the pointer has crossed.
    /// `nil` if it stays where it is.
    private func groupDropTarget(
        forGroup groupID: UUID,
        in content: TabRailContent,
        siblings: [(item: TabRailContent.ReorderItem, rows: [TabRailContent.EntryID])],
        current: Int,
        at pointInWindow: NSPoint
    ) -> (index: Int, lineY: CGFloat)? {
        documentContainer.layoutSubtreeIfNeeded()
        let pointerY = documentContainer.convert(pointInWindow, from: nil).y
        let item = TabRailContent.ReorderItem.group(groupID)

        let others = siblings.filter { $0.item != item }.map { sibling in
            sibling.rows.compactMap(frameInDocument).reduce(NSRect.null) { $0.union($1) }
        }
        let index = others.filter { $0.midY < pointerY }.count
        guard index != current else { return nil }

        let frames = content.entries.compactMap { frameInDocument($0.id) }
        let edge: CGFloat
        let gap: CGFloat
        if index > current {
            edge = others[index - 1].maxY
            gap = (frames.map(\.minY).filter { $0 >= edge }.min() ?? edge) - edge
        } else {
            edge = others[index].minY
            gap = (frames.map(\.maxY).filter { $0 <= edge }.max() ?? edge) - edge
        }
        let lineY = edge + gap / 2
        return (index, min(max(lineY, 1), documentContainer.bounds.height - 1))
    }

    private func frameInDocument(_ id: TabRailContent.EntryID) -> NSRect? {
        rows[id].map { documentContainer.convert($0.bounds, from: $0) }
    }

    /// Returns whether the height of the row changed.
    private func configureRow(for entry: TabRailContent.Entry, in content: TabRailContent) -> Bool {
        let row = rows[entry.id]
        switch entry {
        case let .groupHeader(group, members):
            (row as? TabGroupHeaderView)?.configure(
                group: group,
                memberCount: members.count,
                collapsedStatus: TabGroupHeaderView.collapsedStatus(for: members),
                hasActiveMember: members.contains(where: \.isActive)
            )
            return false
        case let .tab(tab, position, subagentCount, showsSubagents):
            return (row as? TabRowView)?.configure(
                snapshot: tab,
                index: position,
                isInboxMode: content.isInbox,
                availableGroups: content.groups,
                displayableSubagentCount: subagentCount,
                effectiveSubagentExpanded: showsSubagents,
                displayPreferences: displayPreferences
            ) == true
        case let .subagent(node, isLast, tab):
            (row as? SubagentRowView)?.configure(
                node: node,
                isLast: isLast,
                isSelected: tab.selectedSubagentID == node.id,
                isParentTreeExpanded: tab.isSubagentTreeExpanded
            )
            return false
        }
    }

    private func updateHoverToolbarVisibility(animated: Bool) {
        let showToolbar = hover.isHovered || isInboxMode
        idleAttentionDot.isHidden = showToolbar || !hasAttentionItems
        hoverToolbar.setRevealed(showToolbar, animated: animated)
    }

    private func makeNewTabMenu() -> NSMenu {
        let menu = NSMenu()

        let shellItem = NSMenuItem(
            title: "New Shell Tab",
            action: #selector(handleNewTabMenuItem(_:)),
            keyEquivalent: ""
        )
        shellItem.setShortcut(Shortcut.newTab.keys)
        shellItem.target = self
        shellItem.representedObject = TabLaunchProfile.shell()
        menu.addItem(shellItem)

        menu.addItem(.separator())

        let defaultAgent = displayPreferences.defaultAgent
        let orderedAgents = AgentKind.orderedCodingAgents(defaultFirst: defaultAgent)

        for agent in orderedAgents {
            let isDefault = (agent == defaultAgent)
            let title = isDefault
                ? "\(agent.displayTitle) (Default)"
                : agent.displayTitle
            let item = NSMenuItem(
                title: title,
                action: #selector(handleNewTabMenuItem(_:)),
                keyEquivalent: ""
            )
            if isDefault {
                item.setShortcut(Shortcut.newDefaultAgentTab.keys)
            }
            item.target = self
            item.representedObject = TabLaunchProfile.agent(agent)
            menu.addItem(item)
        }
        return menu
    }

    @objc private func handleNewTabMenuItem(_ sender: NSMenuItem) {
        guard let profile = sender.representedObject as? TabLaunchProfile else { return }
        onAction?(.createTab(profile))
    }

    // MARK: - Hover Tracking

    public func syncHoverStateFromCursor() {
        hover.syncWithPointer(over: self)
        addButton.refreshHoverStateFromCursor(rebuildTrackingArea: true)
        inboxButton.refreshHoverStateFromCursor(rebuildTrackingArea: true)
        hideSidebarButton.refreshHoverStateFromCursor(rebuildTrackingArea: true)
        refreshVisibleRowHoverStatesIfKey(rebuildTrackingAreas: true)
    }

    @objc private func handleScrollViewBoundsDidChange(_: Notification) {
        refreshVisibleRowHoverStatesIfKey(rebuildTrackingAreas: false)
    }

    private var isWindowEffectivelyKey: Bool {
        window.map { HoverTrackingView.cursorState($0).isKeyWindow } ?? false
    }

    private func refreshVisibleRowHoverStatesIfKey(rebuildTrackingAreas: Bool) {
        guard !isHiddenOrHasHiddenAncestor, isWindowEffectivelyKey else { return }
        for row in rowViews {
            row.refreshHoverStateFromCursor(rebuildTrackingArea: rebuildTrackingAreas)
        }
    }

    public override func viewDidHide() {
        super.viewDidHide()
        cancelDrag()
        hover.reset()
    }

    public override func viewWillMove(toWindow newWindow: NSWindow?) {
        super.viewWillMove(toWindow: newWindow)
        if newWindow == nil {
            cancelDrag()
            hover.removeTrackingArea(from: self)
            hover.reset()
        }
    }

    public override func updateTrackingAreas() {
        super.updateTrackingAreas()
        hover.updateTrackingArea(of: self)
    }

    public override func mouseDown(with event: NSEvent) {
        window?.commitActiveTextEditor()
        super.mouseDown(with: event)
    }
}

/// A row of the sidebar, whatever it stands for.
@MainActor
private protocol TabRailRow: HoverTrackingView {
    func applyTheme(_ theme: MewtyTheme)
}

extension TabGroupHeaderView: TabRailRow {}
extension TabRowView: TabRailRow {}
extension SubagentRowView: TabRailRow {}
