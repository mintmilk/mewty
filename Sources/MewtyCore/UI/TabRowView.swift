import AppKit
import Foundation
import QuartzCore

/// Pure formatting & presentation helpers extracted from `TabRowView`.
enum TabRowFormatter {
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

    /// Centralized group project-name deduplication rule:
    /// When a tab belongs to a group (outside Inbox mode), has no custom title, and the group's
    /// name matches `projectName` case-insensitively, omit the redundant project name on Line 1.
    static func deduplicatedGroupTitle(
        for snapshot: TabSnapshot,
        isInboxMode: Bool
    ) -> String? {
        guard !isInboxMode,
              snapshot.customTitle?.isEmpty != false,
              let groupName = snapshot.group?.name,
              groupName.caseInsensitiveCompare(snapshot.projectName) == .orderedSame
        else { return nil }

        if snapshot.agentKind != .shell {
            return snapshot.agentKind.displayName
        }
        if snapshot.displayTitle.caseInsensitiveCompare(snapshot.projectName) == .orderedSame {
            return AgentKind.shell.displayName
        }
        return nil
    }

    static func primaryLineText(for snapshot: TabSnapshot) -> String {
        if let customTitle = snapshot.customTitle, !customTitle.isEmpty {
            return customTitle
        }
        if snapshot.agentKind != .shell {
            return "\(snapshot.projectName) · \(snapshot.agentKind.displayName)"
        }
        return snapshot.displayTitle
    }

    static func resolvedAgentSubtitle(for snapshot: TabSnapshot, isInboxMode: Bool = false) -> String? {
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
        if let deduplicated = deduplicatedGroupTitle(for: snapshot, isInboxMode: isInboxMode),
           raw.caseInsensitiveCompare(deduplicated) == .orderedSame
        {
            return nil
        }
        return raw
    }

    static func inboxSubtitle(for snapshot: TabSnapshot) -> String {
        let agentSubtitle = resolvedAgentSubtitle(for: snapshot, isInboxMode: true)
        if let msg = snapshot.latestNotification, !msg.isEmpty {
            return msg
        }
        if snapshot.status == .waitingInput {
            return agentSubtitle.map { "Waiting for input · \($0)" } ?? "Waiting for input"
        }
        if snapshot.subagents.contains(where: \.isWaitingInput) {
            return agentSubtitle.map { "Subagent waiting · \($0)" } ?? "Subagent waiting for input"
        }
        if snapshot.subagents.contains(where: \.hasUnseenError) {
            return agentSubtitle.map { "Subagent error · \($0)" } ?? "Subagent reported an error"
        }
        if snapshot.status == .running {
            if let agentSubtitle {
                return "Running · \(agentSubtitle)"
            }
            return snapshot.agentKind == .shell ? "Running" : "Running · \(snapshot.agentKind.displayName)"
        }
        if snapshot.subagents.contains(where: \.isActive) {
            return agentSubtitle.map { "Subagent running · \($0)" } ?? "Subagent running"
        }
        if snapshot.agentKind != .shell {
            return agentSubtitle.map { "Done · \($0)" } ?? "Done"
        }
        return PathUtils.abbreviateHome(snapshot.workingDirectory)
    }

