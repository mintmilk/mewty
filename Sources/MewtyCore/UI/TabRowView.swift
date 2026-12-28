import AppKit
import Foundation

/// Whisper-quiet disclosure pill inside `TabRowView` shown ONLY when a tab has subagents.
@MainActor
private final class SubagentDisclosureButton: NSView {
    var onToggle: (() -> Void)?

    private var theme: MewtyTheme
    private let chevronView = NSImageView()
    private let countField = NSTextField(labelWithString: "")
    private var isHovered = false
    private var trackingArea: NSTrackingArea?

    private var isExpanded = true
    private var activeCount = 0
    private var totalCount = 0
    private var hasWaiting = false

    init(theme: MewtyTheme) {
        self.theme = theme
        super.init(frame: .zero)
        wantsLayer = true
        layer?.cornerRadius = 4
        translatesAutoresizingMaskIntoConstraints = false
        setContentHuggingPriority(.required, for: .horizontal)
        setContentCompressionResistancePriority(.required, for: .horizontal)

        chevronView.imageScaling = .scaleProportionallyDown
        chevronView.translatesAutoresizingMaskIntoConstraints = false

        countField.font = NSFont.monospacedDigitSystemFont(ofSize: 9.5, weight: .medium)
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

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func applyTheme(_ theme: MewtyTheme) {
        self.theme = theme
        applyStyle()
    }

    func configure(expanded: Bool, activeCount: Int, totalCount: Int, hasWaiting: Bool) {
        self.isExpanded = expanded
        self.activeCount = activeCount
        self.totalCount = totalCount
        self.hasWaiting = hasWaiting

        let symbol = expanded ? "chevron.down" : "chevron.right"
        let cfg = NSImage.SymbolConfiguration(pointSize: 8, weight: .semibold)
        chevronView.image = NSImage(systemSymbolName: symbol, accessibilityDescription: expanded ? "Collapse subagents" : "Expand subagents")?
            .withSymbolConfiguration(cfg)

        countField.stringValue = activeCount > 0 ? "\(activeCount)" : "\(totalCount)"
        toolTip = activeCount > 0
            ? "\(activeCount) active / \(totalCount) subagent\(totalCount == 1 ? "" : "s") · Click or ⌘⇧E to \(expanded ? "collapse" : "expand")"
            : "\(totalCount) completed subagent\(totalCount == 1 ? "" : "s") · Click or ⌘⇧E to \(expanded ? "collapse" : "expand")"
        applyStyle()
    }

    private func applyStyle() {
        if isHovered {
            layer?.backgroundColor = theme.tabHoverBackground.cgColor
        } else if hasWaiting {
            layer?.backgroundColor = theme.warning.withAlpha(0.16).cgColor
        } else if activeCount > 0 {
            layer?.backgroundColor = theme.success.withAlpha(0.12).cgColor
        } else {
            layer?.backgroundColor = NSColor.clear.cgColor
        }

        let tint: NSColor
        if hasWaiting {
            tint = theme.warning.withAlpha(0.96).nsColor
        } else if activeCount > 0 {
            tint = theme.success.withAlpha(0.92).nsColor
        } else {
            tint = theme.tertiary.withAlpha(0.85).nsColor
        }
        chevronView.contentTintColor = tint
        countField.textColor = tint
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let trackingArea { removeTrackingArea(trackingArea) }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        trackingArea = area
    }

    override func mouseEntered(with _: NSEvent) {
        isHovered = true
        applyStyle()
    }

    override func mouseExited(with _: NSEvent) {
        isHovered = false
        applyStyle()
    }

    override func mouseDown(with _: NSEvent) {
        onToggle?()
    }
}

/// Ultra-minimal Otty-style conversation tab row:
/// - Standard mode: 3-state status dot + project/agent label + optional subagent disclosure + 1-9 index hint.
/// - Inbox mode: 2-line attention card with live status / notification subtitle.
/// - Fully theme-driven (border, corner radius, leading accent bar for Fluent/Acrylic themes).
@MainActor
final class TabRowView: NSView {
    let tabID: UUID
    private let onSelect: (UUID) -> Void
    private let onToggleSubagents: ((UUID) -> Void)?
    private var theme: MewtyTheme

    private let indicatorBar = NSView()
    private let dotView = NSView()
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
    private var isInboxMode = false
    private var isActive = false
    private var isHovered = false
    private var trackingArea: NSTrackingArea?

