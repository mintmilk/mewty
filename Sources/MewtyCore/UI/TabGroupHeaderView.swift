import AppKit
import Foundation
import QuartzCore

/// Renders crisp Adobe Illustrator-style vertical bar color swatches for tab tag and group menus.
@MainActor
enum TabTagSwatchRenderer {
    static func verticalBarImage(color: MewtyColor) -> NSImage {
        let size = NSSize(width: 10, height: 14)
        let image = NSImage(size: size, flipped: false) { _ in
            let barRect = NSRect(x: 3.5, y: 1, width: 3, height: 12)
            let path = NSBezierPath(roundedRect: barRect, xRadius: 1.5, yRadius: 1.5)
            color.nsColor.setFill()
            path.fill()
            return true
        }
        image.isTemplate = false
        return image
    }
}

/// Adobe Illustrator-inspired collapsible vector layer header rendered above grouped tabs in `TabRailView`.
/// Displays a leading vertical layer color bar, disclosure chevron, inline-renameable group name,
/// collapsed attention/running status summary dot, and member tab count.
@MainActor
final class TabGroupHeaderView: HoverTrackingView, NSTextFieldDelegate {
    private struct RenderSignature: Equatable {
        let themeID: String
        let name: String
        let color: TabTagColor
        let isCollapsed: Bool
        let memberCount: Int
        let hasWaiting: Bool
        let hasRunning: Bool
        let hasUnreadCompleted: Bool
        let hasActiveMember: Bool
        let statusIndicatorStyle: TabStatusIndicatorStyle
    }

    let groupID: UUID

    private let onToggleCollapse: (UUID) -> Void
    private let onRename: (UUID, String) -> Void
    private let onSetColor: (UUID, TabTagColor) -> Void
    private let onUngroup: (UUID) -> Void
    private let onCreateTabInGroup: (UUID) -> Void
    private let onCloseGroupTabs: (UUID) -> Void
    private let onFinishInlineRename: (() -> Void)?

    private var theme: MewtyTheme
    private var displayPreferences: ChromeDisplayPreferences

    private let pillBackgroundView = NSView()
    private let colorBarView = NSView()
    private let chevronView = NSImageView()
    private let titleField = NSTextField(labelWithString: "")
    private let renameContainerView = NSView()
    private let renameField = NSTextField()
    private let collapsedStatusDot = StatusDotView(diameter: 5)
    private let countField = NSTextField(labelWithString: "")

    private var pillLeadingConstraint: NSLayoutConstraint?
    private var pillTopConstraint: NSLayoutConstraint?
    private var pillBottomConstraint: NSLayoutConstraint?
    private var colorBarTopConstraint: NSLayoutConstraint?
    private var colorBarBottomConstraint: NSLayoutConstraint?
    private var titleTrailingToCountConstraint: NSLayoutConstraint?
    private var titleTrailingToDotConstraint: NSLayoutConstraint?

    private var currentGroup: TabGroup?
    private var memberCount = 0
    private var hasWaiting = false
    private var hasRunning = false
    private var hasUnreadCompleted = false
    private var hasActiveMember = false
    private var lastSignature: RenderSignature?
    private var isEditingTitle = false

    // Clean internal accessors for deterministic UI tests.
    var contextMenuPresenterForTesting: ((NSMenu) -> Void)?
    var pillBackgroundViewForTesting: NSView { pillBackgroundView }
    var colorBarViewForTesting: NSView { colorBarView }
    var titleTextField: NSTextField { titleField }
    var countTextField: NSTextField { countField }
    var collapsedStatusDotView: StatusDotView { collapsedStatusDot }
    var renameTextField: NSTextField { renameField }
    var isEditingTitleForTesting: Bool { isEditingTitle }

    init(
        groupID: UUID,
        theme: MewtyTheme,
        displayPreferences: ChromeDisplayPreferences = .default,
        onToggleCollapse: @escaping (UUID) -> Void,
        onRename: @escaping (UUID, String) -> Void,
        onSetColor: @escaping (UUID, TabTagColor) -> Void,
        onUngroup: @escaping (UUID) -> Void,
        onCreateTabInGroup: @escaping (UUID) -> Void,
        onCloseGroupTabs: @escaping (UUID) -> Void,
        onFinishInlineRename: (() -> Void)? = nil
    ) {
        self.groupID = groupID
        self.theme = theme
        self.displayPreferences = displayPreferences
        self.onToggleCollapse = onToggleCollapse
        self.onRename = onRename
        self.onSetColor = onSetColor
        self.onUngroup = onUngroup
        self.onCreateTabInGroup = onCreateTabInGroup
        self.onCloseGroupTabs = onCloseGroupTabs
        self.onFinishInlineRename = onFinishInlineRename
        super.init(frame: .zero)
        setupViews()
    }

