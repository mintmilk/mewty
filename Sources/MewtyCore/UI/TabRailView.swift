import AppKit
import Foundation

/// Transparent window-drag region placed in the top traffic-light zone of the left rail.
@MainActor
private final class RailDragHeaderView: NSView {
    override var mouseDownCanMoveWindow: Bool { true }

    override func mouseDown(with event: NSEvent) {
        if event.clickCount == 2 {
            window?.zoom(nil)
        }
    }
}

/// Flipped clip-content container so tab rows stack naturally from top to bottom.
@MainActor
private final class FlippedStackContainerView: NSView {
    override var isFlipped: Bool { true }
}

/// Ultra-narrow collapsible Otty-style left conversation rail (`188pt` wide).
///
/// Mirrors Otty's hover affordances and theme system:
/// - Quiet chrome at rest; hovering over the tabs rail reveals `+` (New Tab / Agent menu),
///   `Bell` (Inbox / Notifications view), and `Hide Sidebar` (`⌘\`) right next to the traffic lights.
/// - Supports solid colors, translucent tints, and native macOS vibrancy/glass materials.
/// - Reuses `TabRowView` instances by tab ID so status transitions and theme switches update in place.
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
    public var onCreateTab: ((TabLaunchProfile) -> Void)?
    public var onHideSidebar: (() -> Void)?
    public var onToggleSubagentTree: ((UUID) -> Void)?

    public private(set) var isInboxMode = false

    private var theme: MewtyTheme
    private let backdropView = NSVisualEffectView()
    private let tintOverlay = NSView()
    private let dragHeader = RailDragHeaderView()
    private let hoverToolbar = NSStackView()
    private let addButton: OttyIconButton
    private let inboxButton: OttyIconButton
    private let hideSidebarButton: OttyIconButton
    private let idleAttentionDot = NSView()

    private let inboxBanner = NSView()
    private let inboxTitleField = NSTextField(labelWithString: "INBOX")
    private let emptyInboxLabel = NSTextField(labelWithString: "All caught up")

    private let scrollView = NSScrollView()
    private let documentContainer = FlippedStackContainerView()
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

    public init(theme: MewtyTheme) {
        self.theme = theme
        self.addButton = OttyIconButton(
            symbolName: "plus",
            accessibilityDescription: "New Tab",
            theme: theme
        )
        self.inboxButton = OttyIconButton(
            symbolName: "bell",
            accessibilityDescription: "Notifications & Inbox",
            theme: theme
        )
        self.hideSidebarButton = OttyIconButton(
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

    private func setup() {
        wantsLayer = true

        backdropView.blendingMode = .behindWindow
        backdropView.state = .followsWindowActiveState
        backdropView.isHidden = true
        backdropView.translatesAutoresizingMaskIntoConstraints = false
        addSubview(backdropView)

        tintOverlay.wantsLayer = true
        tintOverlay.translatesAutoresizingMaskIntoConstraints = false
        addSubview(tintOverlay)

        dragHeader.translatesAutoresizingMaskIntoConstraints = false
        addSubview(dragHeader)

        // Hover-revealed Otty top controls: `+`, `Bell` (Notifications/Inbox), `Hide Sidebar`
        updateAddButtonTooltip()
        addButton.onClick = { [weak self] in
            self?.onCreateTab?(.shell())
        }
        addButton.rightClickMenuProvider = { [weak self] in
            self?.makeNewTabMenu() ?? NSMenu()
        }

        inboxButton.toolTip = "Notifications & Inbox (⌘⇧I)"
        inboxButton.onClick = { [weak self] in
            self?.toggleInboxMode()
        }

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
        idleAttentionDot.wantsLayer = true
        idleAttentionDot.layer?.cornerRadius = 3
        idleAttentionDot.isHidden = true
        idleAttentionDot.translatesAutoresizingMaskIntoConstraints = false
        dragHeader.addSubview(idleAttentionDot)

        // Inbox mini section header (visible only in Inbox mode)
        inboxBanner.translatesAutoresizingMaskIntoConstraints = false
        inboxBanner.isHidden = true
        inboxTitleField.font = NSFont.systemFont(ofSize: 10, weight: .semibold)
        inboxTitleField.translatesAutoresizingMaskIntoConstraints = false
        inboxBanner.addSubview(inboxTitleField)
        addSubview(inboxBanner)

        emptyInboxLabel.font = NSFont.systemFont(ofSize: 11.5, weight: .regular)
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

            tintOverlay.topAnchor.constraint(equalTo: topAnchor),
            tintOverlay.leadingAnchor.constraint(equalTo: leadingAnchor),
            tintOverlay.trailingAnchor.constraint(equalTo: trailingAnchor),
            tintOverlay.bottomAnchor.constraint(equalTo: bottomAnchor),

            dragHeader.topAnchor.constraint(equalTo: topAnchor),
            dragHeader.leadingAnchor.constraint(equalTo: leadingAnchor),
            dragHeader.trailingAnchor.constraint(equalTo: trailingAnchor),
            dragHeight,

            hoverToolbar.trailingAnchor.constraint(equalTo: dragHeader.trailingAnchor, constant: -8),
            toolbarCenterY,

            idleAttentionDot.widthAnchor.constraint(equalToConstant: 6),
            idleAttentionDot.heightAnchor.constraint(equalToConstant: 6),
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

    /// Exposes the top-bar `+ / Inbox / Hide Sidebar` stack for layout alignment verification.
    public var headerControlsViewForTesting: NSView { hoverToolbar }

    /// Exposes currently mounted subagent row IDs in display order for deterministic UI tests.
    public var visibleSubagentIDsForTesting: [String] {
        orderedItems.compactMap { item in
            if case let .subagent(key) = item { return key.subagentID }
            return nil
        }
    }

    public func applyTheme(_ theme: MewtyTheme, opacityPercent: Int = 100) {
        self.theme = theme
        updateAddButtonTooltip()

        let effectiveOpacity = Double(min(max(opacityPercent, 60), 100)) / 100.0
        let customOpacityActive = opacityPercent < 100 && !theme.windowMaterial.isTranslucent

        // Only mount a per-sidebar NSVisualEffectView when the sidebar requests vibrancy
        // and the window itself is NOT already carrying a full-window translucent backdrop.
        if let sidebarMat = theme.sidebarMaterial.sidebarVisualEffectMaterial,
           !theme.windowMaterial.isTranslucent,
           !customOpacityActive
        {
            backdropView.material = sidebarMat
            backdropView.isHidden = false
            layer?.backgroundColor = NSColor.clear.cgColor
            tintOverlay.layer?.backgroundColor = theme.sidebarBackground.cgColor
        } else {
            backdropView.isHidden = true
            layer?.backgroundColor = NSColor.clear.cgColor
            if customOpacityActive && theme.sidebarBackground.alpha > 0.05 {
                let scaledAlpha = min(theme.sidebarBackground.alpha, max(0.76, effectiveOpacity))
                tintOverlay.layer?.backgroundColor = theme.sidebarBackground.withAlpha(scaledAlpha).cgColor
            } else {
                tintOverlay.layer?.backgroundColor = theme.sidebarBackground.cgColor
            }
        }

        idleAttentionDot.layer?.backgroundColor = theme.warning.withAlpha(0.95).cgColor
        inboxTitleField.textColor = theme.tertiary.nsColor
        emptyInboxLabel.textColor = theme.tertiary.nsColor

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
        let defaultAgent = MewtySettings.shared.values.resolvedDefaultAgent.displayName.capitalized
        addButton.toolTip = "New Tab (⌘T) · ⌘⇧T \(defaultAgent) · Right-click for Agents"
    }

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
        hasAttentionItems = snapshots.contains { snapshot in
            snapshot.status == .waitingInput
                || snapshot.hasUnreadNotification
                || snapshot.subagents.contains { !$0.isFinished && $0.status == .waitingInput }
        }
        inboxButton.showsBadgeDot = hasAttentionItems
        renderRows()
        updateHoverToolbarVisibility(animated: false)
    }

    private func renderRows() {
        let visibleSnapshots: [TabSnapshot]
        if isInboxMode {
            let attention = latestSnapshots.filter { snapshot in
                snapshot.status == .waitingInput
                    || snapshot.hasUnreadNotification
                    || snapshot.subagents.contains { !$0.isFinished && $0.status == .waitingInput }
            }
            let attentionIDs = Set(attention.map(\.id))
            let running = latestSnapshots.filter { snapshot in
                !attentionIDs.contains(snapshot.id)
                    && (snapshot.status == .running || snapshot.subagents.contains(where: \.isActive))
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
        var validTabIDs = Set<UUID>()
        var validSubagentKeys = Set<SubagentRowKey>()

        for snapshot in visibleSnapshots {
            validTabIDs.insert(snapshot.id)
            nextItems.append(.tab(snapshot.id))

            guard !snapshot.subagents.isEmpty else { continue }
            let treeItems: [SubagentTreeItem]
            if isInboxMode {
                let activeOnly = snapshot.subagents.filter {
                    !$0.isFinished && ($0.status == .waitingInput || $0.status == .running)
                }
                treeItems = (snapshot.isSubagentTreeExpanded || activeOnly.contains { $0.status == .waitingInput })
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
                            onSelectTab: { [weak self] selectedID in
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

        // Update spacing so parent tab + its subagent rows group tightly while keeping breathing room between tabs.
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

        for (index, snapshot) in visibleSnapshots.enumerated() {
            rowViewsByID[snapshot.id]?.configure(
                snapshot: snapshot,
                oneBasedIndex: index + 1,
                inboxMode: isInboxMode
            )
        }
        for (key, item) in subagentItemsByKey {
            subagentViewsByKey[key]?.configure(item: item)
        }
    }

    private func updateHoverToolbarVisibility(animated: Bool) {
        let showToolbar = isRailHovered || isInboxMode
        let targetAlpha: CGFloat = showToolbar ? 1.0 : 0.0
        idleAttentionDot.isHidden = showToolbar || !hasAttentionItems

        if animated {
            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = 0.14
                hoverToolbar.animator().alphaValue = targetAlpha
            }
        } else {
            hoverToolbar.alphaValue = targetAlpha
        }
    }

    private func makeNewTabMenu() -> NSMenu {
        let menu = NSMenu()

        let shellItem = NSMenuItem(title: "New Shell Tab", action: #selector(handleNewTabMenuItem(_:)), keyEquivalent: "t")
        shellItem.keyEquivalentModifierMask = [.command]
        shellItem.target = self
        shellItem.representedObject = TabLaunchProfile.shell()
        menu.addItem(shellItem)

        menu.addItem(.separator())

        let defaultAgent = MewtySettings.shared.values.resolvedDefaultAgent
        let allAgents: [AgentKind] = [.claude, .codex, .pi, .agy]
        let orderedAgents = [defaultAgent] + allAgents.filter { $0 != defaultAgent }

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

    public override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let trackingArea {
            removeTrackingArea(trackingArea)
        }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        trackingArea = area
    }

    public override func mouseEntered(with _: NSEvent) {
        isRailHovered = true
        updateHoverToolbarVisibility(animated: true)
    }

    public override func mouseExited(with _: NSEvent) {
        isRailHovered = false
        updateHoverToolbarVisibility(animated: true)
    }
}
