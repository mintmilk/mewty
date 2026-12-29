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

/// Minimalist collapsible left conversation rail (`188pt` default width):
/// - Quiet chrome at rest; hovering reveals `+` (New Tab / Agent menu), `Bell` (Inbox view),
///   and `Hide Sidebar` (`⌘\`) pixel-aligned with macOS traffic lights.
/// - Flat tab rows + collapsible `Main Agent -> Subagent` hierarchy with zero group/tag clutter.
/// - Dispatches all user interactions through a single typed `onAction: ((TabRailAction) -> Void)?`.
@MainActor
public final class TabRailView: NSView {
    private struct SubagentRowKey: Hashable {
        let tabID: UUID
        let subagentID: String
    }

    private enum RailItemKey: Hashable {
        case tab(UUID)
        case subagent(SubagentRowKey)
    }

    public static let defaultWidth: CGFloat = 188

    public var onAction: ((TabRailAction) -> Void)?

    public private(set) var isInboxMode = false

    private var theme: MewtyTheme
    private var displayPreferences: ChromeDisplayPreferences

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
    private var rowViewsByID: [UUID: TabRowView] = [:]
    private var subagentViewsByKey: [SubagentRowKey: SubagentRowView] = [:]
    private var itemWidthConstraints: [RailItemKey: NSLayoutConstraint] = [:]
    private var orderedItems: [RailItemKey] = []
    private var latestSnapshots: [TabSnapshot] = []
    private var hasWaitingAttention = false
    private var hasAttentionItems = false
    private var isRailHovered = false
    private var needsRowHoverSyncAfterLayout = false
    private var isRefreshingHoverInLayout = false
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
        inboxButton.toolTip = "Notifications & Inbox (⌘⇧I)"
        inboxButton.onClick = { [weak self] in
            self?.toggleInboxMode()
        }

        hideSidebarButton.setAccessibilityIdentifier("tabRail.hideSidebarButton")
        hideSidebarButton.toolTip = "Hide Sidebar (⌘\\)"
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

    // MARK: - Testing Accessors

    public var headerControlsViewForTesting: NSView { hoverToolbar }

    public var visibleTabIDsForTesting: [UUID] {
        orderedItems.compactMap { item in
            if case let .tab(id) = item { return id }
            return nil
        }
    }

    public var visibleSubagentIDsForTesting: [String] {
        orderedItems.compactMap { item in
            if case let .subagent(key) = item { return key.subagentID }
            return nil
        }
    }

    var rowViewsForTesting: [UUID: TabRowView] { rowViewsByID }
    var scrollViewForTesting: NSScrollView { scrollView }

    public func beginInlineRename(forTabID id: UUID) {
        guard let row = rowViewsByID[id] else { return }
        row.scrollToVisible(row.bounds)
        row.beginInlineRename()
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

        if previous.defaultAgent != preferences.defaultAgent {
            updateAddButtonTooltip()
        }
        if previous.statusIndicatorStyle != preferences.statusIndicatorStyle
            || previous.showTabShortcutNumbers != preferences.showTabShortcutNumbers
        {
            renderRows()
        }
    }

    public func applyTheme(_ theme: MewtyTheme) {
        let changed = (self.theme != theme)
        self.theme = theme
        updateAddButtonTooltip()

        CATransaction.withoutActions {
            layer?.backgroundColor = theme.sidebarBackground.cgColor
            inboxTitleField.textColor = theme.tertiary.nsColor
            emptyInboxLabel.textColor = theme.tertiary.nsColor
        }
        updateAttentionIndicatorColors()

        guard changed || addButton.superview != nil else { return }
        addButton.applyTheme(theme)
        inboxButton.applyTheme(theme)
        hideSidebarButton.applyTheme(theme)

        for row in rowViewsByID.values {
            row.applyTheme(theme)
        }
        for subRow in subagentViewsByKey.values {
            subRow.applyTheme(theme)
        }
    }