    private func setupViews() {
        translatesAutoresizingMaskIntoConstraints = false
        setAccessibilityIdentifier("tabGroupHeader.container")

        onAction = { [weak self] in
            guard let self, !self.isEditingTitle else { return }
            self.onToggleCollapse(self.groupID)
        }

        pillBackgroundView.wantsLayer = true
        pillBackgroundView.layer?.cornerRadius = min(theme.tabCornerRadius, 5)
        pillBackgroundView.translatesAutoresizingMaskIntoConstraints = false
        pillBackgroundView.setAccessibilityIdentifier("tabGroupHeader.pillBackground")

        colorBarView.wantsLayer = true
        colorBarView.layer?.cornerRadius = 1.5
        colorBarView.translatesAutoresizingMaskIntoConstraints = false
        colorBarView.setAccessibilityIdentifier("tabGroupHeader.colorBar")

        chevronView.imageScaling = .scaleProportionallyDown
        chevronView.translatesAutoresizingMaskIntoConstraints = false
        chevronView.setAccessibilityIdentifier("tabGroupHeader.chevron")

        titleField.font = UITypography.badge(weight: .semibold)
        titleField.lineBreakMode = .byTruncatingTail
        titleField.maximumNumberOfLines = 1
        titleField.allowsDefaultTighteningForTruncation = true
        titleField.cell?.truncatesLastVisibleLine = true
        titleField.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        titleField.translatesAutoresizingMaskIntoConstraints = false
        titleField.setAccessibilityIdentifier("tabGroupHeader.titleField")

        renameContainerView.wantsLayer = true
        renameContainerView.layer?.cornerRadius = UIRadius.xs
        renameContainerView.layer?.borderWidth = 1
        renameContainerView.isHidden = true
        renameContainerView.translatesAutoresizingMaskIntoConstraints = false
        renameContainerView.setAccessibilityIdentifier("tabGroupHeader.renameContainer")

        renameField.font = UITypography.badge(weight: .semibold)
        renameField.isBordered = false
        renameField.drawsBackground = false
        renameField.focusRingType = .none
        renameField.usesSingleLineMode = true
        renameField.lineBreakMode = .byClipping
        renameField.cell?.isScrollable = true
        renameField.delegate = self
        renameField.isHidden = true
        renameField.translatesAutoresizingMaskIntoConstraints = false
        renameField.setAccessibilityIdentifier("tabGroupHeader.renameField")
        renameContainerView.addSubview(renameField)

        collapsedStatusDot.isHidden = true
        collapsedStatusDot.setAccessibilityIdentifier("tabGroupHeader.collapsedStatusDot")

        countField.font = UITypography.monoCaption(weight: .regular)
        countField.alignment = .right
        countField.setContentHuggingPriority(.required, for: .horizontal)
        countField.setContentCompressionResistancePriority(.required, for: .horizontal)
        countField.translatesAutoresizingMaskIntoConstraints = false
        countField.setAccessibilityIdentifier("tabGroupHeader.countField")

        addSubview(pillBackgroundView)
        addSubview(colorBarView)
        addSubview(chevronView)
        addSubview(titleField)
        addSubview(renameContainerView)
        addSubview(collapsedStatusDot)
        addSubview(countField)

        let pillLeading = pillBackgroundView.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 7)
        let pillTop = pillBackgroundView.topAnchor.constraint(equalTo: topAnchor, constant: 0.5)
        let pillBottom = pillBackgroundView.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -0.5)
        let colorBarTop = colorBarView.topAnchor.constraint(equalTo: topAnchor, constant: 4)
        let colorBarBottom = colorBarView.bottomAnchor.constraint(equalTo: bottomAnchor)
        let trailingToCount = titleField.trailingAnchor.constraint(lessThanOrEqualTo: countField.leadingAnchor, constant: -6)
        let trailingToDot = titleField.trailingAnchor.constraint(lessThanOrEqualTo: collapsedStatusDot.leadingAnchor, constant: -6)
        trailingToDot.isActive = false
        pillLeadingConstraint = pillLeading
        pillTopConstraint = pillTop
        pillBottomConstraint = pillBottom
        colorBarTopConstraint = colorBarTop
        colorBarBottomConstraint = colorBarBottom
        titleTrailingToCountConstraint = trailingToCount
        titleTrailingToDotConstraint = trailingToDot

        NSLayoutConstraint.activate([
            heightAnchor.constraint(equalToConstant: 24),

            pillLeading,
            pillTop,
            pillBackgroundView.trailingAnchor.constraint(equalTo: trailingAnchor),
            pillBottom,

            colorBarView.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 2),
            colorBarTop,
            colorBarBottom,
            colorBarView.widthAnchor.constraint(equalToConstant: 3),

            chevronView.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 9),
            chevronView.centerYAnchor.constraint(equalTo: centerYAnchor),
            chevronView.widthAnchor.constraint(equalToConstant: 8),
            chevronView.heightAnchor.constraint(equalToConstant: 8),

            titleField.leadingAnchor.constraint(equalTo: chevronView.trailingAnchor, constant: 5),
            titleField.centerYAnchor.constraint(equalTo: centerYAnchor),
            trailingToCount,

            renameContainerView.leadingAnchor.constraint(equalTo: chevronView.trailingAnchor, constant: 3),
            renameContainerView.trailingAnchor.constraint(equalTo: countField.leadingAnchor, constant: -4),
            renameContainerView.centerYAnchor.constraint(equalTo: centerYAnchor),
            renameContainerView.heightAnchor.constraint(equalToConstant: 18),

            renameField.leadingAnchor.constraint(equalTo: renameContainerView.leadingAnchor, constant: 5),
            renameField.trailingAnchor.constraint(equalTo: renameContainerView.trailingAnchor, constant: -5),
            renameField.centerYAnchor.constraint(equalTo: renameContainerView.centerYAnchor),

            collapsedStatusDot.trailingAnchor.constraint(equalTo: countField.leadingAnchor, constant: -5),
            collapsedStatusDot.centerYAnchor.constraint(equalTo: centerYAnchor),

            countField.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -8),
            countField.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
    }

    func applyTheme(_ theme: MewtyTheme) {
        guard self.theme != theme else { return }
        self.theme = theme
        lastSignature = nil

        CATransaction.withoutActions {
            pillBackgroundView.layer?.cornerRadius = min(theme.tabCornerRadius, 5)
        }
        performAppearanceUpdate()
    }

    func configure(
        group: TabGroup,
        memberCount: Int,
        hasWaiting: Bool,
        hasRunning: Bool,
        hasUnreadCompleted: Bool = false,
        hasActiveMember: Bool,
        displayPreferences: ChromeDisplayPreferences
    ) {
        let signature = RenderSignature(
            themeID: theme.id,
            name: group.name,
            color: group.color,
            isCollapsed: group.isCollapsed,
            memberCount: memberCount,
            hasWaiting: hasWaiting,
            hasRunning: hasRunning,
            hasUnreadCompleted: hasUnreadCompleted,
            hasActiveMember: hasActiveMember,
            statusIndicatorStyle: displayPreferences.statusIndicatorStyle
        )
        guard signature != lastSignature else { return }
        lastSignature = signature

        self.currentGroup = group
        self.memberCount = memberCount
        self.hasWaiting = hasWaiting
        self.hasRunning = hasRunning
        self.hasUnreadCompleted = hasUnreadCompleted
        self.hasActiveMember = hasActiveMember
        self.displayPreferences = displayPreferences

        let symbol = group.isCollapsed ? "chevron.right" : "chevron.down"
        let actionLabel = group.isCollapsed ? "Expand group" : "Collapse group"
        let cfg = NSImage.SymbolConfiguration(pointSize: 8, weight: .semibold)
        chevronView.image = NSImage(systemSymbolName: symbol, accessibilityDescription: actionLabel)?
            .withSymbolConfiguration(cfg)

        titleField.stringValue = group.name
        countField.stringValue = "\(memberCount)"

        let showCollapsedDot = group.isCollapsed && (hasWaiting || hasRunning || hasUnreadCompleted)
        collapsedStatusDot.isHidden = !showCollapsedDot || isEditingTitle
        titleTrailingToCountConstraint?.isActive = !showCollapsedDot
        titleTrailingToDotConstraint?.isActive = showCollapsedDot

        if group.isCollapsed {
            pillLeadingConstraint?.constant = 0
            pillTopConstraint?.constant = 0
            pillBottomConstraint?.constant = 0
            colorBarTopConstraint?.constant = 5
            colorBarBottomConstraint?.constant = -5
        } else {
            pillLeadingConstraint?.constant = 7
            pillTopConstraint?.constant = 0.5
            pillBottomConstraint?.constant = -0.5
            colorBarTopConstraint?.constant = 4
            colorBarBottomConstraint?.constant = 0
        }

        let stateDesc = group.isCollapsed ? "collapsed" : "expanded"
        toolTip = "\(group.name) (\(group.color.displayName) layer, \(memberCount) \(memberCount == 1 ? "tab" : "tabs"), \(stateDesc))"
        setAccessibilityLabel("Group \(group.name), \(group.color.displayName), \(memberCount) tabs, \(stateDesc)")
        performAppearanceUpdate()
    }

    override func updateAppearance() {
        let groupColor = currentGroup?.color.color(isDark: theme.isDark) ?? theme.accent
        let isCollapsed = currentGroup?.isCollapsed ?? false

        if isPressed {
            pillBackgroundView.layer?.backgroundColor = theme.tabActiveBackground
                .withAlpha(max(0.08, theme.tabActiveBackground.alpha * 0.72))
                .cgColor
        } else if isHovered {
            pillBackgroundView.layer?.backgroundColor = theme.tabHoverBackground.cgColor
        } else if isCollapsed && hasActiveMember {
            pillBackgroundView.layer?.backgroundColor = groupColor.withAlpha(theme.isDark ? 0.14 : 0.10).cgColor
        } else {
            pillBackgroundView.layer?.backgroundColor = NSColor.clear.cgColor
        }

        colorBarView.layer?.backgroundColor = groupColor.cgColor
        colorBarView.layer?.cornerRadius = 1.5
        if isCollapsed {
            colorBarView.layer?.maskedCorners = [
                .layerMinXMinYCorner, .layerMaxXMinYCorner,
                .layerMinXMaxYCorner, .layerMaxXMaxYCorner,
            ]
        } else {
            // Non-flipped AppKit coordinates: MaxY is top edge; bottom joins seamlessly into tab rail.
            colorBarView.layer?.maskedCorners = [.layerMinXMaxYCorner, .layerMaxXMaxYCorner]
        }

        chevronView.contentTintColor = groupColor.withAlpha(0.92).nsColor
        titleField.textColor = (isCollapsed && hasActiveMember)
            ? theme.tabActiveForeground.nsColor
            : theme.foreground.withAlpha(0.84).nsColor
        countField.textColor = theme.tertiary.withAlpha(0.80).nsColor

        renameField.textColor = theme.foreground.nsColor
        renameContainerView.layer?.backgroundColor = (theme.isDark
            ? MewtyColor.black.withAlpha(0.32)
            : MewtyColor.white.withAlpha(0.92)).cgColor
        renameContainerView.layer?.borderColor = groupColor.withAlpha(0.85).cgColor

        if !collapsedStatusDot.isHidden {
            let summaryStatus: AgentStatus = hasWaiting ? .waitingInput : (hasRunning ? .running : .idle)
            collapsedStatusDot.configure(
                status: summaryStatus,
                theme: theme,
                indicatorStyle: displayPreferences.statusIndicatorStyle,
                hasUnreadNotification: hasWaiting || hasUnreadCompleted,
                isActiveTab: false,
                agentKind: .claude
            )
        }
    }

    // MARK: - Inline Rename

    func beginInlineRename() {
        guard !isEditingTitle, let group = currentGroup else { return }
        isEditingTitle = true
        titleField.isHidden = true
        collapsedStatusDot.isHidden = true
        renameField.stringValue = group.name
        renameContainerView.isHidden = false
        renameField.isHidden = false
        performAppearanceUpdate()
        layoutSubtreeIfNeeded()

        if let window {
            window.makeFirstResponder(renameField)
            renameField.currentEditor()?.selectAll(nil)
        }
    }

    func finishInlineRename(
        commit: Bool,
        restoreTerminalFocus: Bool = false,
        resignFirstResponder: Bool = true
    ) {
        guard isEditingTitle else { return }
        isEditingTitle = false

        let rawText = renameField.stringValue
        renameContainerView.isHidden = true
        renameField.isHidden = true
        titleField.isHidden = false
        let showCollapsedDot = (currentGroup?.isCollapsed == true) && (hasWaiting || hasRunning || hasUnreadCompleted)
        collapsedStatusDot.isHidden = !showCollapsedDot

        if resignFirstResponder,
           let window,
           window.firstResponder === renameField.currentEditor() || window.firstResponder === renameField
        {
            window.makeFirstResponder(nil)
        }

        if commit {
            let trimmed = rawText.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty, trimmed != currentGroup?.name {
                onRename(groupID, trimmed)
            }
        }

        performAppearanceUpdate()
        if restoreTerminalFocus {
            onFinishInlineRename?()
        }
    }

    func control(_: NSControl, textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
        // Allow active CJK/IME composition to confirm or cancel marked text before handling keys.
        if textView.hasMarkedText() {
            return false
        }
        if commandSelector == #selector(NSResponder.insertNewline(_:)) {
            finishInlineRename(commit: true, restoreTerminalFocus: true)
            return true
        }
        if commandSelector == #selector(NSResponder.cancelOperation(_:)) {
            finishInlineRename(commit: false, restoreTerminalFocus: true)
            return true
        }
        return false
    }

    func controlTextDidEndEditing(_: Notification) {
        guard isEditingTitle else { return }
        finishInlineRename(commit: true, restoreTerminalFocus: false, resignFirstResponder: false)
    }

    override func viewWillMove(toSuperview newSuperview: NSView?) {
        if newSuperview == nil && isEditingTitle {
            finishInlineRename(commit: false, restoreTerminalFocus: false)
        }
        super.viewWillMove(toSuperview: newSuperview)
    }

    override func isAccessibilityElement() -> Bool {
        !isEditingTitle && super.isAccessibilityElement()
    }

    // MARK: - Mouse & Context Menu

    override func mouseDown(with event: NSEvent) {
        if event.modifierFlags.contains(.control) {
            rightMouseDown(with: event)
            return
        }
        // Clicking the header outside the rename box commits editing without toggling collapse.
        if isEditingTitle {
            finishInlineRename(commit: true, restoreTerminalFocus: true)
            return
        }
        super.mouseDown(with: event)
    }

    func makeContextMenu() -> NSMenu {
        let menu = NSMenu()
        guard let group = currentGroup else { return menu }

        let renameItem = NSMenuItem(
            title: "Rename Group…",
            action: #selector(handleRenameMenu),
            keyEquivalent: ""
        )
        renameItem.target = self
        menu.addItem(renameItem)

        let colorItem = NSMenuItem(title: "Layer Color", action: nil, keyEquivalent: "")
        let colorMenu = NSMenu(title: "Layer Color")
        for color in TabTagColor.allCases {
            let item = NSMenuItem(
                title: color.displayName,
                action: #selector(handleSetColorMenu(_:)),
                keyEquivalent: ""
            )
            item.target = self
            item.representedObject = color.rawValue
            item.image = TabTagSwatchRenderer.verticalBarImage(color: color.color(isDark: theme.isDark))
            item.state = (group.color == color) ? .on : .off
            colorMenu.addItem(item)
        }
        colorItem.submenu = colorMenu
        menu.addItem(colorItem)

        let newTabItem = NSMenuItem(
            title: "New Tab in Group",
            action: #selector(handleNewTabInGroupMenu),
            keyEquivalent: ""
        )
        newTabItem.target = self
        menu.addItem(newTabItem)

        menu.addItem(.separator())

        let toggleItem = NSMenuItem(
            title: group.isCollapsed ? "Expand Group" : "Collapse Group",
            action: #selector(handleToggleCollapseMenu),
            keyEquivalent: ""
        )
        toggleItem.target = self
        menu.addItem(toggleItem)

        let ungroupItem = NSMenuItem(
            title: "Ungroup",
            action: #selector(handleUngroupMenu),
            keyEquivalent: ""
        )
        ungroupItem.target = self
        menu.addItem(ungroupItem)

        menu.addItem(.separator())

        let closeAllItem = NSMenuItem(
            title: "Close All Tabs in Group",
            action: #selector(handleCloseGroupTabsMenu),
            keyEquivalent: ""
        )
        closeAllItem.target = self
        menu.addItem(closeAllItem)

        return menu
    }

    override func rightMouseDown(with event: NSEvent) {
        setPressedState(false)
        if isEditingTitle {
            finishInlineRename(commit: true, restoreTerminalFocus: false)
        } else {
            window?.commitActiveTextEditor()
        }
        let menu = makeContextMenu()
        guard !menu.items.isEmpty else {
            super.rightMouseDown(with: event)
            return
        }
        if let testPresenter = contextMenuPresenterForTesting {
            testPresenter(menu)
        } else {
            NSMenu.popUpContextMenu(menu, with: event, for: self)
        }
        syncHoverStateFromCursor()
    }

    @objc private func handleRenameMenu() {
        beginInlineRename()
    }

    @objc private func handleSetColorMenu(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String,
              let color = TabTagColor(rawValue: raw)
        else { return }
        onSetColor(groupID, color)
    }

    @objc private func handleNewTabInGroupMenu() {
        onCreateTabInGroup(groupID)
    }

    @objc private func handleToggleCollapseMenu() {
        onToggleCollapse(groupID)
    }

    @objc private func handleUngroupMenu() {
        onUngroup(groupID)
    }

    @objc private func handleCloseGroupTabsMenu() {
        onCloseGroupTabs(groupID)
    }
}

