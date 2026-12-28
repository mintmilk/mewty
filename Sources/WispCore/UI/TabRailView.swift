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
    public static let defaultWidth: CGFloat = 188

    public var onSelectTab: ((UUID) -> Void)?
    public var onCreateTab: ((TabLaunchProfile) -> Void)?
    public var onHideSidebar: (() -> Void)?

    public private(set) var isInboxMode = false

    private var theme: WispTheme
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
    private var rowWidthConstraints: [UUID: NSLayoutConstraint] = [:]
    private var orderedIDs: [UUID] = []
    private var latestSnapshots: [TabSnapshot] = []
    private var hasAttentionItems = false
    private var isRailHovered = false
    private var trackingArea: NSTrackingArea?

    public init(theme: WispTheme) {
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

    public func applyTheme(_ theme: WispTheme, opacityPercent: Int = 100) {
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
    }

    private func updateAddButtonTooltip() {
        let defaultAgent = WispSettings.shared.values.resolvedDefaultAgent.displayName.capitalized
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
        hasAttentionItems = snapshots.contains { $0.status == .waitingInput || $0.hasUnreadNotification }
        inboxButton.showsBadgeDot = hasAttentionItems
        renderRows()
        updateHoverToolbarVisibility(animated: false)
    }

    private func renderRows() {
        let visibleSnapshots: [TabSnapshot]
        if isInboxMode {
            let attention = latestSnapshots.filter { $0.status == .waitingInput || $0.hasUnreadNotification }
            let running = latestSnapshots.filter {
                $0.status == .running && !$0.hasUnreadNotification
            }
            visibleSnapshots = attention + running
            emptyInboxLabel.isHidden = !visibleSnapshots.isEmpty
        } else {
            visibleSnapshots = latestSnapshots
            emptyInboxLabel.isHidden = true
        }

        let nextIDs = visibleSnapshots.map(\.id)
        let validIDs = Set(nextIDs)

        for (id, row) in rowViewsByID where !validIDs.contains(id) {
            rowWidthConstraints.removeValue(forKey: id)?.isActive = false
            stackView.removeArrangedSubview(row)
            row.removeFromSuperview()
            rowViewsByID.removeValue(forKey: id)
        }

        if nextIDs != orderedIDs {
            for subview in stackView.arrangedSubviews {
                stackView.removeArrangedSubview(subview)
            }
            for id in nextIDs {
                let row: TabRowView
                if let existing = rowViewsByID[id] {
                    row = existing
                } else {
                    let created = TabRowView(tabID: id, theme: theme) { [weak self] selectedID in
                        self?.onSelectTab?(selectedID)
                    }
                    rowViewsByID[id] = created
                    row = created
                }
                stackView.addArrangedSubview(row)
                if rowWidthConstraints[id] == nil {
                    let constraint = row.widthAnchor.constraint(equalTo: stackView.widthAnchor)
                    constraint.isActive = true
                    rowWidthConstraints[id] = constraint
                }
            }
            orderedIDs = nextIDs
        }

        for (index, snapshot) in visibleSnapshots.enumerated() {
            rowViewsByID[snapshot.id]?.configure(
                snapshot: snapshot,
                oneBasedIndex: index + 1,
                inboxMode: isInboxMode
            )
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

        let defaultAgent = WispSettings.shared.values.resolvedDefaultAgent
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
