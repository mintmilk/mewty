import AppKit
import Foundation
import QuartzCore

/// Pure formatting & presentation helpers extracted from `TabRowView`.
enum TabRowFormatter {
    /// The number of the shortcut that goes to the tab. Only the first nine tabs have one.
    static func shortcutBadge(oneBasedIndex: Int, showNumbers: Bool, isInboxMode: Bool) -> String {
        showNumbers && !isInboxMode && KeyCombination.tabSlots.contains(oneBasedIndex) ? "\(oneBasedIndex)" : ""
    }

    /// Centralized group project-name deduplication rule:
    /// When a coding-agent tab belongs to a group (outside Inbox mode), has no custom title, and the
    /// group's name matches `projectName` case-insensitively, omit the redundant project name on Line 1.
    /// Plain shell tabs always keep their directory name (or SSH host) rather than collapsing to "shell".
    static func deduplicatedGroupTitle(
        for snapshot: TabSnapshot,
        isInboxMode: Bool
    ) -> String? {
        guard !isInboxMode,
              snapshot.agentKind != .shell,
              snapshot.customTitle?.isEmpty != false,
              let groupName = snapshot.group?.name,
              groupName.caseInsensitiveCompare(snapshot.projectName) == .orderedSame
        else { return nil }

        return snapshot.agentKind.displayName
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
        if let attention = snapshot.attention {
            return attention.inboxDetail
        }
        if let agentSubtitle = resolvedAgentSubtitle(for: snapshot, isInboxMode: true) {
            return agentSubtitle
        }
        if snapshot.isSSHActive, let ssh = snapshot.sshConnection {
            return "SSH · \(ssh.displayTarget)"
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

    static func statusLabel(for snapshot: TabSnapshot, isInboxMode: Bool = false) -> String {
        let tone = isInboxMode
            ? StatusDotPresentation.forInboxTab(snapshot)
            : StatusDotPresentation.forTab(snapshot)
        return tone.accessibilityLabel
    }

    static func accessibilityDescription(for snapshot: TabSnapshot, isInboxMode: Bool = false) -> String {
        let primary = primaryLineText(for: snapshot)
        var parts = [primary]
        if snapshot.isSSHActive, let ssh = snapshot.sshConnection {
            parts.append(primary == ssh.host ? "SSH" : "SSH \(ssh.host)")
        }
        if isInboxMode, let attention = snapshot.attention {
            parts.append(attention.inboxDetail)
        } else if let agentSubtitle = resolvedAgentSubtitle(for: snapshot) {
            parts.append(agentSubtitle)
        }
        parts.append(statusLabel(for: snapshot, isInboxMode: isInboxMode))
        if snapshot.isActive {
            parts.append("selected")
        }
        return parts.joined(separator: ", ")
    }

    static func tooltipText(for snapshot: TabSnapshot) -> String {
        let statusText = statusLabel(for: snapshot)
        if snapshot.agentKind == .shell {
            if let ssh = snapshot.sshConnection {
                let target = "SSH: \(ssh.displayTarget)"
                if let custom = snapshot.customTitle, !custom.isEmpty {
                    return "\(custom)\n\(target) — \(snapshot.workingDirectory)"
                }
                return "\(target) — \(snapshot.workingDirectory)"
            }
            let dirName = PathUtils.directoryDisplayName(snapshot.workingDirectory)
            return snapshot.displayTitle == dirName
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
            ? "\(activeCount) active / \(totalCount) subagent\(totalCount == 1 ? "" : "s") · Click or \(Shortcut.toggleSubagentTree) to \(expanded ? "collapse" : "expand")"
            : "\(totalCount) completed subagent\(totalCount == 1 ? "" : "s") · Click or \(Shortcut.toggleSubagentTree) to \(expanded ? "collapse" : "expand")"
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

/// Whisper-quiet non-interactive count pill inside `TabRowView` shown only while the tab has
/// active background commands or scheduled tasks (e.g. Agy background scripts).
@MainActor
private final class BackgroundTaskBadgeView: NSView {
    private struct RenderSignature: Equatable {
        let count: Int
        let tooltip: String
    }

    private var theme: MewtyTheme
    private let iconView = NSImageView()
    private let countField = NSTextField(labelWithString: "")
    private var lastSignature: RenderSignature?

    init(theme: MewtyTheme) {
        self.theme = theme
        super.init(frame: .zero)
        wantsLayer = true
        layer?.cornerRadius = UIRadius.xs
        translatesAutoresizingMaskIntoConstraints = false
        setContentHuggingPriority(.required, for: .horizontal)
        setContentCompressionResistancePriority(.required, for: .horizontal)
        setAccessibilityIdentifier("tabRow.backgroundTaskBadge")

        let cfg = NSImage.SymbolConfiguration(pointSize: 8.5, weight: .semibold)
        iconView.image = NSImage(systemSymbolName: "terminal", accessibilityDescription: "Background tasks")?
            .withSymbolConfiguration(cfg)
        iconView.imageScaling = .scaleProportionallyDown
        iconView.translatesAutoresizingMaskIntoConstraints = false

        countField.font = UITypography.monoCaption
        countField.alignment = .right
        countField.translatesAutoresizingMaskIntoConstraints = false

        addSubview(iconView)
        addSubview(countField)

        NSLayoutConstraint.activate([
            heightAnchor.constraint(equalToConstant: 18),
            iconView.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 4),
            iconView.centerYAnchor.constraint(equalTo: centerYAnchor),
            iconView.widthAnchor.constraint(equalToConstant: 9),
            iconView.heightAnchor.constraint(equalToConstant: 9),

            countField.leadingAnchor.constraint(equalTo: iconView.trailingAnchor, constant: 2),
            countField.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -4),
            countField.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])

        updateAppearance()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func applyTheme(_ theme: MewtyTheme) {
        guard self.theme != theme else { return }
        self.theme = theme
        updateAppearance()
    }

    func configure(tasks: [BackgroundTaskInfo]) {
        let count = tasks.count
        let header = "\(count) background task\(count == 1 ? "" : "s") running"
        let lines = tasks.prefix(4).compactMap { task -> String? in
            guard let summary = task.summary, !summary.isEmpty else { return nil }
            return "• \(summary)"
        }
        let tip = lines.isEmpty ? header : ([header] + lines).joined(separator: "\n")
        let signature = RenderSignature(count: count, tooltip: tip)
        guard signature != lastSignature else { return }
        lastSignature = signature

        countField.stringValue = "\(count)"
        toolTip = tip
        setAccessibilityLabel(header)
        updateAppearance()
    }

    private func updateAppearance() {
        layer?.backgroundColor = theme.warning.withAlpha(0.14).cgColor
        let tint = theme.warning.withAlpha(0.94).nsColor
        iconView.contentTintColor = tint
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
        let tint = isActiveRow ? theme.tabActiveForeground : theme.foreground

        if isPressed {
            layer?.backgroundColor = MewtyColor.white.withAlpha(0.16).cgColor
            symbolView.contentTintColor = tint.withAlpha(0.96).nsColor
        } else if isHovered {
            layer?.backgroundColor = MewtyColor.white.withAlpha(0.10).cgColor
            symbolView.contentTintColor = tint.withAlpha(0.92).nsColor
        } else {
            layer?.backgroundColor = NSColor.clear.cgColor
            symbolView.contentTintColor = (isActiveRow ? tint.withAlpha(0.66) : theme.secondary.withAlpha(0.84)).nsColor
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
final class TabRowView: HoverTrackingView {
    private enum SubtitleTone: Equatable {
        case normal
        case attention
        case completed
    }

    /// Lightweight diff of actual rendered values rather than copying dozens of raw snapshot fields.
    private struct RenderSignature: Equatable {
        let themeID: String
        let attributedTitle: NSAttributedString
        let subtitle: String?
        let subtitleTone: SubtitleTone
        let dotTone: StatusDotTone
        let showsSSHIcon: Bool
        let isActive: Bool
        let isInboxMode: Bool
        let shortcutBadge: String
        let effectiveSubagentExpanded: Bool
        let displayableSubagentCount: Int
        let activeSubagentCount: Int
        let hasWaitingSubagent: Bool
        let activeBackgroundTasks: [BackgroundTaskInfo]
        let tooltip: String
        let accessibilityLabel: String
    }

    let tabID: UUID
    private let onRailAction: (TabRailAction) -> Void
    enum ReorderEvent {
        case moved(NSPoint)
        case released(NSPoint)
        case cancelled
    }

    private let onReorder: (ReorderEvent) -> Void
    private var dragStart: NSPoint?
    private var isReordering = false
    private let allowsClose: Bool

    private var theme: MewtyTheme
    private var displayPreferences: ChromeDisplayPreferences

    let pillBackgroundView = NSView()
    private let dotView = StatusDotView(diameter: 6)
    private let sshIconView = NSImageView()
    private let titleField = NSTextField(labelWithString: "")
    private let renameController = InlineRenameController(
        font: UITypography.compactRowTitle,
        accessibilityPrefix: "tabRow"
    )
    private let subtitleField = NSTextField(labelWithString: "")
    private let indexField = NSTextField(labelWithString: "")
    private let backgroundTaskBadge: BackgroundTaskBadgeView
    private let subagentToggle: SubagentDisclosureButton
    private let closeButton: TabCloseButton

    private var heightConstraint: NSLayoutConstraint?
    private var titleCenterYConstraint: NSLayoutConstraint?
    private var titleTopConstraint: NSLayoutConstraint?
    private var titleTrailingToCloseSlotConstraint: NSLayoutConstraint?
    private var titleTrailingToToggleConstraint: NSLayoutConstraint?
    private var titleTrailingToBgBadgeConstraint: NSLayoutConstraint?
    private var bgBadgeTrailingToCloseSlotConstraint: NSLayoutConstraint?
    private var bgBadgeTrailingToToggleConstraint: NSLayoutConstraint?

    private var currentSnapshot: TabSnapshot?
    private var availableGroups: [TabGroup] = []
    private var lastRenderSignature: RenderSignature?
    private var dotTone: StatusDotTone = .neutral
    private var showsSSHIcon = false
    private var subtitleTone: SubtitleTone = .normal
    private var isInboxMode = false
    private var showsTwoLines = false
    private var isActive = false
    private var hasDisplayableSubagents = false
    private var hasActiveBackgroundTasks = false
    private var effectiveSubagentExpanded = false
    private var initialRenameText = ""
    private var deferredHeightTwoLines: Bool?

    var presentContextMenu: (NSMenu, NSEvent, NSView) -> Void = { NSMenu.popUpContextMenu($0, with: $1, for: $2) }
    var statusDotView: StatusDotView { dotView }
    var sshIconImageView: NSImageView { sshIconView }
    var titleTextField: NSTextField { titleField }
    var renameContainerView: NSView { renameController.containerView }
    var renameTextField: NSTextField { renameController.textField }
    var isEditingTitle: Bool { renameController.isEditing }
    var subtitleTextField: NSTextField { subtitleField }
    var indexTextField: NSTextField { indexField }
    var backgroundTaskBadgeView: NSView { backgroundTaskBadge }
    var subagentDisclosureView: NSView { subagentToggle }
    var closeButtonView: NSView { closeButton }

    init(
        tabID: UUID,
        theme: MewtyTheme,
        displayPreferences: ChromeDisplayPreferences = .default,
        allowsClose: Bool = true,
        onRailAction: @escaping (TabRailAction) -> Void,
        onReorder: @escaping (ReorderEvent) -> Void = { _ in }
    ) {
        self.tabID = tabID
        self.theme = theme
        self.displayPreferences = displayPreferences
        self.allowsClose = allowsClose
        self.onRailAction = onRailAction
        self.onReorder = onReorder
        self.backgroundTaskBadge = BackgroundTaskBadgeView(theme: theme)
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

        dotView.setAccessibilityIdentifier("tabRow.dotView")

        sshIconView.imageScaling = .scaleProportionallyDown
        let sshSymbolConfig = NSImage.SymbolConfiguration(pointSize: 10.5, weight: .medium)
        sshIconView.image = NSImage(
            systemSymbolName: "server.rack",
            accessibilityDescription: "SSH connection"
        )?.withSymbolConfiguration(sshSymbolConfig)
        sshIconView.isHidden = true
        sshIconView.translatesAutoresizingMaskIntoConstraints = false
        sshIconView.setAccessibilityIdentifier("tabRow.sshIconView")

        titleField.lineBreakMode = .byTruncatingTail
        titleField.maximumNumberOfLines = 1
        titleField.allowsDefaultTighteningForTruncation = true
        titleField.cell?.truncatesLastVisibleLine = true
        titleField.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        titleField.translatesAutoresizingMaskIntoConstraints = false
        titleField.setAccessibilityIdentifier("tabRow.titleField")

        renameController.onWillBegin = { [weak self] in
            guard let self else { return }
            self.setPressedState(false)
            self.closeButton.setPressedState(false)
            self.subagentToggle.setPressedState(false)
            self.titleField.isHidden = true
            self.subtitleField.isHidden = true
            self.backgroundTaskBadge.isHidden = true
            self.subagentToggle.isHidden = true
            self.closeButton.isHidden = true
            self.indexField.isHidden = true
            self.performAppearanceUpdate()
        }
        renameController.onDidEnd = { [weak self] commit, rawText, restoreTerminalFocus in
            guard let self else { return }
            self.titleField.isHidden = false
            if let pendingTwoLines = self.deferredHeightTwoLines {
                self.deferredHeightTwoLines = nil
                self.applyRowHeightLayout(twoLines: pendingTwoLines)
            } else {
                self.subtitleField.isHidden = !self.showsTwoLines
            }
            self.backgroundTaskBadge.isHidden = !self.hasActiveBackgroundTasks
            self.subagentToggle.isHidden = !self.hasDisplayableSubagents

            if commit {
                let trimmed = rawText.trimmingCharacters(in: .whitespacesAndNewlines)
                if trimmed.isEmpty {
                    self.onRailAction(.renameTab(id: self.tabID, title: nil))
                } else if trimmed == self.initialRenameText && self.currentSnapshot?.customTitle == nil {
                    // Keep dynamic auto-titling untouched when user confirmed unchanged auto title.
                } else if trimmed != self.currentSnapshot?.customTitle {
                    self.onRailAction(.renameTab(id: self.tabID, title: trimmed))
                }
            }

            self.performAppearanceUpdate()
            if restoreTerminalFocus {
                self.onRailAction(.finishInlineRename)
            }
        }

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

        backgroundTaskBadge.isHidden = true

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
        addSubview(dotView)
        addSubview(sshIconView)
        addSubview(titleField)
        addSubview(renameContainerView)
        addSubview(subtitleField)
        addSubview(indexField)
        addSubview(backgroundTaskBadge)
        addSubview(subagentToggle)
        addSubview(closeButton)

        let rowHeight = heightAnchor.constraint(equalToConstant: 28)
        let titleCenterY = titleField.centerYAnchor.constraint(equalTo: centerYAnchor)
        let titleTop = titleField.topAnchor.constraint(equalTo: topAnchor, constant: 6)
        titleTop.isActive = false
        let trailingToCloseSlot = titleField.trailingAnchor.constraint(lessThanOrEqualTo: closeButton.leadingAnchor, constant: -4)
        let trailingToToggle = titleField.trailingAnchor.constraint(lessThanOrEqualTo: subagentToggle.leadingAnchor, constant: -4)
        trailingToToggle.isActive = false
        let trailingToBgBadge = titleField.trailingAnchor.constraint(lessThanOrEqualTo: backgroundTaskBadge.leadingAnchor, constant: -4)
        trailingToBgBadge.isActive = false
        let bgToCloseSlot = backgroundTaskBadge.trailingAnchor.constraint(equalTo: closeButton.leadingAnchor, constant: -4)
        let bgToToggle = backgroundTaskBadge.trailingAnchor.constraint(equalTo: subagentToggle.leadingAnchor, constant: -4)
        bgToToggle.isActive = false

        heightConstraint = rowHeight
        titleCenterYConstraint = titleCenterY
        titleTopConstraint = titleTop
        titleTrailingToCloseSlotConstraint = trailingToCloseSlot
        titleTrailingToToggleConstraint = trailingToToggle
        titleTrailingToBgBadgeConstraint = trailingToBgBadge
        bgBadgeTrailingToCloseSlotConstraint = bgToCloseSlot
        bgBadgeTrailingToToggleConstraint = bgToToggle

        NSLayoutConstraint.activate([
            rowHeight,

            pillBackgroundView.leadingAnchor.constraint(equalTo: leadingAnchor),
            pillBackgroundView.topAnchor.constraint(equalTo: topAnchor),
            pillBackgroundView.trailingAnchor.constraint(equalTo: trailingAnchor),
            pillBackgroundView.bottomAnchor.constraint(equalTo: bottomAnchor),

            dotView.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 10),
            dotView.centerYAnchor.constraint(equalTo: titleField.centerYAnchor),

            sshIconView.centerXAnchor.constraint(equalTo: dotView.centerXAnchor),
            sshIconView.centerYAnchor.constraint(equalTo: titleField.centerYAnchor),
            sshIconView.widthAnchor.constraint(equalToConstant: 12),
            sshIconView.heightAnchor.constraint(equalToConstant: 12),

            titleField.leadingAnchor.constraint(equalTo: dotView.trailingAnchor, constant: 8),
            titleCenterY,
            trailingToCloseSlot,

            renameContainerView.leadingAnchor.constraint(equalTo: dotView.trailingAnchor, constant: 6),
            renameContainerView.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -8),
            renameContainerView.centerYAnchor.constraint(equalTo: titleField.centerYAnchor),
            renameContainerView.heightAnchor.constraint(equalToConstant: 20),

            subtitleField.leadingAnchor.constraint(equalTo: titleField.leadingAnchor),
            subtitleField.topAnchor.constraint(equalTo: titleField.bottomAnchor, constant: 2),
            subtitleField.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -8),

            bgToCloseSlot,
            backgroundTaskBadge.centerYAnchor.constraint(equalTo: titleField.centerYAnchor),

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
        }
        backgroundTaskBadge.applyTheme(theme)
        subagentToggle.applyTheme(theme)
        closeButton.applyTheme(theme)
        if let snapshot = currentSnapshot {
            titleField.attributedStringValue = TabRowFormatter.attributedLabel(
                for: snapshot,
                isActive: isActive,
                isInboxMode: isInboxMode,
                theme: theme
            )
        }
        performAppearanceUpdate()
    }

    @discardableResult
    func configure(
        snapshot: TabSnapshot,
        index oneBasedIndex: Int,
        isInboxMode: Bool = false,
        availableGroups: [TabGroup] = [],
        displayableSubagentCount: Int? = nil,
        effectiveSubagentExpanded: Bool? = nil,
        displayPreferences: ChromeDisplayPreferences
    ) -> Bool {
        self.availableGroups = availableGroups
        self.currentSnapshot = snapshot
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
            showNumbers: displayPreferences.showTabShortcutNumbers,
            isInboxMode: isInboxMode
        )

        let subtitle = isInboxMode
            ? TabRowFormatter.inboxSubtitle(for: snapshot)
            : TabRowFormatter.resolvedAgentSubtitle(for: snapshot)

        let dotTone = isInboxMode
            ? StatusDotPresentation.forInboxTab(snapshot)
            : StatusDotPresentation.forTab(snapshot)
        let showsSSHIcon = snapshot.isSSHActive && (!isInboxMode || dotTone == .neutral)

        let subtitleTone: SubtitleTone = if isInboxMode {
            if snapshot.isWaitingForIntervention {
                .attention
            } else if snapshot.hasUnreadNotification && snapshot.hasCompletedTurn {
                .completed
            } else {
                .normal
            }
        } else {
            .normal
        }

        let attributedTitle = TabRowFormatter.attributedLabel(
            for: snapshot,
            isActive: snapshot.isActive,
            isInboxMode: isInboxMode,
            theme: theme
        )
        let tooltip = TabRowFormatter.tooltipText(for: snapshot)
        let accessibilityLabel = TabRowFormatter.accessibilityDescription(for: snapshot, isInboxMode: isInboxMode)

        let signature = RenderSignature(
            themeID: theme.id,
            attributedTitle: attributedTitle,
            subtitle: subtitle,
            subtitleTone: subtitleTone,
            dotTone: dotTone,
            showsSSHIcon: showsSSHIcon,
            isActive: snapshot.isActive,
            isInboxMode: isInboxMode,
            shortcutBadge: badge,
            effectiveSubagentExpanded: resolvedExpanded,
            displayableSubagentCount: subagentCount,
            activeSubagentCount: activeSubagentCount,
            hasWaitingSubagent: hasWaitingSubagent,
            activeBackgroundTasks: snapshot.activeBackgroundTasks,
            tooltip: tooltip,
            accessibilityLabel: accessibilityLabel
        )
        guard signature != lastRenderSignature else { return false }
        lastRenderSignature = signature

        currentSnapshot = snapshot
        self.displayPreferences = displayPreferences
        self.dotTone = dotTone
        self.showsSSHIcon = showsSSHIcon
        self.subtitleTone = subtitleTone
        isActive = snapshot.isActive
        self.isInboxMode = isInboxMode
        self.hasDisplayableSubagents = subagentCount > 0
        self.hasActiveBackgroundTasks = !snapshot.activeBackgroundTasks.isEmpty
        self.effectiveSubagentExpanded = resolvedExpanded

        let nextShowsTwoLines = (subtitle != nil)

        dotView.isHidden = showsSSHIcon
        sshIconView.isHidden = !showsSSHIcon
        titleField.attributedStringValue = attributedTitle
        indexField.stringValue = badge
        closeButton.setTabTitle(TabRowFormatter.primaryLineText(for: snapshot))

        backgroundTaskBadge.isHidden = !hasActiveBackgroundTasks || isEditingTitle
        subagentToggle.isHidden = !hasDisplayableSubagents || isEditingTitle
        bgBadgeTrailingToToggleConstraint?.isActive = hasDisplayableSubagents
        bgBadgeTrailingToCloseSlotConstraint?.isActive = !hasDisplayableSubagents
        titleTrailingToBgBadgeConstraint?.isActive = hasActiveBackgroundTasks
        titleTrailingToToggleConstraint?.isActive = !hasActiveBackgroundTasks && hasDisplayableSubagents
        titleTrailingToCloseSlotConstraint?.isActive = !hasActiveBackgroundTasks && !hasDisplayableSubagents
        if hasActiveBackgroundTasks {
            backgroundTaskBadge.configure(tasks: snapshot.activeBackgroundTasks)
        }
        if hasDisplayableSubagents {
            subagentToggle.configure(
                expanded: resolvedExpanded,
                activeCount: activeSubagentCount,
                totalCount: subagentCount,
                hasWaiting: hasWaitingSubagent
            )
        }

        subtitleField.stringValue = subtitle ?? ""

        var heightChanged = false
        if isEditingTitle {
            // Defer vertical layout shifts while the user is actively typing inside renameField.
            deferredHeightTwoLines = nextShowsTwoLines
        } else {
            deferredHeightTwoLines = nil
            heightChanged = applyRowHeightLayout(twoLines: nextShowsTwoLines)
        }

        toolTip = tooltip
        setAccessibilityLabel(accessibilityLabel)
        performAppearanceUpdate()
        return heightChanged
    }

    @discardableResult
    private func applyRowHeightLayout(twoLines: Bool) -> Bool {
        let changed = (showsTwoLines != twoLines)
        showsTwoLines = twoLines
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

        renameController.applyTheme(theme)

        guard currentSnapshot != nil else { return }

        if showsSSHIcon {
            sshIconView.contentTintColor = isActive
                ? theme.accent.nsColor
                : theme.accent.withAlpha(0.76).nsColor
        } else {
            dotView.configure(tone: dotTone, theme: theme)
        }
        subtitleField.textColor = switch subtitleTone {
        case .attention:
            theme.danger.withAlpha(0.94).nsColor
        case .completed:
            theme.success.withAlpha(0.90).nsColor
        case .normal:
            if isActive {
                theme.tabActiveForeground.withAlpha(0.68).nsColor
            } else {
                theme.secondary.withAlpha(isInboxMode ? 0.84 : 0.82).nsColor
            }
        }
    }

    // MARK: - Inline Rename

    func beginInlineRename() {
        guard !isEditingTitle, let snapshot = currentSnapshot else { return }
        initialRenameText = TabRowFormatter.primaryLineText(for: snapshot)
        renameController.begin(initialText: initialRenameText, in: self)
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
        if isEditingTitle, hit.isDescendant(of: renameTextField) {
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
        isReordering = false
        dragStart = isTrackingPress ? event.locationInWindow : nil
    }

    override func mouseDragged(with event: NSEvent) {
        guard let dragStart else { return }
        if !isReordering {
            guard abs(event.locationInWindow.y - dragStart.y) >= 4 else {
                super.mouseDragged(with: event)
                return
            }
            // A press that was interrupted, such as by another window, does not become a drag.
            guard isTrackingPress else { return }
            isReordering = true
        }
        autoscroll(with: event)
        onReorder(.moved(event.locationInWindow))
    }

    override func mouseUp(with event: NSEvent) {
        dragStart = nil
        if isReordering {
            isReordering = false
            setPressedState(false)
            onReorder(.released(event.locationInWindow))
        } else {
            super.mouseUp(with: event)
        }
    }

    override func didEndPressTracking() {
        dragStart = nil
        guard isReordering else { return }
        isReordering = false
        onReorder(.cancelled)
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
        TabGroupMenu.fill(
            groupMenu,
            tabID: tabID,
            groups: availableGroups,
            currentGroupID: snapshot.group?.id,
            theme: theme,
            perform: onRailAction
        )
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
                ? "Collapse Subagents (\(Shortcut.toggleSubagentTree))"
                : "Expand Subagents (\(Shortcut.toggleSubagentTree))"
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
        presentContextMenu(menu, event, self)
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

    @objc private func handleToggleSubagentsMenu() {
        onRailAction(.toggleSubagentTree(tabID))
    }

    @objc private func handleCloseTabMenu() {
        onRailAction(.closeTab(tabID))
    }
}