// MARK: - New Layer Group Sheet Accessory View

/// Compact Adobe Illustrator-inspired layer creation accessory for `NSAlert`:
/// lets the user name a new tab group and pick its vertical layer bar color in one step.
@MainActor
final class NewLayerGroupAccessoryView: NSView {
    let nameField = NSTextField()
    private(set) var selectedColor: TabTagColor
    private let isDark: Bool
    private var swatchButtons: [TabTagColor: NSButton] = [:]

    init(defaultName: String, defaultColor: TabTagColor, isDark: Bool) {
        self.selectedColor = defaultColor
        self.isDark = isDark
        super.init(frame: NSRect(x: 0, y: 0, width: 280, height: 64))
        setupViews(defaultName: defaultName)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    private func setupViews(defaultName: String) {
        nameField.stringValue = defaultName
        nameField.placeholderString = "Layer name"
        nameField.font = UITypography.searchInput
        nameField.bezelStyle = .roundedBezel
        nameField.usesSingleLineMode = true
        nameField.lineBreakMode = .byClipping
        nameField.cell?.isScrollable = true
        nameField.frame = NSRect(x: 0, y: 36, width: 280, height: 24)
        addSubview(nameField)

        let swatchRow = NSStackView()
        swatchRow.orientation = .horizontal
        swatchRow.alignment = .centerY
        swatchRow.spacing = 8
        swatchRow.frame = NSRect(x: 0, y: 2, width: 280, height: 26)
        addSubview(swatchRow)

        for color in TabTagColor.allCases {
            let button = NSButton(frame: NSRect(x: 0, y: 0, width: 24, height: 24))
            button.isBordered = false
            button.title = ""
            button.wantsLayer = true
            button.layer?.cornerRadius = 5
            button.toolTip = color.displayName
            button.setAccessibilityLabel("\(color.displayName) layer color")
            button.image = TabTagSwatchRenderer.verticalBarImage(color: color.color(isDark: isDark))
            button.imagePosition = .imageOnly
            button.target = self
            button.action = #selector(handleSelectSwatch(_:))
            button.identifier = NSUserInterfaceItemIdentifier(color.rawValue)
            button.translatesAutoresizingMaskIntoConstraints = false
            NSLayoutConstraint.activate([
                button.widthAnchor.constraint(equalToConstant: 24),
                button.heightAnchor.constraint(equalToConstant: 24),
            ])
            swatchButtons[color] = button
            swatchRow.addArrangedSubview(button)
        }

        updateSwatchSelection()
    }

    @objc private func handleSelectSwatch(_ sender: NSButton) {
        guard let raw = sender.identifier?.rawValue,
              let color = TabTagColor(rawValue: raw)
        else { return }
        selectedColor = color
        updateSwatchSelection()
    }

    private func updateSwatchSelection() {
        CATransaction.withoutActions {
            for (color, button) in swatchButtons {
                let isSelected = (color == selectedColor)
                let resolved = color.color(isDark: isDark)
                button.layer?.borderWidth = isSelected ? 1.5 : 0
                button.layer?.borderColor = isSelected ? resolved.cgColor : nil
                button.layer?.backgroundColor = isSelected
                    ? resolved.withAlpha(isDark ? 0.22 : 0.14).cgColor
                    : NSColor.clear.cgColor
            }
        }
    }
}