    private func updateAddButtonTooltip() {
        let defaultAgent = displayPreferences.defaultAgent.displayTitle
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

    public func update(snapshots: [TabSnapshot]) {
        latestSnapshots = snapshots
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

        var nextItems: [RailItemKey] = []
        var subagentItemsByKey: [SubagentRowKey: SubagentTreeItem] = [:]
        var displayableSubagentCountByTab: [UUID: Int] = [:]
        var effectiveSubagentExpandedByTab: [UUID: Bool] = [:]
        var parentTreeExpandedByTab: [UUID: Bool] = [:]
        var selectedSubagentByTab: [UUID: String] = [:]
        var validTabIDs = Set<UUID>()
        var validSubagentKeys = Set<SubagentRowKey>()

        for snapshot in candidateSnapshots {
            validTabIDs.insert(snapshot.id)
            nextItems.append(.tab(snapshot.id))
            if let selectedID = snapshot.selectedSubagentID {
                selectedSubagentByTab[snapshot.id] = selectedID
            }

            let displayableSubagents = isInboxMode
                ? snapshot.subagents.filter(\.isActive)
                : snapshot.subagents
            displayableSubagentCountByTab[snapshot.id] = displayableSubagents.count
            parentTreeExpandedByTab[snapshot.id] = snapshot.isSubagentTreeExpanded

            guard !displayableSubagents.isEmpty else {
                effectiveSubagentExpandedByTab[snapshot.id] = false
                continue
            }

            let shouldExpand = isInboxMode
                ? (snapshot.isSubagentTreeExpanded || displayableSubagents.contains(where: \.needsAttention))
                : snapshot.isSubagentTreeExpanded
            effectiveSubagentExpandedByTab[snapshot.id] = shouldExpand

            guard shouldExpand else { continue }
            for item in displayableSubagents.flattenedTreeItems() {
                let key = SubagentRowKey(tabID: snapshot.id, subagentID: item.node.id)
                validSubagentKeys.insert(key)
                subagentItemsByKey[key] = item
                nextItems.append(.subagent(key))
            }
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
        if itemsChanged {
            for subview in stackView.arrangedSubviews {
                stackView.removeArrangedSubview(subview)
            }
            for itemKey in nextItems {
                let view: NSView
                switch itemKey {
                case let .tab(id):
                    if let existing = rowViewsByID[id] {
                        view = existing
                    } else {
                        let created = TabRowView(
                            tabID: id,
                            theme: theme,
                            displayPreferences: displayPreferences,
                            onRailAction: { [weak self] action in
                                self?.onAction?(action)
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
                            onRailAction: { [weak self] action in
                                self?.onAction?(action)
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

            for (index, itemKey) in orderedItems.enumerated() {
                let nextKey = (index + 1 < orderedItems.count) ? orderedItems[index + 1] : nil
                switch (itemKey, nextKey) {
                case let (.tab(id), .subagent):
                    if let view = rowViewsByID[id] { stackView.setCustomSpacing(1, after: view) }
                case let (.tab(id), _):
                    if let view = rowViewsByID[id] { stackView.setCustomSpacing(2, after: view) }
                case let (.subagent(key), .subagent):
                    if let view = subagentViewsByKey[key] { stackView.setCustomSpacing(0, after: view) }
                case let (.subagent(key), .tab):
                    if let view = subagentViewsByKey[key] { stackView.setCustomSpacing(4, after: view) }
                case let (.subagent(key), nil):
                    if let view = subagentViewsByKey[key] { stackView.setCustomSpacing(2, after: view) }
                }
            }
        }

        var anyRowHeightChanged = false
        for snapshot in candidateSnapshots {
            let oneBasedIndex = tabIndexByID[snapshot.id] ?? 1
            if rowViewsByID[snapshot.id]?.configure(
                snapshot: snapshot,
                index: oneBasedIndex,
                totalCount: totalTabCount,
                isInboxMode: isInboxMode,
                displayableSubagentCount: displayableSubagentCountByTab[snapshot.id],
                effectiveSubagentExpanded: effectiveSubagentExpandedByTab[snapshot.id],
                displayPreferences: displayPreferences
            ) == true {
                anyRowHeightChanged = true
            }
        }
        for (key, item) in subagentItemsByKey {
            let isSelected = (selectedSubagentByTab[key.tabID] == item.node.id)
            let isParentExpanded = parentTreeExpandedByTab[key.tabID] ?? true
            subagentViewsByKey[key]?.configure(
                item: item,
                isSelected: isSelected,
                isParentTreeExpanded: isParentExpanded,
                displayPreferences: displayPreferences
            )
        }

        if itemsChanged || anyRowHeightChanged {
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
                ? "\(agent.displayTitle) (Default)"
                : agent.displayTitle
            let item = NSMenuItem(
                title: title,
                action: #selector(handleNewTabMenuItem(_:)),
                keyEquivalent: isDefault ? "t" : ""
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
        onAction?(.createTab(profile))
    }

    // MARK: - Hover Tracking

    public func syncHoverStateFromCursor() {
        let inside = isCursorInsideHoverBounds(useVisibleRectIntersection: true)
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
        for row in rowViewsByID.values {
            row.refreshHoverStateFromCursor(rebuildTrackingArea: rebuildTrackingAreas)
        }
        for subRow in subagentViewsByKey.values {
            subRow.refreshHoverStateFromCursor(rebuildTrackingArea: rebuildTrackingAreas)
        }
    }

    public override func viewDidHide() {
        super.viewDidHide()
        if isRailHovered {
            isRailHovered = false
            updateHoverToolbarVisibility(animated: false)
        }
    }

    public override func viewWillMove(toWindow newWindow: NSWindow?) {
        super.viewWillMove(toWindow: newWindow)
        if newWindow == nil {
            removeHoverTrackingArea(&trackingArea)
            if isRailHovered {
                isRailHovered = false
                updateHoverToolbarVisibility(animated: false)
            }
        }
    }

    public override func updateTrackingAreas() {
        super.updateTrackingAreas()
        let inside = reinstallHoverTrackingArea(
            existing: &trackingArea,
            useVisibleRectIntersection: true
        )
        if isRailHovered != inside {
            isRailHovered = inside
            updateHoverToolbarVisibility(animated: false)
        }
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