    init(
        tabID: UUID,
        theme: MewtyTheme,
        onSelect: @escaping (UUID) -> Void,
        onToggleSubagents: ((UUID) -> Void)? = nil
    ) {
        self.tabID = tabID
        self.theme = theme
        self.onSelect = onSelect
        self.onToggleSubagents = onToggleSubagents
        self.subagentToggle = SubagentDisclosureButton(theme: theme)
        super.init(frame: .zero)
        setupViews()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    private func setupViews() {
        wantsLayer = true
        layer?.cornerRadius = theme.tabCornerRadius
        translatesAutoresizingMaskIntoConstraints = false

        indicatorBar.wantsLayer = true
        indicatorBar.layer?.cornerRadius = 1.5
        indicatorBar.isHidden = true
        indicatorBar.translatesAutoresizingMaskIntoConstraints = false

        dotView.wantsLayer = true
        dotView.layer?.cornerRadius = 3
        dotView.layer?.masksToBounds = false
        dotView.translatesAutoresizingMaskIntoConstraints = false

        titleField.lineBreakMode = .byTruncatingTail
        titleField.maximumNumberOfLines = 1
        titleField.allowsDefaultTighteningForTruncation = true
        titleField.cell?.truncatesLastVisibleLine = true
        titleField.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        titleField.translatesAutoresizingMaskIntoConstraints = false

        subtitleField.font = NSFont.systemFont(ofSize: 10.5, weight: .regular)
        subtitleField.lineBreakMode = .byTruncatingTail
        subtitleField.maximumNumberOfLines = 1
        subtitleField.cell?.truncatesLastVisibleLine = true
        subtitleField.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        subtitleField.isHidden = true
        subtitleField.translatesAutoresizingMaskIntoConstraints = false

        indexField.font = NSFont.monospacedDigitSystemFont(ofSize: 10, weight: .regular)
        indexField.alignment = .right
        indexField.setContentHuggingPriority(.required, for: .horizontal)
        indexField.setContentCompressionResistancePriority(.required, for: .horizontal)
        indexField.translatesAutoresizingMaskIntoConstraints = false

        subagentToggle.isHidden = true
        subagentToggle.onToggle = { [weak self] in
            guard let self else { return }
            self.onToggleSubagents?(self.tabID)
        }

        // Keep `indicatorBar` at subviews[0] and `dotView` at subviews[1].
        addSubview(indicatorBar)
        addSubview(dotView)
        addSubview(titleField)
        addSubview(subtitleField)
        addSubview(indexField)
        addSubview(subagentToggle)

        let rowHeight = heightAnchor.constraint(equalToConstant: 28)
        let titleCenterY = titleField.centerYAnchor.constraint(equalTo: centerYAnchor)
        let titleTop = titleField.topAnchor.constraint(equalTo: topAnchor, constant: 6)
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
            dotView.widthAnchor.constraint(equalToConstant: 6),
            dotView.heightAnchor.constraint(equalToConstant: 6),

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
        self.theme = theme
        layer?.cornerRadius = theme.tabCornerRadius
        indicatorWidthConstraint?.constant = max(2, theme.tabIndicatorSize)
        indicatorBar.layer?.cornerRadius = max(1, theme.tabIndicatorSize / 2)
        subagentToggle.applyTheme(theme)
        applyVisualStyle()
    }

    func configure(snapshot: TabSnapshot, oneBasedIndex: Int, inboxMode: Bool = false) {
        currentSnapshot = snapshot
        isActive = snapshot.isActive
        isInboxMode = inboxMode
        let showIndex = MewtySettings.shared.values.showTabShortcutNumbers
        indexField.stringValue = (showIndex && !inboxMode && oneBasedIndex <= 9) ? "\(oneBasedIndex)" : ""

        let hasSubagents = !snapshot.subagents.isEmpty
        subagentToggle.isHidden = !hasSubagents
        titleTrailingToIndexConstraint?.isActive = !hasSubagents
        titleTrailingToToggleConstraint?.isActive = hasSubagents
        if hasSubagents {
            let activeCount = snapshot.subagents.reduce(into: 0) { count, node in
                if node.isActive { count += 1 }
            }
            let hasWaiting = snapshot.subagents.contains { !$0.isFinished && $0.status == .waitingInput }
            subagentToggle.configure(
                expanded: snapshot.isSubagentTreeExpanded,
                activeCount: activeCount,
                totalCount: snapshot.subagents.count,
                hasWaiting: hasWaiting
            )
        }

        heightConstraint?.constant = inboxMode ? 44 : 28
        titleCenterYConstraint?.isActive = !inboxMode
        titleTopConstraint?.isActive = inboxMode
        subtitleField.isHidden = !inboxMode
        if inboxMode {
            subtitleField.stringValue = Self.inboxSubtitle(for: snapshot)
        }

        toolTip = Self.tooltipText(for: snapshot)
        applyVisualStyle()
    }

    private func applyVisualStyle() {
        let indicatorStyle = MewtySettings.shared.values.statusIndicatorStyle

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
            layer?.backgroundColor = isHovered
                ? theme.tabHoverBackground.cgColor
                : NSColor.clear.cgColor
            layer?.borderWidth = 0
            layer?.borderColor = nil
            indexField.textColor = theme.tertiary.withAlpha(0.75).nsColor
        }

        guard let snapshot = currentSnapshot else {
            indicatorBar.isHidden = !(isActive && (theme.tabIndicator == .bar || indicatorStyle == .accentBar))
            indicatorBar.layer?.backgroundColor = theme.tabIndicatorColor.cgColor
            return
        }

        let hasUnreadIdle = !isActive && snapshot.status == .idle && snapshot.hasUnreadNotification
        let dotColor: NSColor = hasUnreadIdle
            ? theme.accent.withAlpha(0.95).nsColor
            : theme.statusColor(for: snapshot.status)
        dotView.layer?.backgroundColor = dotColor.cgColor

        // Accent Bar mode surfaces running/waiting/unread status across BOTH active and background tabs.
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

        if indicatorStyle == .glowDot {
            switch snapshot.status {
            case .waitingInput:
                dotView.layer?.shadowColor = dotColor.cgColor
                dotView.layer?.shadowOpacity = 0.78
                dotView.layer?.shadowRadius = 3.5
                dotView.layer?.shadowOffset = .zero
            case .running:
                dotView.layer?.shadowColor = dotColor.cgColor
                dotView.layer?.shadowOpacity = 0.58
                dotView.layer?.shadowRadius = 3.0
                dotView.layer?.shadowOffset = .zero
            case .idle:
                if hasUnreadIdle {
                    dotView.layer?.shadowColor = dotColor.cgColor
                    dotView.layer?.shadowOpacity = 0.50
                    dotView.layer?.shadowRadius = 2.5
                    dotView.layer?.shadowOffset = .zero
                } else {
                    dotView.layer?.shadowOpacity = 0
                    dotView.layer?.shadowRadius = 0
                }
            }
        } else {
            dotView.layer?.shadowOpacity = 0
            dotView.layer?.shadowRadius = 0
        }

        if snapshot.status == .waitingInput {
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
        let primaryFont = NSFont.systemFont(
            ofSize: 12.5,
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
            let suffixFont = NSFont.systemFont(ofSize: 11.0, weight: .regular)
            let suffixColor = isActive
                ? theme.tabActiveForeground.withAlpha(0.58).nsColor
                : theme.tertiary.nsColor
            result.append(
                NSAttributedString(
                    string: " · \(snapshot.agentKind.displayName)",
                    attributes: [
                        .font: suffixFont,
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

    private static func tooltipText(for snapshot: TabSnapshot) -> String {
        let statusLabel: String = switch snapshot.status {
        case .idle: "idle"
        case .running: "running"
        case .waitingInput: "waiting for input"
        }
        if snapshot.agentKind == .shell {
            return snapshot.displayTitle == snapshot.projectName
                ? snapshot.workingDirectory
                : "\(snapshot.displayTitle) — \(snapshot.workingDirectory)"
        }
        let defaultTitle = "\(snapshot.projectName) · \(snapshot.agentKind.displayName)"
        if snapshot.displayTitle != defaultTitle {
            return "\(snapshot.displayTitle) · \(snapshot.agentKind.displayName) (\(statusLabel)) — \(snapshot.workingDirectory)"
        }
        return "\(snapshot.agentKind.displayName) (\(statusLabel)) — \(snapshot.workingDirectory)"
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let trackingArea {
            removeTrackingArea(trackingArea)
        }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        trackingArea = area
    }

    override func mouseEntered(with _: NSEvent) {
        isHovered = true
        applyVisualStyle()
    }

    override func mouseExited(with _: NSEvent) {
        isHovered = false
        applyVisualStyle()
    }

    override func mouseDown(with _: NSEvent) {
        onSelect(tabID)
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
