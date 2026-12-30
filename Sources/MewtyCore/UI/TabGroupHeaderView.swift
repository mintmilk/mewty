import AppKit
import Foundation
import QuartzCore

// MARK: - Group Color Dot Rendering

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

// MARK: - Colored Subheading Group Header View

/// Minimalist colored-subheading tab group header (`22pt` height) inside `TabRailView`:
/// - Group color appears once: as the `11pt` medium title text itself (`x = 10`, aligned with tab status dots).
/// - Expanded: quiet title only — no chevron, count, button, or background at rest.
/// - Collapsed: member count `5pt` after title + priority `StatusDotView` (`6pt`, centered `13pt` from right edge),
///   highlighting with `tabActiveBackground` / `tabActiveBorder` when the active tab lives inside the collapsed group.
@MainActor
final class TabGroupHeaderView: HoverTrackingView {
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

    let pillBackgroundView = NSView()
    private let titleField = NSTextField(labelWithString: "")
    private let countField = NSTextField(labelWithString: "")
    private let statusDot = StatusDotView(diameter: 6)
    private let renameController = InlineRenameController(
        font: UITypography.badge,
        accessibilityPrefix: "tabGroupHeader"
    )

    private var titleTrailingExpandedConstraint: NSLayoutConstraint?
    private var countLeadingConstraint: NSLayoutConstraint?
    private var countTrailingToEdgeConstraint: NSLayoutConstraint?
    private var countTrailingToDotConstraint: NSLayoutConstraint?

    private var currentGroup: TabGroup?
    private var memberCount = 0
    private var currentCollapsedStatus: CollapsedStatus?
    private var hasActiveMember = false
    private var lastRenderSignature: RenderSignature?

    var presentContextMenu: (NSMenu, NSEvent, NSView) -> Void = { NSMenu.popUpContextMenu($0, with: $1, for: $2) }
    var titleTextField: NSTextField { titleField }
    var countTextField: NSTextField { countField }
    var collapsedStatusDotView: StatusDotView { statusDot }
    var renameContainerView: NSView { renameController.containerView }
    var renameTextField: NSTextField { renameController.textField }
    var isEditingTitle: Bool { renameController.isEditing }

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

        renameController.onWillBegin = { [weak self] in
            guard let self else { return }
            self.setPressedState(false)
            self.syncCollapsedSubviewVisibilityAndConstraints()
            self.performAppearanceUpdate()
        }
        renameController.onDidEnd = { [weak self] commit, rawText, restoreTerminalFocus in
            guard let self else { return }
            self.syncCollapsedSubviewVisibilityAndConstraints()
            if commit,
               let sanitized = StringSanitizers.sanitizedSingleLineName(rawText),
               sanitized != self.currentGroup?.name
            {
                self.onRailAction(.renameGroup(id: self.groupID, name: sanitized))
            }
            self.performAppearanceUpdate()
            if restoreTerminalFocus {
                self.onRailAction(.finishInlineRename)
            }
        }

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
            hasActiveMember: hasActiveMember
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

        renameController.applyTheme(theme)

        if isCollapsed, let status = currentCollapsedStatus {
            switch status {
            case .waiting:
                statusDot.configure(tone: .attention, theme: theme)
            case .running:
                statusDot.configure(tone: .running, theme: theme)
            case .unreadCompleted:
                statusDot.configure(tone: .completed, theme: theme)
            }
        } else {
            statusDot.configure(color: .clear, breathing: false)
        }
    }

    // MARK: - Inline Rename

    func beginInlineRename() {
        guard !isEditingTitle, let group = currentGroup else { return }
        renameController.begin(initialText: group.name, in: self)
    }

    func finishInlineRename(
        commit: Bool,
        restoreTerminalFocus: Bool = false,
        resignFirstResponder: Bool = true
    ) {
        renameController.finish(
            commit: commit,
            restoreTerminalFocus: restoreTerminalFocus,
            resignFirstResponder: resignFirstResponder,
            in: self
        )
    }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
        renameController.control(control, textView: textView, doCommandBy: commandSelector)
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
        if isEditingTitle, hit.isDescendant(of: renameTextField) {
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

        let allColors = TabGroupColor.allCases
        let paletteMenu = NSMenu.palette(
            colors: allColors.map { $0.color(for: theme).nsColor },
            titles: allColors.map(\.displayName)
        ) { [weak self] palette in
            guard let self,
                  let selected = palette.selectedItems.first,
                  let index = palette.items.firstIndex(of: selected),
                  allColors.indices.contains(index)
            else { return }
            self.onRailAction(.setGroupColor(id: self.groupID, color: allColors[index]))
        }
        paletteMenu.selectionMode = .selectOne
        if let selectedIndex = allColors.firstIndex(of: group.color),
           paletteMenu.items.indices.contains(selectedIndex)
        {
            paletteMenu.selectedItems = [paletteMenu.items[selectedIndex]]
        }
        let colorItem = NSMenuItem(title: "Color", action: nil, keyEquivalent: "")
        colorItem.submenu = paletteMenu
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
        presentContextMenu(menu, event, self)
        syncHoverStateFromCursor()
    }

    @objc private func handleRenameMenu() {
        beginInlineRename()
    }

    @objc private func handleUngroupMenu() {
        onRailAction(.ungroup(groupID))
    }
}
