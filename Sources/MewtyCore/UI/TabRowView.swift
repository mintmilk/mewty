import AppKit
import Foundation
import QuartzCore

/// Whisper-quiet disclosure pill inside `TabRowView` shown only when a tab has subagents.
@MainActor
private final class SubagentDisclosureButton: HoverTrackingView {
    private struct RenderSignature: Equatable {
        let expanded: Bool
        let activeCount: Int
        let totalCount: Int
        let hasWaiting: Bool
    }

    var onToggle: (() -> Void)? {
        get { onAction }
        set { onAction = newValue }
    }

    private var theme: MewtyTheme
    private let chevronView = NSImageView()
    private let countField = NSTextField(labelWithString: "")

    private var lastSignature: RenderSignature?
    private var isExpanded = true
    private var activeCount = 0
    private var totalCount = 0
    private var hasWaiting = false

    init(theme: MewtyTheme) {
        self.theme = theme
        super.init(frame: .zero)
        layer?.cornerRadius = UIRadius.xs
        translatesAutoresizingMaskIntoConstraints = false
        setContentHuggingPriority(.required, for: .horizontal)
        setContentCompressionResistancePriority(.required, for: .horizontal)
        setAccessibilityIdentifier("tabRow.subagentDisclosure")

        chevronView.imageScaling = .scaleProportionallyDown
        chevronView.translatesAutoresizingMaskIntoConstraints = false

        countField.font = UITypography.monoCaption
        countField.alignment = .right
        countField.translatesAutoresizingMaskIntoConstraints = false

        addSubview(chevronView)
        addSubview(countField)

        NSLayoutConstraint.activate([
            heightAnchor.constraint(equalToConstant: 18),
            chevronView.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 4),
            chevronView.centerYAnchor.constraint(equalTo: centerYAnchor),
            chevronView.widthAnchor.constraint(equalToConstant: 8),
            chevronView.heightAnchor.constraint(equalToConstant: 8),

            countField.leadingAnchor.constraint(equalTo: chevronView.trailingAnchor, constant: 2),
            countField.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -4),
            countField.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
    }

    func applyTheme(_ theme: MewtyTheme) {
        guard self.theme != theme else { return }
        self.theme = theme
        performAppearanceUpdate()
    }

    func configure(expanded: Bool, activeCount: Int, totalCount: Int, hasWaiting: Bool) {
        let signature = RenderSignature(
            expanded: expanded,
            activeCount: activeCount,
            totalCount: totalCount,
            hasWaiting: hasWaiting
        )
        guard signature != lastSignature else { return }
        lastSignature = signature

        self.isExpanded = expanded
        self.activeCount = activeCount
        self.totalCount = totalCount
        self.hasWaiting = hasWaiting

        let symbol = expanded ? "chevron.down" : "chevron.right"
        let actionLabel = expanded ? "Collapse subagents" : "Expand subagents"
        let cfg = NSImage.SymbolConfiguration(pointSize: 8, weight: .semibold)
        chevronView.image = NSImage(systemSymbolName: symbol, accessibilityDescription: actionLabel)?
            .withSymbolConfiguration(cfg)

        countField.stringValue = activeCount > 0 ? "\(activeCount)" : "\(totalCount)"
        let description = activeCount > 0
            ? "\(activeCount) active / \(totalCount) subagent\(totalCount == 1 ? "" : "s") · Click or ⌘⇧E to \(expanded ? "collapse" : "expand")"
            : "\(totalCount) completed subagent\(totalCount == 1 ? "" : "s") · Click or ⌘⇧E to \(expanded ? "collapse" : "expand")"
        toolTip = description
        setAccessibilityLabel(description)
        performAppearanceUpdate()
    }

    override func updateAppearance() {
        if isPressed {
            layer?.backgroundColor = theme.tabActiveBackground.cgColor
        } else if isHovered {
            layer?.backgroundColor = theme.tabHoverBackground.cgColor
        } else if hasWaiting {
            layer?.backgroundColor = theme.danger.withAlpha(0.16).cgColor
        } else if activeCount > 0 {
            layer?.backgroundColor = theme.warning.withAlpha(0.15).cgColor
        } else if totalCount > 0 {
            layer?.backgroundColor = theme.success.withAlpha(0.11).cgColor
        } else {
            layer?.backgroundColor = NSColor.clear.cgColor
        }

        let tint: NSColor
        if hasWaiting {
            tint = theme.danger.withAlpha(0.96).nsColor
        } else if activeCount > 0 {
            tint = theme.warning.withAlpha(0.94).nsColor
        } else if totalCount > 0 {
            tint = theme.success.withAlpha(0.86).nsColor
        } else {
            tint = theme.tertiary.withAlpha(0.85).nsColor
        }
        chevronView.contentTintColor = tint
        countField.textColor = tint
    }

    override func mouseDown(with event: NSEvent) {
        guard !isHidden else { return }
        if event.modifierFlags.contains(.control) {
            setPressedState(false)
            superview?.rightMouseDown(with: event)
            return
        }
        if (superview as? HoverTrackingView)?.isTrackingPress == true {
            return
        }
        super.mouseDown(with: event)
    }
}

/// Whisper-quiet hover-revealed close button (`×`) occupying `TabRowView`'s trailing badge slot.
/// Zero visual chrome at rest; surfaces when the parent row is hovered and provides subtle
/// inner pill feedback when directly hovered or pressed without interfering with row selection.
@MainActor
private final class TabCloseButton: HoverTrackingView {
    static let buttonSize: CGFloat = 18

    var onClose: (() -> Void)? {
        get { onAction }
        set { onAction = newValue }
    }

    var onPressTrackingEnded: (() -> Void)?

    private var theme: MewtyTheme
    private let symbolView = NSImageView()
    private var isActiveRow = false
    private var tabTitle = ""

    init(theme: MewtyTheme) {
        self.theme = theme
        super.init(frame: .zero)
        layer?.cornerRadius = UIRadius.xs
        translatesAutoresizingMaskIntoConstraints = false
        setContentHuggingPriority(.required, for: .horizontal)
        setContentCompressionResistancePriority(.required, for: .horizontal)
        setAccessibilityIdentifier("tabRow.closeButton")
        toolTip = "Close Tab"
        setAccessibilityLabel("Close Tab")

        symbolView.imageScaling = .scaleProportionallyDown
        symbolView.translatesAutoresizingMaskIntoConstraints = false
        let config = NSImage.SymbolConfiguration(pointSize: 9, weight: .semibold)
        symbolView.image = NSImage(
            systemSymbolName: "xmark",
            accessibilityDescription: "Close Tab"
        )?.withSymbolConfiguration(config)

        addSubview(symbolView)

        NSLayoutConstraint.activate([
            widthAnchor.constraint(equalToConstant: Self.buttonSize),
            heightAnchor.constraint(equalToConstant: Self.buttonSize),

            symbolView.centerXAnchor.constraint(equalTo: centerXAnchor),
            symbolView.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])

        performAppearanceUpdate()
    }

    func applyTheme(_ theme: MewtyTheme) {
        guard self.theme != theme else { return }
        self.theme = theme
        performAppearanceUpdate()
    }

