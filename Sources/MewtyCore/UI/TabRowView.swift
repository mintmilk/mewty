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
}

/// Minimal conversation tab row rendered inside `TabRailView`:
/// - Standard mode: 3-state status dot + project/agent label + optional subagent disclosure + 1–9 shortcut hint.
/// - Inbox mode: 2-line attention card with live status or notification subtitle.
/// - Fully theme- and preference-driven with render-signature equality guards and VoiceOver support.
@MainActor
final class TabRowView: HoverTrackingView {
    private struct RenderSignature: Equatable {
        let themeID: String
        let displayTitle: String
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
        let index: Int
        let isInboxMode: Bool
        let statusIndicatorStyle: TabStatusIndicatorStyle
        let showTabShortcutNumbers: Bool
    }

    let tabID: UUID
    private let onSelect: (UUID) -> Void
    private let onToggleSubagents: ((UUID) -> Void)?
    private var theme: MewtyTheme
    private var displayPreferences: ChromeDisplayPreferences

    private let indicatorBar = NSView()
    private let dotView = StatusDotView(diameter: 6)
    private let titleField = NSTextField(labelWithString: "")
    private let subtitleField = NSTextField(labelWithString: "")
    private let indexField = NSTextField(labelWithString: "")
    private let subagentToggle: SubagentDisclosureButton

    private var heightConstraint: NSLayoutConstraint?
    private var titleCenterYConstraint: NSLayoutConstraint?
    private var titleTopConstraint: NSLayoutConstraint?
    private var indicatorWidthConstraint: NSLayoutConstraint?
    private var titleTrailingToIndexConstraint: NSLayoutConstraint?
    private var titleTrailingToToggleConstraint: NSLayoutConstraint?

    private var currentSnapshot: TabSnapshot?
    private var lastRenderSignature: RenderSignature?
    private var isInboxMode = false
    private var isActive = false

    // Clean internal accessors for deterministic UI tests (Wave 4 migration away from subviews indexing).
    var indicatorBarView: NSView { indicatorBar }
    var statusDotView: StatusDotView { dotView }
    var titleTextField: NSTextField { titleField }
    var subtitleTextField: NSTextField { subtitleField }
    var indexTextField: NSTextField { indexField }
    var subagentDisclosureView: NSView { subagentToggle }

    init(
        tabID: UUID,
        theme: MewtyTheme,
        displayPreferences: ChromeDisplayPreferences = .default,
        onSelect: @escaping (UUID) -> Void,
        onToggleSubagents: ((UUID) -> Void)? = nil
    ) {
        self.tabID = tabID
        self.theme = theme
        self.displayPreferences = displayPreferences
        self.onSelect = onSelect
        self.onToggleSubagents = onToggleSubagents
        self.subagentToggle = SubagentDisclosureButton(theme: theme)
        super.init(frame: .zero)
        setupViews()
    }

    private func setupViews() {
        layer?.cornerRadius = theme.tabCornerRadius
        translatesAutoresizingMaskIntoConstraints = false
        setAccessibilityIdentifier("tabRow.container")

        onAction = { [weak self] in
            guard let self else { return }
            self.onSelect(self.tabID)
        }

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

        subtitleField.font = UITypography.compactRowSubtitle
        subtitleField.lineBreakMode = .byTruncatingTail
        subtitleField.maximumNumberOfLines = 1
        subtitleField.cell?.truncatesLastVisibleLine = true
        subtitleField.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        subtitleField.isHidden = true
        subtitleField.translatesAutoresizingMaskIntoConstraints = false
        subtitleField.setAccessibilityIdentifier("tabRow.subtitleField")

        indexField.font = UITypography.monoCaption(weight: .regular)
        indexField.alignment = .right
        indexField.setContentHuggingPriority(.required, for: .horizontal)
        indexField.setContentCompressionResistancePriority(.required, for: .horizontal)
        indexField.translatesAutoresizingMaskIntoConstraints = false
        indexField.setAccessibilityIdentifier("tabRow.indexField")

        subagentToggle.isHidden = true
        subagentToggle.onToggle = { [weak self] in
            guard let self else { return }
            self.onToggleSubagents?(self.tabID)
        }

        // Keep `indicatorBar` at subviews[0] and `dotView` at subviews[1] for existing tests.
        addSubview(indicatorBar)
        addSubview(dotView)
        addSubview(titleField)
        addSubview(subtitleField)
        addSubview(indexField)
        addSubview(subagentToggle)

        let rowHeight = heightAnchor.constraint(equalToConstant: 28)
        let titleCenterY = titleField.centerYAnchor.constraint(equalTo: centerYAnchor)
        let titleTop = titleField.topAnchor.constraint(equalTo: topAnchor, constant: 6)
        titleTop.isActive = false
        let barWidth = indicatorBar.widthAnchor.constraint(equalToConstant: max(2, theme.tabIndicatorSize))
        let trailingToIndex = titleField.trailingAnchor.constraint(lessThanOrEqualTo: indexField.leadingAnchor, constant: -6)
        let trailingToToggle = titleField.trailingAnchor.constraint(lessThanOrEqualTo: subagentToggle.leadingAnchor, constant: -4)
        trailingToToggle.isActive = false

        heightConstraint = rowHeight
        titleCenterYConstraint = titleCenterY
        titleTopConstraint = titleTop
        indicatorWidthConstraint = barWidth
        titleTrailingToIndexConstraint = trailingToIndex
        titleTrailingToToggleConstraint = trailingToToggle

        NSLayoutConstraint.activate([
            rowHeight,

            indicatorBar.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 2),
            indicatorBar.centerYAnchor.constraint(equalTo: centerYAnchor),
            indicatorBar.heightAnchor.constraint(equalToConstant: 14),
            barWidth,

            dotView.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 10),
            dotView.centerYAnchor.constraint(equalTo: titleField.centerYAnchor),

            titleField.leadingAnchor.constraint(equalTo: dotView.trailingAnchor, constant: 8),
            titleCenterY,
            trailingToIndex,

            subtitleField.leadingAnchor.constraint(equalTo: titleField.leadingAnchor),
            subtitleField.topAnchor.constraint(equalTo: titleField.bottomAnchor, constant: 2),
            subtitleField.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -8),

