import AppKit
import Foundation
import QuartzCore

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
        case tab(UUID)
        case subagent(SubagentRowKey)
    }

    public static let defaultWidth: CGFloat = 188

    public var onSelectTab: ((UUID) -> Void)?
    public var onSelectSubagent: ((UUID, String) -> Void)?
    public var onCreateTab: ((TabLaunchProfile) -> Void)?
    public var onHideSidebar: (() -> Void)?
    public var onToggleSubagentTree: ((UUID) -> Void)?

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
    private let stackView = NSStackView()

    private var dragHeaderHeightConstraint: NSLayoutConstraint?
    private var hoverToolbarCenterYConstraint: NSLayoutConstraint?
    private var idleAttentionDotCenterYConstraint: NSLayoutConstraint?
    private var inboxBannerHeightConstraint: NSLayoutConstraint?
    private var rowViewsByID: [UUID: TabRowView] = [:]
    private var subagentViewsByKey: [SubagentRowKey: SubagentRowView] = [:]
    private var itemWidthConstraints: [RailItemKey: NSLayoutConstraint] = [:]
    private var orderedItems: [RailItemKey] = []
    private var latestSnapshots: [TabSnapshot] = []
    private var hasAttentionItems = false
    private var isRailHovered = false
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

        stackView.orientation = .vertical
        stackView.alignment = .leading
        stackView.spacing = 2
        stackView.translatesAutoresizingMaskIntoConstraints = false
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

    /// Exposes currently mounted subagent row IDs in display order for deterministic UI tests.
    public var visibleSubagentIDsForTesting: [String] {
        orderedItems.compactMap { item in
            if case let .subagent(key) = item { return key.subagentID }
            return nil
        }
    }

    var rowViewsForTesting: [UUID: TabRowView] {
        rowViewsByID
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
        idleAttentionDot.configure(color: theme.warning.withAlpha(0.95).nsColor)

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

    public func update(snapshots: [TabSnapshot]) {
        latestSnapshots = snapshots
        hasAttentionItems = snapshots.contains(where: \.needsAttention)
        inboxButton.showsBadgeDot = hasAttentionItems
        renderRows()
        updateHoverToolbarVisibility(animated: false)
    }

    private func renderRows() {
        let visibleSnapshots: [TabSnapshot]
        if isInboxMode {
            let attention = latestSnapshots.filter(\.needsAttention)
            let attentionIDs = Set(attention.map(\.id))
            let running = latestSnapshots.filter { snapshot in
                !attentionIDs.contains(snapshot.id) && snapshot.isRunningOrActive
            }
            visibleSnapshots = attention + running
            emptyInboxLabel.isHidden = !visibleSnapshots.isEmpty
        } else {
            visibleSnapshots = latestSnapshots
            emptyInboxLabel.isHidden = true
        }

        // Build flattened ordered rail items (TabRow -> expanded SubagentRow tree).
        var nextItems: [RailItemKey] = []
        var subagentItemsByKey: [SubagentRowKey: SubagentTreeItem] = [:]
        var selectedSubagentByTab: [UUID: String] = [:]
        var validTabIDs = Set<UUID>()
        var validSubagentKeys = Set<SubagentRowKey>()

        for snapshot in visibleSnapshots {
            validTabIDs.insert(snapshot.id)
            nextItems.append(.tab(snapshot.id))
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

            for item in treeItems {
                let key = SubagentRowKey(tabID: snapshot.id, subagentID: item.node.id)
                validSubagentKeys.insert(key)
                subagentItemsByKey[key] = item
                nextItems.append(.subagent(key))
            }
        }

        // Prune removed tab & subagent views cleanly.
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

        // Re-arrange stack & update custom spacing ONLY when item structure actually changed.
        if nextItems != orderedItems {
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
                            onSelect: { [weak self] selectedID in
                                self?.onSelectTab?(selectedID)
                            },
                            onToggleSubagents: { [weak self] toggledID in
                                self?.onToggleSubagentTree?(toggledID)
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

            // Group parent tabs tightly with their subagents while keeping breathing room between tabs.
            for (index, itemKey) in orderedItems.enumerated() {
                let nextKey = (index + 1 < orderedItems.count) ? orderedItems[index + 1] : nil
                switch (itemKey, nextKey) {
                case let (.tab(id), .subagent):
                    if let view = rowViewsByID[id] {
                        stackView.setCustomSpacing(1, after: view)
                    }
                case let (.tab(id), _):
                    if let view = rowViewsByID[id] {
                        stackView.setCustomSpacing(2, after: view)
                    }
                case let (.subagent(key), .subagent):
                    if let view = subagentViewsByKey[key] {
                        stackView.setCustomSpacing(0, after: view)
                    }
                case let (.subagent(key), .tab):
                    if let view = subagentViewsByKey[key] {
                        stackView.setCustomSpacing(4, after: view)
                    }
                case let (.subagent(key), nil):
                    if let view = subagentViewsByKey[key] {
                        stackView.setCustomSpacing(2, after: view)
                    }
                }
            }
        }

        for (index, snapshot) in visibleSnapshots.enumerated() {
            rowViewsByID[snapshot.id]?.configure(
                snapshot: snapshot,
                index: index + 1,
                isInboxMode: isInboxMode,
                displayPreferences: displayPreferences
            )
        }
        for (key, item) in subagentItemsByKey {
            let isSelected = (selectedSubagentByTab[key.tabID] == item.node.id)
            subagentViewsByKey[key]?.configure(
                item: item,
                isSelected: isSelected,
                displayPreferences: displayPreferences
            )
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
        let point = convert(window.mouseLocationOutsideOfEventStream, from: nil)
        return bounds.contains(point)
    }

    public override func mouseEntered(with _: NSEvent) {
        guard !isRailHovered else { return }
        isRailHovered = true
        updateHoverToolbarVisibility(animated: true)
    }

    public override func mouseExited(with _: NSEvent) {
        guard isRailHovered else { return }
        isRailHovered = false
        updateHoverToolbarVisibility(animated: true)
    }
}