    func setActiveRow(_ active: Bool) {
        guard isActiveRow != active else { return }
        isActiveRow = active
        performAppearanceUpdate()
    }

    func setTabTitle(_ title: String) {
        guard tabTitle != title else { return }
        tabTitle = title
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        setAccessibilityLabel(trimmed.isEmpty ? "Close Tab" : "Close \(trimmed)")
    }

    override func updateAppearance() {
        let activeTint = isActiveRow ? theme.tabActiveForeground : theme.foreground
        let useLightOverlay = isActiveRow
            ? (theme.tabActiveForeground.relativeLuminance > 0.5)
            : theme.isDark
        let overlayBase = useLightOverlay ? MewtyColor.white : MewtyColor.black

        if isPressed {
            layer?.backgroundColor = overlayBase.withAlpha(useLightOverlay ? 0.16 : 0.12).cgColor
            symbolView.contentTintColor = activeTint.withAlpha(0.96).nsColor
        } else if isHovered {
            layer?.backgroundColor = overlayBase.withAlpha(useLightOverlay ? 0.10 : 0.07).cgColor
            symbolView.contentTintColor = activeTint.withAlpha(0.92).nsColor
        } else {
            layer?.backgroundColor = NSColor.clear.cgColor
            if isActiveRow {
                symbolView.contentTintColor = theme.tabActiveForeground.withAlpha(useLightOverlay ? 0.66 : 0.60).nsColor
            } else {
                symbolView.contentTintColor = theme.secondary.withAlpha(0.84).nsColor
            }
        }
    }

    override func didEndPressTracking() {
        onPressTrackingEnded?()
    }

    override func mouseDown(with event: NSEvent) {
        guard !isHidden else { return }
        if event.modifierFlags.contains(.control) {
            setPressedState(false)
            superview?.rightMouseDown(with: event)
            return
        }
        if (superview as? HoverTrackingView)?.isTrackingPress == true {
            return
        }
        super.mouseDown(with: event)
    }

    override func isAccessibilityElement() -> Bool {
        !isHidden && super.isAccessibilityElement()
    }

    override func accessibilityPerformPress() -> Bool {
        guard !isHidden else { return false }
        return super.accessibilityPerformPress()
    }
}

/// Minimal conversation tab row rendered inside `TabRailView`:
/// - Standard mode: optional Adobe Illustrator-style leading vertical tag/layer bar + 3-state status dot
///   + Line 1 working-directory / project label (inline-renameable) + optional Line 2 agent-returned title
///   + optional subagent disclosure + trailing 1–9 shortcut hint that swaps in-place to a hover-revealed `×`
///   close button with zero layout shift.
/// - Inbox mode: 2-line attention/activity card with Line 1 working-directory label and Line 2 semantic
///   status/notification/title subtitle (red waiting, green completed, yellow running) + leading tag/layer bar
///   + top-right hover-revealed `×` close button aligned with the title line.
/// - Hover `×` click and middle-click both close the tab (inheriting close confirmation);
///   right-click / Control+Click opens the full tab actions menu.
/// - Fully theme- and preference-driven with render-signature equality guards and VoiceOver support.
@MainActor
final class TabRowView: HoverTrackingView, NSTextFieldDelegate {
    private struct RenderSignature: Equatable {
        let themeID: String
        let displayTitle: String
        let customTitle: String?
        let agentTitle: String?
        let projectName: String
        let workingDirectory: String
        let agentKind: AgentKind
        let status: AgentStatus
        let latestNotification: String?
        let hasUnreadNotification: Bool
        let isActive: Bool
        let isSubagentTreeExpanded: Bool
        let subagentCount: Int
        let activeSubagentCount: Int
        let hasWaitingSubagent: Bool
        let tag: TabTag?
        let groupID: UUID?
        let groupName: String?
        let groupColor: TabTagColor?
        let isLastInGroup: Bool
        let hasVisibleSubagents: Bool
        let shortcutBadge: String
        let isInboxMode: Bool
        let statusIndicatorStyle: TabStatusIndicatorStyle
        let showTabShortcutNumbers: Bool
    }

    let tabID: UUID
    private let onSelect: (UUID) -> Void
    private let onCloseTab: ((UUID) -> Void)?
    private let onToggleSubagents: ((UUID) -> Void)?
    private let onRenameTab: ((UUID, String?) -> Void)?
    private let onSetTag: ((UUID, TabTag?) -> Void)?
    private let onRequestNewGroup: ((UUID) -> Void)?
    private let onAssignToGroup: ((UUID, UUID) -> Void)?
    private let onRemoveFromGroup: ((UUID) -> Void)?
    private let onRequestRenameGroup: ((UUID) -> Void)?
    private let onSetGroupColor: ((UUID, TabTagColor) -> Void)?
    private let onUngroup: ((UUID) -> Void)?
    private let onCopyWorkingDirectory: ((UUID) -> Void)?
    private let onFinishInlineRename: (() -> Void)?
    private let availableGroupsProvider: (() -> [TabGroup])?

    private var theme: MewtyTheme
    private var displayPreferences: ChromeDisplayPreferences

    private let pillBackgroundView = NSView()
    private let indicatorBar = NSView()
    private let dotView = StatusDotView(diameter: 6)
    private let groupRailView = NSView()
    private let tagStripeView = NSView()
    private let titleField = NSTextField(labelWithString: "")
    private let renameContainerView = NSView()
    private let renameField = NSTextField()
    private let subtitleField = NSTextField(labelWithString: "")
    private let indexField = NSTextField(labelWithString: "")
    private let subagentToggle: SubagentDisclosureButton
    private let closeButton: TabCloseButton

    private var heightConstraint: NSLayoutConstraint?
    private var pillLeadingConstraint: NSLayoutConstraint?
    private var pillTopConstraint: NSLayoutConstraint?
    private var pillBottomConstraint: NSLayoutConstraint?
    private var groupRailBottomConstraint: NSLayoutConstraint?
    private var titleCenterYConstraint: NSLayoutConstraint?
    private var titleTopConstraint: NSLayoutConstraint?
    private var indicatorWidthConstraint: NSLayoutConstraint?
    private var indicatorHeightConstraint: NSLayoutConstraint?
    private var tagStripeLeadingConstraint: NSLayoutConstraint?
    private var tagStripeHeightConstraint: NSLayoutConstraint?
    private var dotLeadingConstraint: NSLayoutConstraint?
    private var titleLeadingConstraint: NSLayoutConstraint?
    private var titleTrailingToCloseSlotConstraint: NSLayoutConstraint?
    private var titleTrailingToToggleConstraint: NSLayoutConstraint?

    private var currentSnapshot: TabSnapshot?
    private var lastRenderSignature: RenderSignature?
    private var isInboxMode = false
    private var showsTwoLines = false
    private var isActive = false
    private var isLastInGroup = false
    private var hasVisibleSubagents = false
    private var isEditingTitle = false
    private var initialRenameText = ""

