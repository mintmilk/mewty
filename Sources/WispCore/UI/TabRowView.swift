import AppKit
import Foundation

/// Ultra-minimal Otty-style conversation tab row:
/// - Standard mode: 3-state status dot + project/agent label + subtle 1-9 index hint.
/// - Inbox mode: 2-line attention card with live status / notification subtitle.
/// - Fully theme-driven (border, corner radius, leading accent bar for Fluent/Acrylic themes).
@MainActor
final class TabRowView: NSView {
    let tabID: UUID
    private let onSelect: (UUID) -> Void
    private var theme: WispTheme

    private let indicatorBar = NSView()
    private let dotView = NSView()
    private let titleField = NSTextField(labelWithString: "")
    private let subtitleField = NSTextField(labelWithString: "")
    private let indexField = NSTextField(labelWithString: "")

    private var heightConstraint: NSLayoutConstraint?
    private var titleCenterYConstraint: NSLayoutConstraint?
    private var titleTopConstraint: NSLayoutConstraint?
    private var indicatorWidthConstraint: NSLayoutConstraint?

    private var currentSnapshot: TabSnapshot?
    private var isInboxMode = false
    private var isActive = false
    private var isHovered = false
    private var trackingArea: NSTrackingArea?

    init(tabID: UUID, theme: WispTheme, onSelect: @escaping (UUID) -> Void) {
        self.tabID = tabID
        self.theme = theme
        self.onSelect = onSelect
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

        addSubview(indicatorBar)
        addSubview(dotView)
        addSubview(titleField)
        addSubview(subtitleField)
        addSubview(indexField)

        let rowHeight = heightAnchor.constraint(equalToConstant: 28)
        let titleCenterY = titleField.centerYAnchor.constraint(equalTo: centerYAnchor)
        let titleTop = titleField.topAnchor.constraint(equalTo: topAnchor, constant: 6)
        let barWidth = indicatorBar.widthAnchor.constraint(equalToConstant: max(2, theme.tabIndicatorSize))
        heightConstraint = rowHeight
        titleCenterYConstraint = titleCenterY
        titleTopConstraint = titleTop
        indicatorWidthConstraint = barWidth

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
            titleField.trailingAnchor.constraint(lessThanOrEqualTo: indexField.leadingAnchor, constant: -6),

            subtitleField.leadingAnchor.constraint(equalTo: titleField.leadingAnchor),
            subtitleField.topAnchor.constraint(equalTo: titleField.bottomAnchor, constant: 2),
            subtitleField.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -8),

            indexField.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -8),
            indexField.centerYAnchor.constraint(equalTo: titleField.centerYAnchor),
        ])
    }

    func applyTheme(_ theme: WispTheme) {
        self.theme = theme
        layer?.cornerRadius = theme.tabCornerRadius
        indicatorWidthConstraint?.constant = max(2, theme.tabIndicatorSize)
        indicatorBar.layer?.cornerRadius = max(1, theme.tabIndicatorSize / 2)
        applyVisualStyle()
    }

    func configure(snapshot: TabSnapshot, oneBasedIndex: Int, inboxMode: Bool = false) {
        currentSnapshot = snapshot
        isActive = snapshot.isActive
        isInboxMode = inboxMode
        let showIndex = WispSettings.shared.values.showTabShortcutNumbers
        indexField.stringValue = (showIndex && !inboxMode && oneBasedIndex <= 9) ? "\(oneBasedIndex)" : ""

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
        let indicatorStyle = WispSettings.shared.values.statusIndicatorStyle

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
        theme: WispTheme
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
}
