import AppKit
import Foundation
import QuartzCore

// MARK: - Group Color Dot Rendering & Custom Menu Swatch Row

@MainActor
enum TabGroupColorDotRenderer {
    static func menuDotImage(color: MewtyColor, diameter: CGFloat = 8) -> NSImage {
        let canvasSize = NSSize(width: diameter + 2, height: diameter + 2)
        let image = NSImage(size: canvasSize, flipped: false) { _ in
            let rect = NSRect(x: 1, y: 1, width: diameter, height: diameter)
            let path = NSBezierPath(ovalIn: rect)
            color.nsColor.setFill()
            path.fill()
            return true
        }
        image.isTemplate = false
        return image
    }
}

@MainActor
final class TabGroupColorSwatchButton: NSButton {
    static let buttonSize: CGFloat = 22
    private static let dotDiameter: CGFloat = 10
    private static let ringDiameter: CGFloat = 16

    let groupColor: TabGroupColor
    var isSelectedColor: Bool {
        didSet {
            guard isSelectedColor != oldValue else { return }
            syncAccessibilityState()
            needsDisplay = true
        }
    }

    var theme: MewtyTheme {
        didSet {
            guard theme != oldValue else { return }
            needsDisplay = true
        }
    }

    private var isHovered = false
    private var trackingArea: NSTrackingArea?