    @MainActor
    static func attributedLabel(
        for snapshot: TabSnapshot,
        isActive: Bool,
        isInboxMode: Bool = false,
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

        if let deduplicated = deduplicatedGroupTitle(for: snapshot, isInboxMode: isInboxMode) {
            return NSAttributedString(
                string: deduplicated,
                attributes: [
                    .font: primaryFont,
                    .foregroundColor: primaryColor,
                    .paragraphStyle: paragraph,
                ]
            )
        }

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

    static func statusLabel(for status: AgentStatus) -> String {
        switch status {
        case .idle: "idle"
        case .running: "running"
        case .waitingInput: "waiting for input"
        }
    }

    static func accessibilityDescription(for snapshot: TabSnapshot) -> String {
        var parts = [primaryLineText(for: snapshot)]
        if let agentSubtitle = resolvedAgentSubtitle(for: snapshot) {
            parts.append(agentSubtitle)
        }
        parts.append(statusLabel(for: snapshot.status))
        if snapshot.isActive {
            parts.append("selected")
        }
        return parts.joined(separator: ", ")
    }

    static func tooltipText(for snapshot: TabSnapshot) -> String {
        let statusText = statusLabel(for: snapshot.status)
        if snapshot.agentKind == .shell {
            return snapshot.displayTitle == snapshot.projectName
                ? snapshot.workingDirectory
                : "\(snapshot.displayTitle) — \(snapshot.workingDirectory)"
        }
        let primary = primaryLineText(for: snapshot)
        if let agentSubtitle = resolvedAgentSubtitle(for: snapshot) {
            return "\(primary)\n\(agentSubtitle) (\(statusText)) — \(snapshot.workingDirectory)"
        }
        return "\(primary) (\(statusText)) — \(snapshot.workingDirectory)"
    }
}

/// Shared base for child hover buttons inside `TabRowView` (`SubagentDisclosureButton`, `TabCloseButton`).
@MainActor
private class TabRowAccessoryButton: HoverTrackingView {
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

/// Whisper-quiet disclosure pill inside `TabRowView` shown only when a tab has displayable subagents.
@MainActor
private final class SubagentDisclosureButton: TabRowAccessoryButton {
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
    private var lastSymbolName: String?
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

        self.activeCount = activeCount
        self.totalCount = totalCount
        self.hasWaiting = hasWaiting

        let symbol = expanded ? "chevron.down" : "chevron.right"
        if symbol != lastSymbolName {
            lastSymbolName = symbol
            let actionLabel = expanded ? "Collapse subagents" : "Expand subagents"
            let cfg = NSImage.SymbolConfiguration(pointSize: 8, weight: .semibold)
            chevronView.image = NSImage(systemSymbolName: symbol, accessibilityDescription: actionLabel)?
                .withSymbolConfiguration(cfg)
        }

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
}

/// Whisper-quiet hover-revealed close button (`×`) occupying `TabRowView`'s trailing badge slot.
@MainActor
private final class TabCloseButton: TabRowAccessoryButton {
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

    override func isAccessibilityElement() -> Bool {
        !isHidden && super.isAccessibilityElement()
    }

    override func accessibilityPerformPress() -> Bool {
        guard !isHidden else { return false }
        return super.accessibilityPerformPress()
    }
}

/// Minimalist conversation tab row rendered inside `TabRailView`:
/// - 3-state status dot + Line 1 project/custom title (inline-renameable) + optional Line 2 agent title
///   + optional subagent disclosure + trailing 1–9 shortcut badge swapping in-place to hover `×`.
/// - Middle-click and hover `×` close the tab; right-click opens a focused context menu.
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
        let group: TabGroup?
        let isActive: Bool
        let effectiveSubagentExpanded: Bool
        let displayableSubagentCount: Int
        let activeSubagentCount: Int
        let hasWaitingSubagent: Bool
        let shortcutBadge: String
        let isInboxMode: Bool
        let statusIndicatorStyle: TabStatusIndicatorStyle
        let showTabShortcutNumbers: Bool
    }

    let tabID: UUID
    private let onRailAction: (TabRailAction) -> Void
    private let allowsClose: Bool

    private var theme: MewtyTheme
    private var displayPreferences: ChromeDisplayPreferences

    private let pillBackgroundView = NSView()
    private let indicatorBar = NSView()
    private let dotView = StatusDotView(diameter: 6)
    private let titleField = NSTextField(labelWithString: "")
    private let renameContainerView = NSView()
    private let renameField = NSTextField()
    private let subtitleField = NSTextField(labelWithString: "")
    private let indexField = NSTextField(labelWithString: "")
    private let subagentToggle: SubagentDisclosureButton
    private let closeButton: TabCloseButton

    private var heightConstraint: NSLayoutConstraint?
    private var titleCenterYConstraint: NSLayoutConstraint?
    private var titleTopConstraint: NSLayoutConstraint?
    private var indicatorWidthConstraint: NSLayoutConstraint?
    private var indicatorHeightConstraint: NSLayoutConstraint?
    private var titleTrailingToCloseSlotConstraint: NSLayoutConstraint?
    private var titleTrailingToToggleConstraint: NSLayoutConstraint?