            subagentToggle.trailingAnchor.constraint(equalTo: indexField.leadingAnchor, constant: -4),
            subagentToggle.centerYAnchor.constraint(equalTo: titleField.centerYAnchor),

            indexField.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -8),
            indexField.centerYAnchor.constraint(equalTo: titleField.centerYAnchor),
        ])
    }

    func applyTheme(_ theme: MewtyTheme) {
        guard self.theme != theme else { return }
        self.theme = theme
        lastRenderSignature = nil

        CATransaction.withoutActions {
            layer?.cornerRadius = theme.tabCornerRadius
            indicatorWidthConstraint?.constant = max(2, theme.tabIndicatorSize)
            indicatorBar.layer?.cornerRadius = max(1, theme.tabIndicatorSize / 2)
        }
        subagentToggle.applyTheme(theme)
        performAppearanceUpdate()
    }

    func configure(
        snapshot: TabSnapshot,
        index oneBasedIndex: Int,
        isInboxMode: Bool = false,
        displayPreferences: ChromeDisplayPreferences
    ) {
        let activeSubagentCount = snapshot.subagents.reduce(into: 0) { count, node in
            if node.isActive { count += 1 }
        }
        let hasWaitingSubagent = snapshot.subagents.contains(where: \.isWaitingInput)

        let signature = RenderSignature(
            themeID: theme.id,
            displayTitle: snapshot.displayTitle,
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
            index: oneBasedIndex,
            isInboxMode: isInboxMode,
            statusIndicatorStyle: displayPreferences.statusIndicatorStyle,
            showTabShortcutNumbers: displayPreferences.showTabShortcutNumbers
        )
        guard signature != lastRenderSignature else { return }
        lastRenderSignature = signature

        currentSnapshot = snapshot
        self.displayPreferences = displayPreferences
        isActive = snapshot.isActive
        self.isInboxMode = isInboxMode

        let showIndex = displayPreferences.showTabShortcutNumbers
        indexField.stringValue = (showIndex && !isInboxMode && oneBasedIndex <= 9) ? "\(oneBasedIndex)" : ""

        let hasSubagents = !snapshot.subagents.isEmpty
        subagentToggle.isHidden = !hasSubagents
        titleTrailingToIndexConstraint?.isActive = !hasSubagents
        titleTrailingToToggleConstraint?.isActive = hasSubagents
        if hasSubagents {
            subagentToggle.configure(
                expanded: snapshot.isSubagentTreeExpanded,
                activeCount: activeSubagentCount,
                totalCount: snapshot.subagents.count,
                hasWaiting: hasWaitingSubagent
            )
        }

        heightConstraint?.constant = isInboxMode ? 44 : 28
        titleCenterYConstraint?.isActive = !isInboxMode
        titleTopConstraint?.isActive = isInboxMode
        subtitleField.isHidden = !isInboxMode
        if isInboxMode {
            subtitleField.stringValue = Self.inboxSubtitle(for: snapshot)
        }

        toolTip = Self.tooltipText(for: snapshot)
        setAccessibilityLabel(Self.accessibilityDescription(for: snapshot))
        performAppearanceUpdate()
    }

    override func updateAppearance() {
        let indicatorStyle = displayPreferences.statusIndicatorStyle

        if isActive {
            layer?.backgroundColor = theme.tabActiveBackground.cgColor
            if let border = theme.tabActiveBorder {
                layer?.borderWidth = 1
                layer?.borderColor = border.cgColor
            } else {
                layer?.borderWidth = 0
                layer?.borderColor = nil
            }
            indexField.textColor = theme.tabActiveForeground.withAlpha(0.45).nsColor
        } else {
            if isPressed {
                layer?.backgroundColor = theme.tabActiveBackground
                    .withAlpha(max(0.08, theme.tabActiveBackground.alpha * 0.72))
                    .cgColor
            } else if isHovered {
                layer?.backgroundColor = theme.tabHoverBackground.cgColor
            } else {
                layer?.backgroundColor = NSColor.clear.cgColor
            }
            layer?.borderWidth = 0
            layer?.borderColor = nil
            indexField.textColor = theme.tertiary.withAlpha(0.75).nsColor
        }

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

        // Accent Bar mode surfaces running/waiting/unread status across both active and background tabs.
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

        if snapshot.status == .waitingInput {
            subtitleField.textColor = theme.danger.withAlpha(0.94).nsColor
        } else if snapshot.status == .running {
            subtitleField.textColor = theme.warning.withAlpha(0.92).nsColor
        } else if isActive {
            subtitleField.textColor = theme.tabActiveForeground.withAlpha(0.68).nsColor
        } else {
            subtitleField.textColor = theme.secondary.withAlpha(0.80).nsColor
        }

        titleField.attributedStringValue = Self.attributedLabel(
            for: snapshot,
            isActive: isActive,
            theme: theme
        )
    }

    private static func inboxSubtitle(for snapshot: TabSnapshot) -> String {
        if let msg = snapshot.latestNotification, !msg.isEmpty {
            return msg
        }
        switch snapshot.status {
        case .waitingInput:
            return "Waiting for input"
        case .running:
            return snapshot.agentKind == .shell ? "Running" : "Running · \(snapshot.agentKind.displayName)"
        case .idle:
            return snapshot.workingDirectory
        }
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

        let result = NSMutableAttributedString(
            string: snapshot.projectName,
            attributes: [
                .font: primaryFont,
                .foregroundColor: primaryColor,
                .paragraphStyle: paragraph,
            ]
        )

        if snapshot.agentKind != .shell, snapshot.displayTitle == "\(snapshot.projectName) · \(snapshot.agentKind.displayName)" {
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
        } else if snapshot.displayTitle != snapshot.projectName {
            return NSAttributedString(
                string: snapshot.displayTitle,
                attributes: [
                    .font: primaryFont,
                    .foregroundColor: primaryColor,
                    .paragraphStyle: paragraph,
                ]
            )
        }

        return result
    }

    private static func statusLabel(for status: AgentStatus) -> String {
        switch status {
        case .idle: "idle"
        case .running: "running"
        case .waitingInput: "waiting for input"
        }
    }

    private static func accessibilityDescription(for snapshot: TabSnapshot) -> String {
        var parts = [snapshot.displayTitle, statusLabel(for: snapshot.status)]
        if snapshot.isActive {
            parts.append("selected")
        }
        return parts.joined(separator: ", ")
    }

    private static func tooltipText(for snapshot: TabSnapshot) -> String {
        let statusText = statusLabel(for: snapshot.status)
        if snapshot.agentKind == .shell {
            return snapshot.displayTitle == snapshot.projectName
                ? snapshot.workingDirectory
                : "\(snapshot.displayTitle) — \(snapshot.workingDirectory)"
        }
        let defaultTitle = "\(snapshot.projectName) · \(snapshot.agentKind.displayName)"
        if snapshot.displayTitle != defaultTitle {
            return "\(snapshot.displayTitle) · \(snapshot.agentKind.displayName) (\(statusText)) — \(snapshot.workingDirectory)"
        }
        return "\(snapshot.agentKind.displayName) (\(statusText)) — \(snapshot.workingDirectory)"
    }

    override func rightMouseDown(with event: NSEvent) {
        guard let snapshot = currentSnapshot, !snapshot.subagents.isEmpty else {
            super.rightMouseDown(with: event)
            return
        }
        let menu = NSMenu()
        let title = snapshot.isSubagentTreeExpanded
            ? "Collapse Subagents (⌘⇧E)"
            : "Expand Subagents (⌘⇧E)"
        let item = NSMenuItem(title: title, action: #selector(handleToggleSubagentsMenu), keyEquivalent: "")
        item.target = self
        menu.addItem(item)
        NSMenu.popUpContextMenu(menu, with: event, for: self)
    }

    @objc private func handleToggleSubagentsMenu() {
        onToggleSubagents?(tabID)
    }
}