    // Clean internal accessors for deterministic UI tests (Wave 4 migration away from subviews indexing).
    var contextMenuPresenterForTesting: ((NSMenu) -> Void)?
    var pillBackgroundViewForTesting: NSView { pillBackgroundView }
    var indicatorBarView: NSView { indicatorBar }
    var statusDotView: StatusDotView { dotView }
    var groupRailBarView: NSView { groupRailView }
    var tagStripeBarView: NSView { tagStripeView }
    var titleTextField: NSTextField { titleField }
    var renameContainerViewForTesting: NSView { renameContainerView }
    var renameTextField: NSTextField { renameField }
    var subtitleTextField: NSTextField { subtitleField }
    var indexTextField: NSTextField { indexField }
    var subagentDisclosureView: NSView { subagentToggle }
    var closeButtonView: NSView { closeButton }
    var isEditingTitleForTesting: Bool { isEditingTitle }

    init(
        tabID: UUID,
        theme: MewtyTheme,
        displayPreferences: ChromeDisplayPreferences = .default,
        onSelect: @escaping (UUID) -> Void,
        onCloseTab: ((UUID) -> Void)? = nil,
        onToggleSubagents: ((UUID) -> Void)? = nil,
        onRenameTab: ((UUID, String?) -> Void)? = nil,
        onSetTag: ((UUID, TabTag?) -> Void)? = nil,
        onRequestNewGroup: ((UUID) -> Void)? = nil,
        onAssignToGroup: ((UUID, UUID) -> Void)? = nil,
        onRemoveFromGroup: ((UUID) -> Void)? = nil,
        onRequestRenameGroup: ((UUID) -> Void)? = nil,
        onSetGroupColor: ((UUID, TabTagColor) -> Void)? = nil,
        onUngroup: ((UUID) -> Void)? = nil,
        onCopyWorkingDirectory: ((UUID) -> Void)? = nil,
        onFinishInlineRename: (() -> Void)? = nil,
        availableGroupsProvider: (() -> [TabGroup])? = nil
    ) {
        self.tabID = tabID
        self.theme = theme
        self.displayPreferences = displayPreferences
        self.onSelect = onSelect
        self.onCloseTab = onCloseTab
        self.onToggleSubagents = onToggleSubagents
        self.onRenameTab = onRenameTab
        self.onSetTag = onSetTag
        self.onRequestNewGroup = onRequestNewGroup
        self.onAssignToGroup = onAssignToGroup
        self.onRemoveFromGroup = onRemoveFromGroup
        self.onRequestRenameGroup = onRequestRenameGroup
        self.onSetGroupColor = onSetGroupColor
        self.onUngroup = onUngroup
        self.onCopyWorkingDirectory = onCopyWorkingDirectory
        self.onFinishInlineRename = onFinishInlineRename
        self.availableGroupsProvider = availableGroupsProvider
        self.subagentToggle = SubagentDisclosureButton(theme: theme)
        self.closeButton = TabCloseButton(theme: theme)
        super.init(frame: .zero)
        setupViews()
    }