    private var currentSnapshot: TabSnapshot?
    private var availableGroups: [TabGroup] = []
    private var lastRenderSignature: RenderSignature?
    private var isInboxMode = false
    private var showsTwoLines = false
    private var isActive = false
    private var hasDisplayableSubagents = false
    private var effectiveSubagentExpanded = false
    private var isEditingTitle = false
    private var initialRenameText = ""
    private var deferredHeightTwoLines: Bool?

    // Clean internal accessors for deterministic UI tests.
    var contextMenuPresenterForTesting: ((NSMenu) -> Void)?
    var pillBackgroundViewForTesting: NSView { pillBackgroundView }
    var indicatorBarView: NSView { indicatorBar }
    var statusDotView: StatusDotView { dotView }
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
        allowsClose: Bool = true,
        onRailAction: @escaping (TabRailAction) -> Void
    ) {
        self.tabID = tabID
        self.theme = theme
        self.displayPreferences = displayPreferences
        self.allowsClose = allowsClose
        self.onRailAction = onRailAction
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
            self.onRailAction(.selectTab(self.tabID))
        }
        if allowsClose {
            onMiddleAction = { [weak self] in
                guard let self else { return }
                if self.isEditingTitle {
                    self.finishInlineRename(commit: false, restoreTerminalFocus: false)
                } else {
                    self.window?.commitActiveTextEditor()
                }
                self.onRailAction(.closeTab(self.tabID))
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
            self.onRailAction(.toggleSubagentTree(self.tabID))
        }

        closeButton.isHidden = true
        closeButton.onClose = { [weak self] in
            guard let self else { return }
            self.onRailAction(.closeTab(self.tabID))
        }
        closeButton.onPressTrackingEnded = { [weak self] in
            self?.performAppearanceUpdate()
        }

        addSubview(pillBackgroundView)
        addSubview(indicatorBar)
        addSubview(dotView)
        addSubview(titleField)
        addSubview(renameContainerView)
        addSubview(subtitleField)
        addSubview(indexField)
        addSubview(subagentToggle)
        addSubview(closeButton)

        let rowHeight = heightAnchor.constraint(equalToConstant: 28)
        let titleCenterY = titleField.centerYAnchor.constraint(equalTo: centerYAnchor)
        let titleTop = titleField.topAnchor.constraint(equalTo: topAnchor, constant: 6)
        titleTop.isActive = false
        let barWidth = indicatorBar.widthAnchor.constraint(equalToConstant: max(2, theme.tabIndicatorSize))
        let barHeight = indicatorBar.heightAnchor.constraint(equalToConstant: 14)
        let trailingToCloseSlot = titleField.trailingAnchor.constraint(lessThanOrEqualTo: closeButton.leadingAnchor, constant: -4)
        let trailingToToggle = titleField.trailingAnchor.constraint(lessThanOrEqualTo: subagentToggle.leadingAnchor, constant: -4)
        trailingToToggle.isActive = false

        heightConstraint = rowHeight
        titleCenterYConstraint = titleCenterY
        titleTopConstraint = titleTop
        indicatorWidthConstraint = barWidth
        indicatorHeightConstraint = barHeight
        titleTrailingToCloseSlotConstraint = trailingToCloseSlot
        titleTrailingToToggleConstraint = trailingToToggle

        NSLayoutConstraint.activate([
            rowHeight,

            pillBackgroundView.leadingAnchor.constraint(equalTo: leadingAnchor),
            pillBackgroundView.topAnchor.constraint(equalTo: topAnchor),
            pillBackgroundView.trailingAnchor.constraint(equalTo: trailingAnchor),
            pillBackgroundView.bottomAnchor.constraint(equalTo: bottomAnchor),

            indicatorBar.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 2),
            indicatorBar.centerYAnchor.constraint(equalTo: centerYAnchor),
            barHeight,
            barWidth,

            dotView.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 10),
            dotView.centerYAnchor.constraint(equalTo: titleField.centerYAnchor),

            titleField.leadingAnchor.constraint(equalTo: dotView.trailingAnchor, constant: 8),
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

    static func shortcutBadge(
        oneBasedIndex: Int,
        totalCount: Int,
        showNumbers: Bool,
        isInboxMode: Bool
    ) -> String {
        TabRowFormatter.shortcutBadge(
            oneBasedIndex: oneBasedIndex,
            totalCount: totalCount,
            showNumbers: showNumbers,
            isInboxMode: isInboxMode
        )
    }

    @discardableResult
    func configure(
        snapshot: TabSnapshot,
        index oneBasedIndex: Int,
        totalCount: Int = 9,
        isInboxMode: Bool = false,
        availableGroups: [TabGroup] = [],
        displayableSubagentCount: Int? = nil,
        effectiveSubagentExpanded: Bool? = nil,
        displayPreferences: ChromeDisplayPreferences
    ) -> Bool {
        self.availableGroups = availableGroups
        let displayableSubagents = snapshot.listedSubagents(inInbox: isInboxMode)
        let subagentCount = displayableSubagentCount ?? displayableSubagents.count
        let activeSubagentCount = displayableSubagents.reduce(into: 0) { count, node in
            if node.isActive { count += 1 }
        }
        let hasWaitingSubagent = displayableSubagents.contains(where: \.needsAttention)
        let resolvedExpanded = effectiveSubagentExpanded ?? (
            isInboxMode
                ? (snapshot.isSubagentTreeExpanded || hasWaitingSubagent)
                : snapshot.isSubagentTreeExpanded
        )

        let badge = TabRowFormatter.shortcutBadge(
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
            group: snapshot.group,
            isActive: snapshot.isActive,
            effectiveSubagentExpanded: resolvedExpanded,
            displayableSubagentCount: subagentCount,
            activeSubagentCount: activeSubagentCount,
            hasWaitingSubagent: hasWaitingSubagent,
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
        self.hasDisplayableSubagents = subagentCount > 0
        self.effectiveSubagentExpanded = resolvedExpanded

        let agentSubtitle = TabRowFormatter.resolvedAgentSubtitle(for: snapshot, isInboxMode: isInboxMode)
        let nextShowsTwoLines = isInboxMode || (agentSubtitle != nil)

        indexField.stringValue = badge
        closeButton.setTabTitle(TabRowFormatter.primaryLineText(for: snapshot))

        subagentToggle.isHidden = !hasDisplayableSubagents || isEditingTitle
        titleTrailingToCloseSlotConstraint?.isActive = !hasDisplayableSubagents
        titleTrailingToToggleConstraint?.isActive = hasDisplayableSubagents
        if hasDisplayableSubagents {
            subagentToggle.configure(
                expanded: resolvedExpanded,
                activeCount: activeSubagentCount,
                totalCount: subagentCount,
                hasWaiting: hasWaitingSubagent
            )
        }

        if isInboxMode {
            subtitleField.stringValue = TabRowFormatter.inboxSubtitle(for: snapshot)
        } else if let agentSubtitle {
            subtitleField.stringValue = agentSubtitle
        } else {
            subtitleField.stringValue = ""
        }

        var heightChanged = false
        if isEditingTitle {
            // Defer vertical layout shifts while the user is actively typing inside renameField.
            deferredHeightTwoLines = nextShowsTwoLines
        } else {
            deferredHeightTwoLines = nil
            heightChanged = applyRowHeightLayout(twoLines: nextShowsTwoLines)
        }

        toolTip = TabRowFormatter.tooltipText(for: snapshot)
        setAccessibilityLabel(TabRowFormatter.accessibilityDescription(for: snapshot))
        performAppearanceUpdate()
        return heightChanged
    }

    @discardableResult
    private func applyRowHeightLayout(twoLines: Bool) -> Bool {
        let changed = (showsTwoLines != twoLines)
        showsTwoLines = twoLines
        indicatorHeightConstraint?.constant = twoLines ? 24 : 14
        heightConstraint?.constant = twoLines ? 44 : 28
        titleCenterYConstraint?.isActive = !twoLines
        titleTopConstraint?.isActive = twoLines
        subtitleField.isHidden = !twoLines || isEditingTitle
        return changed
    }

    private var shouldShowCloseButton: Bool {
        allowsClose && !isEditingTitle && (isHovered || closeButton.isTrackingPress)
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

        renameField.textColor = theme.foreground.nsColor
        renameContainerView.layer?.backgroundColor = (theme.isDark
            ? MewtyColor.black.withAlpha(0.32)
            : MewtyColor.white.withAlpha(0.92)).cgColor
        renameContainerView.layer?.borderColor = theme.accent.withAlpha(0.85).cgColor

        guard let snapshot = currentSnapshot else {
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

        let hasUnreadIdle = !isActive && snapshot.status == .idle && snapshot.hasUnreadNotification
        let dotColor: NSColor = theme.statusColor(for: snapshot.status, agentKind: snapshot.agentKind)

        let barColor: CGColor
        let showBar: Bool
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

        titleField.attributedStringValue = TabRowFormatter.attributedLabel(
            for: snapshot,
            isActive: isActive,
            isInboxMode: isInboxMode,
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
        initialRenameText = TabRowFormatter.primaryLineText(for: snapshot)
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
        if let pendingTwoLines = deferredHeightTwoLines {
            deferredHeightTwoLines = nil
            applyRowHeightLayout(twoLines: pendingTwoLines)
        } else {
            subtitleField.isHidden = !showsTwoLines
        }
        subagentToggle.isHidden = !hasDisplayableSubagents

        if resignFirstResponder,
           let window,
           window.firstResponder === renameField.currentEditor() || window.firstResponder === renameField
        {
            window.makeFirstResponder(nil)
        }

        if commit {
            let trimmed = rawText.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty {
                onRailAction(.renameTab(id: tabID, title: nil))
            } else if trimmed == initialRenameText && currentSnapshot?.customTitle == nil {
                // Keep dynamic auto-titling untouched when user confirmed unchanged auto title.
            } else if trimmed != currentSnapshot?.customTitle {
                onRailAction(.renameTab(id: tabID, title: trimmed))
            }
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

    // MARK: - Mouse Interactions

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

        let groupItem = NSMenuItem(title: "Group", action: nil, keyEquivalent: "")
        let groupMenu = NSMenu(title: "Group")
        for group in availableGroups {
            let item = NSMenuItem(
                title: group.name,
                action: #selector(handleJoinGroupMenu(_:)),
                keyEquivalent: ""
            )
            item.target = self
            item.representedObject = group.id
            item.image = TabGroupColorDotRenderer.menuDotImage(color: group.color.color(for: theme))
            item.state = (snapshot.group?.id == group.id) ? .on : .off
            groupMenu.addItem(item)
        }
        if !availableGroups.isEmpty {
            groupMenu.addItem(.separator())
        }
        let newGroupItem = NSMenuItem(
            title: "New Group",
            action: #selector(handleNewGroupMenu),
            keyEquivalent: ""
        )
        newGroupItem.target = self
        groupMenu.addItem(newGroupItem)

        if snapshot.group != nil {
            let removeFromGroupItem = NSMenuItem(
                title: "Remove from Group",
                action: #selector(handleRemoveFromGroupMenu),
                keyEquivalent: ""
            )
            removeFromGroupItem.target = self
            groupMenu.addItem(removeFromGroupItem)
        }
        groupItem.submenu = groupMenu
        menu.addItem(groupItem)

        let copyPathItem = NSMenuItem(
            title: "Copy Working Folder Path",
            action: #selector(handleCopyWorkingDirectoryMenu),
            keyEquivalent: ""
        )
        copyPathItem.target = self
        menu.addItem(copyPathItem)

        if hasDisplayableSubagents {
            menu.addItem(.separator())
            let title = effectiveSubagentExpanded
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

        if allowsClose {
            menu.addItem(.separator())
            let closeItem = NSMenuItem(
                title: "Close Tab",
                action: #selector(handleCloseTabMenu),
                keyEquivalent: ""
            )
            closeItem.target = self
            menu.addItem(closeItem)
        }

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
        onRailAction(.renameTab(id: tabID, title: nil))
    }

    @objc private func handleCopyWorkingDirectoryMenu() {
        onRailAction(.copyWorkingDirectory(tabID))
    }

    @objc private func handleJoinGroupMenu(_ sender: NSMenuItem) {
        guard let groupID = sender.representedObject as? UUID else { return }
        onRailAction(.moveTabToGroup(tabID: tabID, groupID: groupID))
    }

    @objc private func handleNewGroupMenu() {
        onRailAction(.createGroup(tabID: tabID))
    }

    @objc private func handleRemoveFromGroupMenu() {
        onRailAction(.removeTabFromGroup(tabID))
    }

    @objc private func handleToggleSubagentsMenu() {
        onRailAction(.toggleSubagentTree(tabID))
    }

    @objc private func handleCloseTabMenu() {
        onRailAction(.closeTab(tabID))
    }
}