    init(groupColor: TabGroupColor, isSelected: Bool, theme: MewtyTheme) {
        self.groupColor = groupColor
        self.isSelectedColor = isSelected
        self.theme = theme
        super.init(frame: NSRect(x: 0, y: 0, width: Self.buttonSize, height: Self.buttonSize))
        isBordered = false
        title = ""
        setButtonType(.momentaryChange)
        translatesAutoresizingMaskIntoConstraints = false
        toolTip = groupColor.displayName
        setAccessibilityRole(.button)
        setAccessibilityLabel(groupColor.displayName)
        setAccessibilityIdentifier("tabGroupColorSwatch.\(groupColor.rawValue)")
        syncAccessibilityState()

        NSLayoutConstraint.activate([
            widthAnchor.constraint(equalToConstant: Self.buttonSize),
            heightAnchor.constraint(equalToConstant: Self.buttonSize),
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    private func syncAccessibilityState() {
        setAccessibilityValue(isSelectedColor ? "selected" : nil)
    }

    override func updateTrackingAreas() {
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

    override func mouseEntered(with _: NSEvent) {
        isHovered = true
        needsDisplay = true
    }

    override func mouseExited(with _: NSEvent) {
        isHovered = false
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        let resolved = groupColor.color(for: theme).nsColor

        let dotRect = NSRect(
            x: (bounds.width - Self.dotDiameter) / 2,
            y: (bounds.height - Self.dotDiameter) / 2,
            width: Self.dotDiameter,
            height: Self.dotDiameter
        )
        resolved.setFill()
        NSBezierPath(ovalIn: dotRect).fill()

        if isSelectedColor {
            let ringRect = NSRect(
                x: (bounds.width - Self.ringDiameter) / 2,
                y: (bounds.height - Self.ringDiameter) / 2,
                width: Self.ringDiameter,
                height: Self.ringDiameter
            )
            let ringPath = NSBezierPath(ovalIn: ringRect)
            ringPath.lineWidth = 1.5
            resolved.setStroke()
            ringPath.stroke()
        } else if isHovered {
            let ringRect = NSRect(
                x: (bounds.width - Self.ringDiameter) / 2,
                y: (bounds.height - Self.ringDiameter) / 2,
                width: Self.ringDiameter,
                height: Self.ringDiameter
            )
            let ringPath = NSBezierPath(ovalIn: ringRect)
            ringPath.lineWidth = 1.0
            theme.tertiary.withAlpha(0.55).nsColor.setStroke()
            ringPath.stroke()
        }
    }
}

/// Inline horizontal row of five cool-toned color dots embedded directly in a `TabGroupHeaderView`
/// right-click `NSMenuItem` (`item.view`).
@MainActor
final class TabGroupColorMenuView: NSView {
    let selectedColor: TabGroupColor
    let swatchButtons: [TabGroupColorSwatchButton]

    private weak var parentMenu: NSMenu?
    private let onSelectColor: (TabGroupColor) -> Void

    init(
        selectedColor: TabGroupColor,
        theme: MewtyTheme,
        parentMenu: NSMenu?,
        onSelectColor: @escaping (TabGroupColor) -> Void
    ) {
        self.selectedColor = selectedColor
        self.parentMenu = parentMenu
        self.onSelectColor = onSelectColor
        self.swatchButtons = TabGroupColor.allCases.map { color in
            TabGroupColorSwatchButton(
                groupColor: color,
                isSelected: color == selectedColor,
                theme: theme
            )
        }
        super.init(frame: NSRect(x: 0, y: 0, width: 156, height: 28))
        setAccessibilityIdentifier("tabGroupHeader.colorMenuRow")

        let stack = NSStackView(views: swatchButtons)
        stack.orientation = .horizontal
        stack.alignment = .centerY
        stack.spacing = 4
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)

        for button in swatchButtons {
            button.target = self
            button.action = #selector(handleSwatchButton(_:))
        }

        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 12),
            stack.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func button(for color: TabGroupColor) -> TabGroupColorSwatchButton? {
        swatchButtons.first { $0.groupColor == color }
    }

    @objc private func handleSwatchButton(_ sender: TabGroupColorSwatchButton) {
        let chosen = sender.groupColor
        (enclosingMenuItem?.menu ?? parentMenu)?.cancelTracking()
        onSelectColor(chosen)
    }
}

// MARK: - Colored Subheading Group Header View

/// Minimalist colored-subheading tab group header (`22pt` height) inside `TabRailView`:
/// - Group color appears once: as the `11pt` medium title text itself (`x = 10`, aligned with tab status dots).
/// - Expanded: quiet title only — no chevron, count, button, or background at rest.
/// - Collapsed: member count `5pt` after title + priority `StatusDotView` (`6pt`, centered `13pt` from right edge),
///   highlighting with `tabActiveBackground` / `tabActiveBorder` when the active tab lives inside the collapsed group.
@MainActor
final class TabGroupHeaderView: HoverTrackingView, NSTextFieldDelegate {
    enum CollapsedStatus: Equatable {
        case waiting
        case running
        case unreadCompleted
    }

    private struct RenderSignature: Equatable {
        let themeID: String
        let name: String
        let color: TabGroupColor
        let isCollapsed: Bool
        let memberCount: Int
        let collapsedStatus: CollapsedStatus?
        let hasActiveMember: Bool
        let statusIndicatorStyle: TabStatusIndicatorStyle
    }

    static let rowHeight: CGFloat = 22

    /// Resolves the highest-priority collapsed status dot for a group's member tabs using
    /// `TabSnapshot`'s existing `isWaitingForIntervention`, `isRunningOrActive`, and `hasUnreadNotification`.
    static func collapsedStatus(for members: [TabSnapshot]) -> CollapsedStatus? {
        if members.contains(where: \.isWaitingForIntervention) {
            return .waiting
        }
        if members.contains(where: \.isRunningOrActive) {
            return .running
        }
        if members.contains(where: \.hasUnreadNotification) {
            return .unreadCompleted
        }
        return nil
    }

    let groupID: UUID
    private let onRailAction: (TabRailAction) -> Void

    private var theme: MewtyTheme
    private var displayPreferences: ChromeDisplayPreferences

    private let pillBackgroundView = NSView()
    private let titleField = NSTextField(labelWithString: "")
    private let countField = NSTextField(labelWithString: "")
    private let statusDot = StatusDotView(diameter: 6)
    private let renameContainerView = NSView()
    private let renameField = NSTextField()

    private var titleTrailingExpandedConstraint: NSLayoutConstraint?
    private var countLeadingConstraint: NSLayoutConstraint?
    private var countTrailingToEdgeConstraint: NSLayoutConstraint?
    private var countTrailingToDotConstraint: NSLayoutConstraint?

    private var currentGroup: TabGroup?
    private var memberCount = 0
    private var currentCollapsedStatus: CollapsedStatus?
    private var hasActiveMember = false
    private var lastRenderSignature: RenderSignature?
    private var isEditingTitle = false

    // Clean internal accessors for deterministic UI tests.
    var contextMenuPresenterForTesting: ((NSMenu) -> Void)?
    var pillBackgroundViewForTesting: NSView { pillBackgroundView }
    var titleTextField: NSTextField { titleField }
    var countTextField: NSTextField { countField }
    var collapsedStatusDotView: StatusDotView { statusDot }
    var renameContainerViewForTesting: NSView { renameContainerView }
    var renameTextField: NSTextField { renameField }
    var isEditingTitleForTesting: Bool { isEditingTitle }

    init(
        groupID: UUID,
        theme: MewtyTheme,
        displayPreferences: ChromeDisplayPreferences = .default,
        onRailAction: @escaping (TabRailAction) -> Void
    ) {
        self.groupID = groupID
        self.theme = theme
        self.displayPreferences = displayPreferences
        self.onRailAction = onRailAction
        super.init(frame: .zero)
        setupViews()
    }

    private func setupViews() {
        translatesAutoresizingMaskIntoConstraints = false
        setAccessibilityIdentifier("tabGroupHeader.container")

        onAction = { [weak self] in
            guard let self, !self.isEditingTitle else { return }
            self.onRailAction(.toggleGroupCollapsed(self.groupID))
        }

        pillBackgroundView.wantsLayer = true
        pillBackgroundView.layer?.cornerRadius = theme.tabCornerRadius
        pillBackgroundView.translatesAutoresizingMaskIntoConstraints = false
        pillBackgroundView.setAccessibilityIdentifier("tabGroupHeader.pillBackground")

        titleField.font = UITypography.badge
        titleField.lineBreakMode = .byTruncatingTail
        titleField.maximumNumberOfLines = 1
        titleField.allowsDefaultTighteningForTruncation = true
        titleField.cell?.truncatesLastVisibleLine = true
        titleField.setContentHuggingPriority(.defaultHigh, for: .horizontal)
        titleField.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        titleField.translatesAutoresizingMaskIntoConstraints = false
        titleField.setAccessibilityIdentifier("tabGroupHeader.titleField")

        countField.font = UITypography.monoCaption(weight: .regular)
        countField.setContentHuggingPriority(.required, for: .horizontal)
        countField.setContentCompressionResistancePriority(.required, for: .horizontal)
        countField.isHidden = true
        countField.translatesAutoresizingMaskIntoConstraints = false
        countField.setAccessibilityIdentifier("tabGroupHeader.countField")

        statusDot.isHidden = true
        statusDot.setAccessibilityIdentifier("tabGroupHeader.statusDot")

        renameContainerView.wantsLayer = true
        renameContainerView.layer?.cornerRadius = UIRadius.xs
        renameContainerView.layer?.borderWidth = 1
        renameContainerView.isHidden = true
        renameContainerView.translatesAutoresizingMaskIntoConstraints = false
        renameContainerView.setAccessibilityIdentifier("tabGroupHeader.renameContainer")

        renameField.font = UITypography.badge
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

        addSubview(pillBackgroundView)
        addSubview(titleField)
        addSubview(countField)
        addSubview(statusDot)
        addSubview(renameContainerView)

        let titleTrailingExpanded = titleField.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -8)
        let countLeading = countField.leadingAnchor.constraint(equalTo: titleField.trailingAnchor, constant: 5)
        let countTrailingEdge = countField.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -8)
        let countTrailingDot = countField.trailingAnchor.constraint(lessThanOrEqualTo: statusDot.leadingAnchor, constant: -6)
        countLeading.isActive = false
        countTrailingEdge.isActive = false
        countTrailingDot.isActive = false

        titleTrailingExpandedConstraint = titleTrailingExpanded
        countLeadingConstraint = countLeading
        countTrailingToEdgeConstraint = countTrailingEdge
        countTrailingToDotConstraint = countTrailingDot

        NSLayoutConstraint.activate([
            heightAnchor.constraint(equalToConstant: Self.rowHeight),

            pillBackgroundView.leadingAnchor.constraint(equalTo: leadingAnchor),
            pillBackgroundView.topAnchor.constraint(equalTo: topAnchor),
            pillBackgroundView.trailingAnchor.constraint(equalTo: trailingAnchor),
            pillBackgroundView.bottomAnchor.constraint(equalTo: bottomAnchor),

            titleField.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 10),
            titleField.centerYAnchor.constraint(equalTo: centerYAnchor),
            titleTrailingExpanded,

            countField.centerYAnchor.constraint(equalTo: centerYAnchor),

            statusDot.centerXAnchor.constraint(equalTo: trailingAnchor, constant: -13),
            statusDot.centerYAnchor.constraint(equalTo: centerYAnchor),

            renameContainerView.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 5),
            renameContainerView.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -8),
            renameContainerView.centerYAnchor.constraint(equalTo: centerYAnchor),
            renameContainerView.heightAnchor.constraint(equalToConstant: 18),

            renameField.leadingAnchor.constraint(equalTo: renameContainerView.leadingAnchor, constant: 5),
            renameField.trailingAnchor.constraint(equalTo: renameContainerView.trailingAnchor, constant: -5),
            renameField.centerYAnchor.constraint(equalTo: renameContainerView.centerYAnchor),
        ])
    }

    func applyTheme(_ theme: MewtyTheme) {
        guard self.theme != theme else { return }
        self.theme = theme
        lastRenderSignature = nil

        CATransaction.withoutActions {
            pillBackgroundView.layer?.cornerRadius = theme.tabCornerRadius
        }
        performAppearanceUpdate()
    }

    func configure(
        group: TabGroup,
        memberCount: Int,
        collapsedStatus: CollapsedStatus?,
        hasActiveMember: Bool,
        displayPreferences: ChromeDisplayPreferences
    ) {
        let resolvedDotStatus = group.isCollapsed ? collapsedStatus : nil
        let signature = RenderSignature(
            themeID: theme.id,
            name: group.name,
            color: group.color,
            isCollapsed: group.isCollapsed,
            memberCount: memberCount,
            collapsedStatus: resolvedDotStatus,
            hasActiveMember: hasActiveMember,
            statusIndicatorStyle: displayPreferences.statusIndicatorStyle
        )
        guard signature != lastRenderSignature else { return }
        lastRenderSignature = signature

        self.currentGroup = group
        self.memberCount = memberCount
        self.currentCollapsedStatus = resolvedDotStatus
        self.hasActiveMember = hasActiveMember
        self.displayPreferences = displayPreferences

        titleField.stringValue = group.name
        countField.stringValue = "\(memberCount)"

        syncCollapsedSubviewVisibilityAndConstraints()

        let countText = memberCount == 1 ? "1 tab" : "\(memberCount) tabs"
        let stateText = group.isCollapsed ? "collapsed" : "expanded"
        setAccessibilityLabel("\(group.name), \(countText), \(stateText)")
        performAppearanceUpdate()
    }

    private func syncCollapsedSubviewVisibilityAndConstraints() {
        let isCollapsed = currentGroup?.isCollapsed == true
        let showDot = isCollapsed && currentCollapsedStatus != nil

        titleField.isHidden = isEditingTitle
        countField.isHidden = !isCollapsed || isEditingTitle
        statusDot.isHidden = !showDot || isEditingTitle

        titleTrailingExpandedConstraint?.isActive = !isCollapsed
        countLeadingConstraint?.isActive = isCollapsed
        countTrailingToEdgeConstraint?.isActive = isCollapsed && !showDot
        countTrailingToDotConstraint?.isActive = isCollapsed && showDot
    }

    override func updateAppearance() {
        let isCollapsed = currentGroup?.isCollapsed == true

        if isCollapsed && hasActiveMember {
            let activeBg = isPressed
                ? theme.tabActiveBackground.withAlpha(max(0.08, theme.tabActiveBackground.alpha * 0.72))
                : theme.tabActiveBackground
            pillBackgroundView.layer?.backgroundColor = activeBg.cgColor
            if let border = theme.tabActiveBorder {
                pillBackgroundView.layer?.borderWidth = 1
                pillBackgroundView.layer?.borderColor = border.cgColor
            } else {
                pillBackgroundView.layer?.borderWidth = 0
                pillBackgroundView.layer?.borderColor = nil
            }
        } else {
            if isPressed {
                pillBackgroundView.layer?.backgroundColor = theme.tabActiveBackground
                    .withAlpha(max(0.08, theme.tabActiveBackground.alpha * 0.72))
                    .cgColor
            } else if isHovered {
                pillBackgroundView.layer?.backgroundColor = theme.tabHoverBackground.cgColor
            } else {
                pillBackgroundView.layer?.backgroundColor = NSColor.clear.cgColor
            }
            pillBackgroundView.layer?.borderWidth = 0
            pillBackgroundView.layer?.borderColor = nil
        }

        let resolvedGroupColor = (currentGroup?.color ?? .blue).color(for: theme)
        titleField.textColor = resolvedGroupColor.nsColor
        countField.textColor = theme.tertiary.nsColor

        renameField.textColor = theme.foreground.nsColor
        renameContainerView.layer?.backgroundColor = (theme.isDark
            ? MewtyColor.black.withAlpha(0.32)
            : MewtyColor.white.withAlpha(0.92)).cgColor
        renameContainerView.layer?.borderColor = theme.accent.withAlpha(0.85).cgColor

        let indicatorStyle = displayPreferences.statusIndicatorStyle
        if isCollapsed, let status = currentCollapsedStatus {
            switch status {
            case .waiting:
                statusDot.configure(
                    status: .waitingInput,
                    theme: theme,
                    indicatorStyle: indicatorStyle
                )
            case .running:
                statusDot.configure(
                    status: .running,
                    theme: theme,
                    indicatorStyle: indicatorStyle
                )
            case .unreadCompleted:
                statusDot.configure(
                    status: .idle,
                    theme: theme,
                    indicatorStyle: indicatorStyle,
                    hasUnreadNotification: true,
                    isActiveTab: false
                )
            }
        } else {
            statusDot.configure(color: .clear, breathing: false)
        }
    }

    // MARK: - Inline Rename

    func beginInlineRename() {
        guard !isEditingTitle, let group = currentGroup else { return }
        isEditingTitle = true
        setPressedState(false)
        renameField.stringValue = group.name

        syncCollapsedSubviewVisibilityAndConstraints()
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
        syncCollapsedSubviewVisibilityAndConstraints()

        if resignFirstResponder,
           let window,
           window.firstResponder === renameField.currentEditor() || window.firstResponder === renameField
        {
            window.makeFirstResponder(nil)
        }

        if commit,
           let sanitized = StringSanitizers.sanitizedSingleLineName(rawText),
           sanitized != currentGroup?.name
        {
            onRailAction(.renameGroup(id: groupID, name: sanitized))
        }

        performAppearanceUpdate()
        if restoreTerminalFocus {
            onRailAction(.finishInlineRename)
        }
    }

    func control(_: NSControl, textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
        InlineRenameCommandHandler.handle(
            textView: textView,
            commandSelector: commandSelector,
            onCommit: { finishInlineRename(commit: true, restoreTerminalFocus: true) },
            onCancel: { finishInlineRename(commit: false, restoreTerminalFocus: true) }
        )
    }

    func controlTextDidEndEditing(_: Notification) {
        guard isEditingTitle else { return }
        finishInlineRename(commit: true, restoreTerminalFocus: false, resignFirstResponder: false)
    }

    override func viewWillMove(toSuperview newSuperview: NSView?) {
        if newSuperview == nil, isEditingTitle {
            finishInlineRename(commit: false, restoreTerminalFocus: false)
        }
        super.viewWillMove(toSuperview: newSuperview)
    }

    override func isAccessibilityElement() -> Bool {
        !isEditingTitle && super.isAccessibilityElement()
    }

    // MARK: - Mouse & Context Menu

    override func hitTest(_ point: NSPoint) -> NSView? {
        guard let hit = super.hitTest(point) else { return nil }
        if isEditingTitle, hit.isDescendant(of: renameField) {
            return hit
        }
        return self
    }

    override func mouseDown(with event: NSEvent) {
        if event.modifierFlags.contains(.control) {
            rightMouseDown(with: event)
            return
        }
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
            title: "Rename…",
            action: #selector(handleRenameMenu),
            keyEquivalent: ""
        )
        renameItem.target = self
        menu.addItem(renameItem)

        let colorItem = NSMenuItem(title: "Color", action: nil, keyEquivalent: "")
        colorItem.view = TabGroupColorMenuView(
            selectedColor: group.color,
            theme: theme,
            parentMenu: menu
        ) { [weak self] chosenColor in
            guard let self else { return }
            self.onRailAction(.setGroupColor(id: self.groupID, color: chosenColor))
        }
        menu.addItem(colorItem)

        let ungroupItem = NSMenuItem(
            title: "Ungroup",
            action: #selector(handleUngroupMenu),
            keyEquivalent: ""
        )
        ungroupItem.target = self
        menu.addItem(ungroupItem)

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

    @objc private func handleUngroupMenu() {
        onRailAction(.ungroup(groupID))
    }
}