    private func setupViews() {
        translatesAutoresizingMaskIntoConstraints = false
        setAccessibilityIdentifier("tabRow.container")

        onAction = { [weak self] in
            guard let self, !self.isEditingTitle else { return }
            self.onSelect(self.tabID)
        }
        if onCloseTab != nil {
            onMiddleAction = { [weak self] in
                guard let self else { return }
                if self.isEditingTitle {
                    self.finishInlineRename(commit: false, restoreTerminalFocus: false)
                } else {
                    self.window?.commitActiveTextEditor()
                }
                self.onCloseTab?(self.tabID)
            }
        }

        pillBackgroundView.wantsLayer = true
        pillBackgroundView.layer?.cornerRadius = theme.tabCornerRadius
        pillBackgroundView.translatesAutoresizingMaskIntoConstraints = false
        pillBackgroundView.setAccessibilityIdentifier("tabRow.pillBackground")

        indicatorBar.wantsLayer = true
        indicatorBar.layer?.cornerRadius = max(1, theme.tabIndicatorSize / 2)
        indicatorBar.isHidden = true
        indicatorBar.translatesAutoresizingMaskIntoConstraints = false
        indicatorBar.setAccessibilityIdentifier("tabRow.indicatorBar")

        dotView.setAccessibilityIdentifier("tabRow.dotView")

        groupRailView.wantsLayer = true
        groupRailView.isHidden = true
        groupRailView.translatesAutoresizingMaskIntoConstraints = false
        groupRailView.setAccessibilityIdentifier("tabRow.groupRail")

        tagStripeView.wantsLayer = true
        tagStripeView.layer?.cornerRadius = 1.5
        tagStripeView.isHidden = true
        tagStripeView.translatesAutoresizingMaskIntoConstraints = false
        tagStripeView.setAccessibilityIdentifier("tabRow.tagStripe")

        titleField.lineBreakMode = .byTruncatingTail
        titleField.maximumNumberOfLines = 1
        titleField.allowsDefaultTighteningForTruncation = true
        titleField.cell?.truncatesLastVisibleLine = true
        titleField.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        titleField.translatesAutoresizingMaskIntoConstraints = false
        titleField.setAccessibilityIdentifier("tabRow.titleField")

        renameContainerView.wantsLayer = true
        renameContainerView.layer?.cornerRadius = UIRadius.xs
        renameContainerView.layer?.borderWidth = 1
        renameContainerView.isHidden = true
        renameContainerView.translatesAutoresizingMaskIntoConstraints = false
        renameContainerView.setAccessibilityIdentifier("tabRow.renameContainer")

        renameField.font = UITypography.compactRowTitle
        renameField.isBordered = false
        renameField.drawsBackground = false
        renameField.focusRingType = .none
        renameField.usesSingleLineMode = true
        renameField.lineBreakMode = .byClipping
        renameField.cell?.isScrollable = true
        renameField.delegate = self
        renameField.isHidden = true
        renameField.translatesAutoresizingMaskIntoConstraints = false
        renameField.setAccessibilityIdentifier("tabRow.renameField")
        renameContainerView.addSubview(renameField)

        subtitleField.font = UITypography.compactRowSubtitle
        subtitleField.lineBreakMode = .byTruncatingTail
        subtitleField.maximumNumberOfLines = 1
        subtitleField.cell?.truncatesLastVisibleLine = true
        subtitleField.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        subtitleField.isHidden = true
        subtitleField.translatesAutoresizingMaskIntoConstraints = false
        subtitleField.setAccessibilityIdentifier("tabRow.subtitleField")

        indexField.font = UITypography.monoCaption(weight: .regular)
        indexField.alignment = .center
        indexField.setContentHuggingPriority(.required, for: .horizontal)
        indexField.setContentCompressionResistancePriority(.required, for: .horizontal)
        indexField.translatesAutoresizingMaskIntoConstraints = false
        indexField.setAccessibilityIdentifier("tabRow.indexField")

        subagentToggle.isHidden = true
        subagentToggle.onToggle = { [weak self] in
            guard let self else { return }
            self.onToggleSubagents?(self.tabID)
        }

        closeButton.isHidden = true
        closeButton.onClose = { [weak self] in
            guard let self else { return }
            self.onCloseTab?(self.tabID)
        }
        closeButton.onPressTrackingEnded = { [weak self] in
            self?.performAppearanceUpdate()
        }

        addSubview(pillBackgroundView)
        addSubview(indicatorBar)
        addSubview(dotView)
        addSubview(groupRailView)
        addSubview(tagStripeView)
        addSubview(titleField)
        addSubview(renameContainerView)
        addSubview(subtitleField)
        addSubview(indexField)
        addSubview(subagentToggle)
        addSubview(closeButton)

        let rowHeight = heightAnchor.constraint(equalToConstant: 28)
        let pillLeading = pillBackgroundView.leadingAnchor.constraint(equalTo: leadingAnchor)
        let pillTop = pillBackgroundView.topAnchor.constraint(equalTo: topAnchor)
        let pillBottom = pillBackgroundView.bottomAnchor.constraint(equalTo: bottomAnchor)
        let groupRailBottom = groupRailView.bottomAnchor.constraint(equalTo: bottomAnchor)
        let titleCenterY = titleField.centerYAnchor.constraint(equalTo: centerYAnchor)
        let titleTop = titleField.topAnchor.constraint(equalTo: topAnchor, constant: 6)
        titleTop.isActive = false
        let barWidth = indicatorBar.widthAnchor.constraint(equalToConstant: max(2, theme.tabIndicatorSize))
        let barHeight = indicatorBar.heightAnchor.constraint(equalToConstant: 14)
        let tagLeading = tagStripeView.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 2)
        let tagHeight = tagStripeView.heightAnchor.constraint(equalToConstant: 16)
        let dotLeading = dotView.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 10)
        let titleLeading = titleField.leadingAnchor.constraint(equalTo: dotView.trailingAnchor, constant: 8)
        let trailingToCloseSlot = titleField.trailingAnchor.constraint(lessThanOrEqualTo: closeButton.leadingAnchor, constant: -4)
        let trailingToToggle = titleField.trailingAnchor.constraint(lessThanOrEqualTo: subagentToggle.leadingAnchor, constant: -4)
        trailingToToggle.isActive = false

        heightConstraint = rowHeight
        pillLeadingConstraint = pillLeading
        pillTopConstraint = pillTop
        pillBottomConstraint = pillBottom
        groupRailBottomConstraint = groupRailBottom
        titleCenterYConstraint = titleCenterY
        titleTopConstraint = titleTop
        indicatorWidthConstraint = barWidth
        indicatorHeightConstraint = barHeight
        tagStripeLeadingConstraint = tagLeading
        tagStripeHeightConstraint = tagHeight
        dotLeadingConstraint = dotLeading
        titleLeadingConstraint = titleLeading
        titleTrailingToCloseSlotConstraint = trailingToCloseSlot
        titleTrailingToToggleConstraint = trailingToToggle

        NSLayoutConstraint.activate([
            rowHeight,

            pillLeading,
            pillTop,
            pillBackgroundView.trailingAnchor.constraint(equalTo: trailingAnchor),
            pillBottom,

            indicatorBar.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 2),
            indicatorBar.centerYAnchor.constraint(equalTo: centerYAnchor),
            barHeight,
            barWidth,

            groupRailView.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 2),
            groupRailView.topAnchor.constraint(equalTo: topAnchor),
            groupRailBottom,
            groupRailView.widthAnchor.constraint(equalToConstant: 3),

            tagLeading,
            tagStripeView.centerYAnchor.constraint(equalTo: centerYAnchor),
            tagStripeView.widthAnchor.constraint(equalToConstant: 3),
            tagHeight,

            dotLeading,
            dotView.centerYAnchor.constraint(equalTo: titleField.centerYAnchor),

            titleLeading,
            titleCenterY,
            trailingToCloseSlot,

            renameContainerView.leadingAnchor.constraint(equalTo: dotView.trailingAnchor, constant: 6),
            renameContainerView.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -8),
            renameContainerView.centerYAnchor.constraint(equalTo: titleField.centerYAnchor),
            renameContainerView.heightAnchor.constraint(equalToConstant: 20),

            renameField.leadingAnchor.constraint(equalTo: renameContainerView.leadingAnchor, constant: 5),
            renameField.trailingAnchor.constraint(equalTo: renameContainerView.trailingAnchor, constant: -5),
            renameField.centerYAnchor.constraint(equalTo: renameContainerView.centerYAnchor),

            subtitleField.leadingAnchor.constraint(equalTo: titleField.leadingAnchor),
            subtitleField.topAnchor.constraint(equalTo: titleField.bottomAnchor, constant: 2),
            subtitleField.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -8),

            subagentToggle.trailingAnchor.constraint(equalTo: closeButton.leadingAnchor, constant: -4),
            subagentToggle.centerYAnchor.constraint(equalTo: titleField.centerYAnchor),

            closeButton.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -4),
            closeButton.centerYAnchor.constraint(equalTo: titleField.centerYAnchor),

            indexField.centerXAnchor.constraint(equalTo: closeButton.centerXAnchor),
            indexField.centerYAnchor.constraint(equalTo: titleField.centerYAnchor),
        ])
    }

    func applyTheme(_ theme: MewtyTheme) {
        guard self.theme != theme else { return }
        self.theme = theme
        lastRenderSignature = nil

        CATransaction.withoutActions {
            pillBackgroundView.layer?.cornerRadius = theme.tabCornerRadius
            indicatorWidthConstraint?.constant = max(2, theme.tabIndicatorSize)
            indicatorBar.layer?.cornerRadius = max(1, theme.tabIndicatorSize / 2)
        }
        subagentToggle.applyTheme(theme)
        closeButton.applyTheme(theme)
        performAppearanceUpdate()
    }

    /// Computes the Ghostty-aligned shortcut badge (`1`–`8` for tabs 1–8; `9` strictly on the
    /// final tab when 9+ tabs are open, matching `⌘9 = Last Tab`).
    static func shortcutBadge(
        oneBasedIndex: Int,
        totalCount: Int,
        showNumbers: Bool,
        isInboxMode: Bool
    ) -> String {
        guard showNumbers, !isInboxMode, oneBasedIndex >= 1 else { return "" }
        if oneBasedIndex <= 8 {
            return "\(oneBasedIndex)"
        }
        if totalCount >= 9 && oneBasedIndex == totalCount {
            return "9"
        }
        return ""
    }

    @discardableResult
    func configure(
        snapshot: TabSnapshot,
        index oneBasedIndex: Int,
        totalCount: Int = 9,
        isInboxMode: Bool = false,
        isLastInGroup: Bool = false,
        hasVisibleSubagents: Bool = false,
        displayPreferences: ChromeDisplayPreferences
    ) -> Bool {
        let activeSubagentCount = snapshot.subagents.reduce(into: 0) { count, node in
            if node.isActive { count += 1 }
        }
        let hasWaitingSubagent = snapshot.subagents.contains(where: \.isWaitingInput)
        let badge = Self.shortcutBadge(
            oneBasedIndex: oneBasedIndex,
            totalCount: totalCount,
            showNumbers: displayPreferences.showTabShortcutNumbers,
            isInboxMode: isInboxMode
        )

        let signature = RenderSignature(
            themeID: theme.id,
            displayTitle: snapshot.displayTitle,
            customTitle: snapshot.customTitle,
            agentTitle: snapshot.agentTitle,
            projectName: snapshot.projectName,
            workingDirectory: snapshot.workingDirectory,
            agentKind: snapshot.agentKind,
            status: snapshot.status,
            latestNotification: snapshot.latestNotification,
            hasUnreadNotification: snapshot.hasUnreadNotification,
            isActive: snapshot.isActive,
            isSubagentTreeExpanded: snapshot.isSubagentTreeExpanded,
            subagentCount: snapshot.subagents.count,
            activeSubagentCount: activeSubagentCount,
            hasWaitingSubagent: hasWaitingSubagent,
            tag: snapshot.tag,
            groupID: snapshot.groupID,
            groupName: snapshot.groupName,
            groupColor: snapshot.groupColor,
            isLastInGroup: isLastInGroup,
            hasVisibleSubagents: hasVisibleSubagents,
            shortcutBadge: badge,
            isInboxMode: isInboxMode,
            statusIndicatorStyle: displayPreferences.statusIndicatorStyle,
            showTabShortcutNumbers: displayPreferences.showTabShortcutNumbers
        )
        guard signature != lastRenderSignature else { return false }
        lastRenderSignature = signature

        currentSnapshot = snapshot
        self.displayPreferences = displayPreferences
        isActive = snapshot.isActive
        self.isInboxMode = isInboxMode
        self.isLastInGroup = isLastInGroup
        self.hasVisibleSubagents = hasVisibleSubagents

        let agentSubtitle = Self.resolvedAgentSubtitle(for: snapshot)
        let nextShowsTwoLines = isInboxMode || (agentSubtitle != nil)
        let heightChanged = (showsTwoLines != nextShowsTwoLines)
        showsTwoLines = nextShowsTwoLines

        indexField.stringValue = badge
        closeButton.setTabTitle(Self.primaryLineText(for: snapshot))

        let hasSubagents = !snapshot.subagents.isEmpty
        subagentToggle.isHidden = !hasSubagents || isEditingTitle
        titleTrailingToCloseSlotConstraint?.isActive = !hasSubagents
        titleTrailingToToggleConstraint?.isActive = hasSubagents
        if hasSubagents {
            subagentToggle.configure(
                expanded: snapshot.isSubagentTreeExpanded,
                activeCount: activeSubagentCount,
                totalCount: snapshot.subagents.count,
                hasWaiting: hasWaitingSubagent
            )
        }

        let isGroupedLayout = !isInboxMode && snapshot.groupID != nil && snapshot.groupColor != nil
        let hasExplicitTag = snapshot.tag != nil

        if isGroupedLayout {
            pillLeadingConstraint?.constant = 7
            pillTopConstraint?.constant = 0.5
            pillBottomConstraint?.constant = -0.5
            groupRailBottomConstraint?.constant = (isLastInGroup && !hasVisibleSubagents) ? -3 : 0
            tagStripeLeadingConstraint?.constant = 9
            dotLeadingConstraint?.constant = hasExplicitTag ? 17 : 16
            titleLeadingConstraint?.constant = 7
        } else {
            pillLeadingConstraint?.constant = 0
            pillTopConstraint?.constant = 0
            pillBottomConstraint?.constant = 0
            groupRailBottomConstraint?.constant = 0
            tagStripeLeadingConstraint?.constant = 2
            dotLeadingConstraint?.constant = 10
            titleLeadingConstraint?.constant = 8
        }

        tagStripeHeightConstraint?.constant = showsTwoLines ? 28 : 16
        indicatorHeightConstraint?.constant = showsTwoLines ? 24 : 14
        heightConstraint?.constant = showsTwoLines ? 44 : 28
        titleCenterYConstraint?.isActive = !showsTwoLines
        titleTopConstraint?.isActive = showsTwoLines
        subtitleField.isHidden = !showsTwoLines || isEditingTitle
        if isInboxMode {
            subtitleField.stringValue = Self.inboxSubtitle(for: snapshot)
        } else if let agentSubtitle {
            subtitleField.stringValue = agentSubtitle
        } else {
            subtitleField.stringValue = ""
        }

        toolTip = Self.tooltipText(for: snapshot)
        setAccessibilityLabel(Self.accessibilityDescription(for: snapshot))
        performAppearanceUpdate()
        return heightChanged
    }

    private var canCloseTab: Bool {
        onCloseTab != nil
    }

    private var shouldShowCloseButton: Bool {
        canCloseTab && !isEditingTitle && (isHovered || closeButton.isTrackingPress)
    }

    override func updateAppearance() {
        let indicatorStyle = displayPreferences.statusIndicatorStyle

        let showClose = shouldShowCloseButton
        if showClose {
            closeButton.setActiveRow(isActive)
        }
        closeButton.isHidden = !showClose
        indexField.isHidden = isEditingTitle || showClose

        if isActive {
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
            indexField.textColor = theme.tabActiveForeground.withAlpha(0.45).nsColor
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
            indexField.textColor = theme.tertiary.withAlpha(0.75).nsColor
        }

        let focusAccent = currentSnapshot?.effectiveLeadingColor?.color(isDark: theme.isDark) ?? theme.accent
        renameField.textColor = theme.foreground.nsColor
        renameContainerView.layer?.backgroundColor = (theme.isDark
            ? MewtyColor.black.withAlpha(0.32)
            : MewtyColor.white.withAlpha(0.92)).cgColor
        renameContainerView.layer?.borderColor = focusAccent.withAlpha(0.85).cgColor

        guard let snapshot = currentSnapshot else {
            groupRailView.isHidden = true
            tagStripeView.isHidden = true
            indicatorBar.isHidden = !(isActive && (theme.tabIndicator == .bar || indicatorStyle == .accentBar))
            indicatorBar.layer?.backgroundColor = theme.tabIndicatorColor.cgColor
            return
        }

        dotView.configure(
            status: snapshot.status,
            theme: theme,
            indicatorStyle: indicatorStyle,
            hasUnreadNotification: snapshot.hasUnreadNotification,
            isActiveTab: isActive,
            agentKind: snapshot.agentKind
        )

        // Adobe Illustrator-style leading vertical stripes:
        // - Outer continuous layer rail (`groupRailView`) in dedicated left gutter for grouped tabs.
        // - Leading vertical tag bar (`tagStripeView`) at the start of the tab when tagged
        //   (or inheriting the group's layer color in flat Inbox mode).
        let isGroupedLayout = !isInboxMode && snapshot.groupID != nil && snapshot.groupColor != nil
        if isGroupedLayout, let groupColor = snapshot.groupColor {
            groupRailView.isHidden = false
            let railAlpha: Double
            if snapshot.tag != nil {
                railAlpha = isActive ? 0.82 : 0.65
            } else {
                railAlpha = isActive ? 0.96 : 0.78
            }
            groupRailView.layer?.backgroundColor = groupColor.color(isDark: theme.isDark)
                .withAlpha(railAlpha)
                .cgColor
            if isLastInGroup && !hasVisibleSubagents {
                groupRailView.layer?.cornerRadius = 1.5
                // Non-flipped AppKit coordinates: MinY is bottom edge.
                groupRailView.layer?.maskedCorners = [.layerMinXMinYCorner, .layerMaxXMinYCorner]
            } else {
                groupRailView.layer?.cornerRadius = 0
                groupRailView.layer?.maskedCorners = []
            }
        } else {
            groupRailView.isHidden = true
        }

        let stripeColor: TabTagColor? = isInboxMode
            ? snapshot.effectiveLeadingColor
            : snapshot.tag?.color
        if let stripeColor {
            tagStripeView.isHidden = false
            tagStripeView.layer?.backgroundColor = stripeColor.color(isDark: theme.isDark).cgColor
        } else {
            tagStripeView.isHidden = true
        }

        let hasLeadingLayerOrTagStripe = !groupRailView.isHidden || !tagStripeView.isHidden

        let hasUnreadIdle = !isActive && snapshot.status == .idle && snapshot.hasUnreadNotification
        let dotColor: NSColor = theme.statusColor(for: snapshot.status, agentKind: snapshot.agentKind)

        // Accent Bar mode surfaces running/waiting/unread status across both active and background tabs,
        // unless an explicit leading tag or layer color stripe already occupies the leading edge.
        let barColor: CGColor
        let showBar: Bool
        if hasLeadingLayerOrTagStripe {
            showBar = false
            barColor = theme.tabIndicatorColor.cgColor
        } else {
            switch indicatorStyle {
            case .accentBar:
                if snapshot.status == .waitingInput || snapshot.status == .running || hasUnreadIdle {
                    showBar = true
                    barColor = dotColor.cgColor
                } else if isActive {
                    showBar = true
                    barColor = theme.tabIndicatorColor.cgColor
                } else {
                    showBar = false
                    barColor = theme.tabIndicatorColor.cgColor
                }
            case .glowDot, .minimalDot:
                showBar = isActive && theme.tabIndicator == .bar
                barColor = theme.tabIndicatorColor.cgColor
            }
        }
        indicatorBar.isHidden = !showBar
        indicatorBar.layer?.backgroundColor = barColor

        if isInboxMode {
            if snapshot.isWaitingForIntervention {
                subtitleField.textColor = theme.danger.withAlpha(0.94).nsColor
            } else if snapshot.isRunningOrActive {
                subtitleField.textColor = theme.warning.withAlpha(0.92).nsColor
            } else if snapshot.isCompletedAgent {
                subtitleField.textColor = theme.success.withAlpha(theme.isDark ? 0.88 : 0.90).nsColor
            } else if isActive {
                subtitleField.textColor = theme.tabActiveForeground.withAlpha(0.68).nsColor
            } else {
                subtitleField.textColor = theme.secondary.withAlpha(0.80).nsColor
            }
        } else if isActive {
            subtitleField.textColor = theme.tabActiveForeground.withAlpha(0.68).nsColor
        } else {
            subtitleField.textColor = theme.secondary.withAlpha(0.82).nsColor
        }

        titleField.attributedStringValue = Self.attributedLabel(
            for: snapshot,
            isActive: isActive,
            theme: theme
        )
    }

    // MARK: - Inline Rename

    func beginInlineRename() {
        guard !isEditingTitle, let snapshot = currentSnapshot else { return }
        isEditingTitle = true
        setPressedState(false)
        closeButton.setPressedState(false)
        subagentToggle.setPressedState(false)
        initialRenameText = Self.primaryLineText(for: snapshot)
        renameField.stringValue = initialRenameText

        titleField.isHidden = true
        subtitleField.isHidden = true
        subagentToggle.isHidden = true
        closeButton.isHidden = true
        indexField.isHidden = true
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
        if let snapshot = currentSnapshot {
            subtitleField.isHidden = !showsTwoLines
            subagentToggle.isHidden = snapshot.subagents.isEmpty
        }

        if resignFirstResponder,
           let window,
           window.firstResponder === renameField.currentEditor() || window.firstResponder === renameField
        {
            window.makeFirstResponder(nil)
        }

        if commit {
            let trimmed = rawText.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty {
                onRenameTab?(tabID, nil)
            } else if trimmed == initialRenameText && currentSnapshot?.customTitle == nil {
                // Keep dynamic auto-titling untouched when user confirmed unchanged auto title.
            } else if trimmed != currentSnapshot?.customTitle {
                onRenameTab?(tabID, trimmed)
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
        if newSuperview == nil {
            closeButton.setPressedState(false)
            subagentToggle.setPressedState(false)
            if isEditingTitle {
                finishInlineRename(commit: false, restoreTerminalFocus: false)
            }
        }
        super.viewWillMove(toSuperview: newSuperview)
    }

    override func isAccessibilityElement() -> Bool {
        !isEditingTitle && super.isAccessibilityElement()
    }

    override func syncHoverStateFromCursor() {
        super.syncHoverStateFromCursor()
        if !closeButton.isHidden {
            closeButton.syncHoverStateFromCursor()
        }
        if !subagentToggle.isHidden {
            subagentToggle.syncHoverStateFromCursor()
        }
    }

    override func refreshHoverStateFromCursor(rebuildTrackingArea: Bool = false) {
        let wasCloseHidden = closeButton.isHidden
        super.refreshHoverStateFromCursor(rebuildTrackingArea: rebuildTrackingArea)
        if !closeButton.isHidden, !wasCloseHidden {
            closeButton.refreshHoverStateFromCursor(rebuildTrackingArea: rebuildTrackingArea)
        }
        if !subagentToggle.isHidden {
            subagentToggle.refreshHoverStateFromCursor(rebuildTrackingArea: rebuildTrackingArea)
        }
    }

    // MARK: - Mouse Interactions (Left Click, Ctrl+Click, Middle Click via HoverTrackingView, Right Click Menu)

    override func hitTest(_ point: NSPoint) -> NSView? {
        guard let hit = super.hitTest(point) else { return nil }
        if isEditingTitle, hit.isDescendant(of: renameField) {
            if let currentEvent = NSApp?.currentEvent,
               currentEvent.type == .otherMouseDown,
               currentEvent.buttonNumber == 2
            {
                return self
            }
            return hit
        }
        if !isEditingTitle, !closeButton.isHidden, hit.isDescendant(of: closeButton) {
            return closeButton
        }
        if !subagentToggle.isHidden, hit.isDescendant(of: subagentToggle) {
            return subagentToggle
        }
        return self
    }

    override func mouseDown(with event: NSEvent) {
        if event.modifierFlags.contains(.control) {
            rightMouseDown(with: event)
            return
        }
        // Clicking the row outside the rename box commits editing without switching tabs.
        if isEditingTitle {
            finishInlineRename(commit: true, restoreTerminalFocus: true)
            return
        }
        closeButton.setPressedState(false)
        subagentToggle.setPressedState(false)
        super.mouseDown(with: event)
    }

    override func otherMouseDown(with event: NSEvent) {
        if event.buttonNumber == 2,
           closeButton.isTrackingPress || subagentToggle.isTrackingPress
        {
            return
        }
        super.otherMouseDown(with: event)
    }

    // MARK: - Context Menu

    func makeContextMenu() -> NSMenu {
        let menu = NSMenu()
        guard let snapshot = currentSnapshot else { return menu }

        // 1. Rename
        let renameItem = NSMenuItem(
            title: "Rename…",
            action: #selector(handleRenameMenu),
            keyEquivalent: ""
        )
        renameItem.target = self
        menu.addItem(renameItem)

        if snapshot.customTitle != nil {
            let resetNameItem = NSMenuItem(
                title: "Reset Name",
                action: #selector(handleResetNameMenu),
                keyEquivalent: ""
            )
            resetNameItem.target = self
            menu.addItem(resetNameItem)
        }

        menu.addItem(.separator())

        // 2. Tag (leading vertical color stripe)
        let tagItem = NSMenuItem(title: "Tag", action: nil, keyEquivalent: "")
        let tagMenu = NSMenu(title: "Tag")
        for color in TabTagColor.allCases {
            let item = NSMenuItem(
                title: color.displayName,
                action: #selector(handleSetTagMenu(_:)),
                keyEquivalent: ""
            )
            item.target = self
            item.representedObject = color.rawValue
            item.image = TabTagSwatchRenderer.verticalBarImage(color: color.color(isDark: theme.isDark))
            item.state = (snapshot.tag?.color == color) ? .on : .off
            tagMenu.addItem(item)
        }
        tagMenu.addItem(.separator())
        let clearTagItem = NSMenuItem(
            title: "Clear Tag",
            action: #selector(handleClearTagMenu),
            keyEquivalent: ""
        )
        clearTagItem.target = self
        clearTagItem.isEnabled = (snapshot.tag != nil)
        tagMenu.addItem(clearTagItem)
        tagItem.submenu = tagMenu
        menu.addItem(tagItem)

        // 3. Group (Adobe Illustrator vector layer groups)
        let groupItem = NSMenuItem(title: "Group", action: nil, keyEquivalent: "")
        let groupMenu = NSMenu(title: "Group")
        let availableGroups = availableGroupsProvider?() ?? []

        if !availableGroups.isEmpty {
            for group in availableGroups {
                let item = NSMenuItem(
                    title: group.name,
                    action: #selector(handleAssignToGroupMenu(_:)),
                    keyEquivalent: ""
                )
                item.target = self
                item.representedObject = group.id
                item.image = TabTagSwatchRenderer.verticalBarImage(color: group.color.color(isDark: theme.isDark))
                item.state = (snapshot.groupID == group.id) ? .on : .off
                groupMenu.addItem(item)
            }
            groupMenu.addItem(.separator())
        }

        let newGroupItem = NSMenuItem(
            title: "New Group…",
            action: #selector(handleNewGroupMenu),
            keyEquivalent: ""
        )
        newGroupItem.target = self
        groupMenu.addItem(newGroupItem)

        if let currentGroupID = snapshot.groupID {
            let removeItem = NSMenuItem(
                title: "Remove from Group",
                action: #selector(handleRemoveFromGroupMenu),
                keyEquivalent: ""
            )
            removeItem.target = self
            groupMenu.addItem(removeItem)

            groupMenu.addItem(.separator())

            let renameGroupItem = NSMenuItem(
                title: "Rename Group…",
                action: #selector(handleRenameGroupMenu(_:)),
                keyEquivalent: ""
            )
            renameGroupItem.target = self
            renameGroupItem.representedObject = currentGroupID
            groupMenu.addItem(renameGroupItem)

            let groupColorItem = NSMenuItem(title: "Group Color", action: nil, keyEquivalent: "")
            let groupColorMenu = NSMenu(title: "Group Color")
            for color in TabTagColor.allCases {
                let item = NSMenuItem(
                    title: color.displayName,
                    action: #selector(handleSetGroupColorMenu(_:)),
                    keyEquivalent: ""
                )
                item.target = self
                item.representedObject = [currentGroupID.uuidString, color.rawValue]
                item.image = TabTagSwatchRenderer.verticalBarImage(color: color.color(isDark: theme.isDark))
                item.state = (snapshot.groupColor == color) ? .on : .off
                groupColorMenu.addItem(item)
            }
            groupColorItem.submenu = groupColorMenu
            groupMenu.addItem(groupColorItem)

            let groupDisplayName = snapshot.groupName ?? "Group"
            let ungroupItem = NSMenuItem(
                title: "Ungroup \"\(groupDisplayName)\"",
                action: #selector(handleUngroupMenu(_:)),
                keyEquivalent: ""
            )
            ungroupItem.target = self
            ungroupItem.representedObject = currentGroupID
            groupMenu.addItem(ungroupItem)
        }

        groupItem.submenu = groupMenu
        menu.addItem(groupItem)

        menu.addItem(.separator())

        // 4. Copy Working Folder Path
        let copyPathItem = NSMenuItem(
            title: "Copy Working Folder Path",
            action: #selector(handleCopyWorkingDirectoryMenu),
            keyEquivalent: ""
        )
        copyPathItem.target = self
        menu.addItem(copyPathItem)

        // 5. Preserve Subagents toggle when present
        if !snapshot.subagents.isEmpty {
            menu.addItem(.separator())
            let title = snapshot.isSubagentTreeExpanded
                ? "Collapse Subagents (⌘⇧E)"
                : "Expand Subagents (⌘⇧E)"
            let toggleItem = NSMenuItem(
                title: title,
                action: #selector(handleToggleSubagentsMenu),
                keyEquivalent: ""
            )
            toggleItem.target = self
            menu.addItem(toggleItem)
        }

        // 6. Close Tab (inherits close confirmation)
        menu.addItem(.separator())
        let closeItem = NSMenuItem(
            title: "Close Tab",
            action: #selector(handleCloseTabMenu),
            keyEquivalent: ""
        )
        closeItem.target = self
        menu.addItem(closeItem)

        return menu
    }

    override func rightMouseDown(with event: NSEvent) {
        setPressedState(false)
        closeButton.setPressedState(false)
        subagentToggle.setPressedState(false)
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

    @objc private func handleResetNameMenu() {
        onRenameTab?(tabID, nil)
    }

    @objc private func handleSetTagMenu(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String,
              let color = TabTagColor(rawValue: raw)
        else { return }
        onSetTag?(tabID, TabTag(color: color))
    }

    @objc private func handleClearTagMenu() {
        onSetTag?(tabID, nil)
    }

    @objc private func handleAssignToGroupMenu(_ sender: NSMenuItem) {
        guard let groupID = sender.representedObject as? UUID else { return }
        onAssignToGroup?(tabID, groupID)
    }

    @objc private func handleNewGroupMenu() {
        onRequestNewGroup?(tabID)
    }

    @objc private func handleRemoveFromGroupMenu() {
        onRemoveFromGroup?(tabID)
    }

    @objc private func handleRenameGroupMenu(_ sender: NSMenuItem) {
        guard let groupID = sender.representedObject as? UUID else { return }
        onRequestRenameGroup?(groupID)
    }

    @objc private func handleSetGroupColorMenu(_ sender: NSMenuItem) {
        guard let pair = sender.representedObject as? [String],
              pair.count == 2,
              let groupID = UUID(uuidString: pair[0]),
              let color = TabTagColor(rawValue: pair[1])
        else { return }
        onSetGroupColor?(groupID, color)
    }

    @objc private func handleUngroupMenu(_ sender: NSMenuItem) {
        guard let groupID = sender.representedObject as? UUID else { return }
        onUngroup?(groupID)
    }

    @objc private func handleCopyWorkingDirectoryMenu() {
        if let onCopyWorkingDirectory {
            onCopyWorkingDirectory(tabID)
        } else if let path = currentSnapshot?.workingDirectory, !path.isEmpty {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(path, forType: .string)
        }
    }

    @objc private func handleToggleSubagentsMenu() {
        onToggleSubagents?(tabID)
    }

    @objc private func handleCloseTabMenu() {
        onCloseTab?(tabID)
    }

    // MARK: - Formatting Helpers

    private static func primaryLineText(for snapshot: TabSnapshot) -> String {
        if let customTitle = snapshot.customTitle, !customTitle.isEmpty {
            return customTitle
        }
        if snapshot.agentKind != .shell {
            return "\(snapshot.projectName) · \(snapshot.agentKind.displayName)"
        }
        return snapshot.displayTitle
    }

    private static func resolvedAgentSubtitle(for snapshot: TabSnapshot) -> String? {
        guard snapshot.agentKind != .shell,
              let raw = snapshot.agentTitle?.trimmingCharacters(in: .whitespacesAndNewlines),
              !raw.isEmpty
        else { return nil }

        if let customTitle = snapshot.customTitle, !customTitle.isEmpty {
            if raw.caseInsensitiveCompare(customTitle) == .orderedSame {
                return nil
            }
            return raw
        }

        let defaultLine = "\(snapshot.projectName) · \(snapshot.agentKind.displayName)"
        if raw.caseInsensitiveCompare(snapshot.projectName) == .orderedSame
            || raw.caseInsensitiveCompare(defaultLine) == .orderedSame
        {
            return nil
        }
        return raw
    }

    private static func inboxSubtitle(for snapshot: TabSnapshot) -> String {
        let agentSubtitle = resolvedAgentSubtitle(for: snapshot)
        if let msg = snapshot.latestNotification, !msg.isEmpty {
            return msg
        }
        if snapshot.status == .waitingInput {
            if let agentSubtitle {
                return "Waiting for input · \(agentSubtitle)"
            }
            return "Waiting for input"
        }
        if snapshot.subagents.contains(where: \.isWaitingInput) {
            if let agentSubtitle {
                return "Subagent waiting · \(agentSubtitle)"
            }
            return "Subagent waiting for input"
        }
        if snapshot.status == .running {
            if let agentSubtitle {
                return "Running · \(agentSubtitle)"
            }
            return snapshot.agentKind == .shell ? "Running" : "Running · \(snapshot.agentKind.displayName)"
        }
        if snapshot.subagents.contains(where: \.isActive) {
            if let agentSubtitle {
                return "Subagent running · \(agentSubtitle)"
            }
            return "Subagent running"
        }
        if snapshot.agentKind != .shell {
            if let agentSubtitle {
                return "Done · \(agentSubtitle)"
            }
            return "Done"
        }
        return PathUtils.abbreviateHome(snapshot.workingDirectory)
    }

    private static func attributedLabel(
        for snapshot: TabSnapshot,
        isActive: Bool,
        theme: MewtyTheme
    ) -> NSAttributedString {
        let primaryFont = UITypography.compactRowTitle(
            weight: isActive ? theme.activeTabNSFontWeight : .regular
        )
        let primaryColor: NSColor
        if isActive {
            primaryColor = theme.tabActiveForeground.nsColor
        } else if snapshot.status == .waitingInput || snapshot.hasUnreadNotification {
            primaryColor = theme.foreground.withAlpha(0.92).nsColor
        } else {
            primaryColor = theme.tabForeground.nsColor
        }

        let paragraph = NSMutableParagraphStyle()
        paragraph.lineBreakMode = .byTruncatingTail

        if let customTitle = snapshot.customTitle, !customTitle.isEmpty {
            return NSAttributedString(
                string: customTitle,
                attributes: [
                    .font: primaryFont,
                    .foregroundColor: primaryColor,
                    .paragraphStyle: paragraph,
                ]
            )
        }

        if snapshot.agentKind != .shell {
            let result = NSMutableAttributedString(
                string: snapshot.projectName,
                attributes: [
                    .font: primaryFont,
                    .foregroundColor: primaryColor,
                    .paragraphStyle: paragraph,
                ]
            )
            let suffixColor = isActive
                ? theme.tabActiveForeground.withAlpha(0.58).nsColor
                : theme.tertiary.nsColor
            result.append(
                NSAttributedString(
                    string: " · \(snapshot.agentKind.displayName)",
                    attributes: [
                        .font: UITypography.compactRowSubtitle,
                        .foregroundColor: suffixColor,
                        .paragraphStyle: paragraph,
                    ]
                )
            )
            return result
        }

        return NSAttributedString(
            string: snapshot.displayTitle,
            attributes: [
                .font: primaryFont,
                .foregroundColor: primaryColor,
                .paragraphStyle: paragraph,
            ]
        )
    }

    private static func statusLabel(for status: AgentStatus) -> String {
        switch status {
        case .idle: "idle"
        case .running: "running"
        case .waitingInput: "waiting for input"
        }
    }

    private static func accessibilityDescription(for snapshot: TabSnapshot) -> String {
        var parts = [primaryLineText(for: snapshot)]
        if let agentSubtitle = resolvedAgentSubtitle(for: snapshot) {
            parts.append(agentSubtitle)
        }
        parts.append(statusLabel(for: snapshot.status))
        if let tag = snapshot.tag {
            parts.append("tag \(tag.displayName)")
        }
        if let groupName = snapshot.groupName {
            parts.append("group \(groupName)")
        }
        if snapshot.isActive {
            parts.append("selected")
        }
        return parts.joined(separator: ", ")
    }

    private static func tooltipText(for snapshot: TabSnapshot) -> String {
        let statusText = statusLabel(for: snapshot.status)
        var base: String
        if snapshot.agentKind == .shell {
            base = snapshot.displayTitle == snapshot.projectName
                ? snapshot.workingDirectory
                : "\(snapshot.displayTitle) — \(snapshot.workingDirectory)"
        } else {
            let primary = primaryLineText(for: snapshot)
            if let agentSubtitle = resolvedAgentSubtitle(for: snapshot) {
                base = "\(primary)\n\(agentSubtitle) (\(statusText)) — \(snapshot.workingDirectory)"
            } else {
                base = "\(primary) (\(statusText)) — \(snapshot.workingDirectory)"
            }
        }
        var meta: [String] = []
        if let groupName = snapshot.groupName {
            meta.append("Group: \(groupName)")
        }
        if let tag = snapshot.tag {
            meta.append("Tag: \(tag.displayName)")
        }
        if !meta.isEmpty {
            base += "\n" + meta.joined(separator: " · ")
        }
        return base
    }
}
