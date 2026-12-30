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

    private var dragHeaderHeightConstraint: NSLayoutConstraint?
    private var hoverToolbarCenterYConstraint: NSLayoutConstraint?
    private var idleAttentionDotCenterYConstraint: NSLayoutConstraint?
    private var inboxBannerHeightConstraint: NSLayoutConstraint?
    private lazy var rows = StackRowList<TabRailContent.EntryID>(in: stackView)
    private var latestSnapshots: [TabSnapshot] = []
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
        let content = TabRailContent(tabs: latestSnapshots, isInbox: isInboxMode)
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
                displayPreferences: displayPreferences,
                onRailAction: onRailAction
            )
        case let .tab(tabID):
            TabRowView(tabID: tabID, theme: theme, displayPreferences: displayPreferences, onRailAction: onRailAction)
        case let .subagent(tabID, subagentID):
            SubagentRowView(
                parentTabID: tabID,
                subagentID: subagentID,
                theme: theme,
                displayPreferences: displayPreferences,
                onRailAction: onRailAction
            )
        }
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
                hasActiveMember: members.contains(where: \.isActive),
                displayPreferences: displayPreferences
            )
            return false
        case let .tab(tab, position, subagentCount, showsSubagents):
            return (row as? TabRowView)?.configure(
                snapshot: tab,
                index: position,
                totalCount: latestSnapshots.count,
                isInboxMode: content.isInbox,
                availableGroups: content.groups,
                displayableSubagentCount: subagentCount,
                effectiveSubagentExpanded: showsSubagents,
                displayPreferences: displayPreferences
            ) == true
        case let .subagent(item, tab):
            (row as? SubagentRowView)?.configure(
                item: item,
                isSelected: tab.selectedSubagentID == item.node.id,
                isParentTreeExpanded: tab.isSubagentTreeExpanded,
                displayPreferences: displayPreferences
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
        hover.reset()
    }

    public override func viewWillMove(toWindow newWindow: NSWindow?) {
        super.viewWillMove(toWindow: newWindow)
        if newWindow == nil {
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
