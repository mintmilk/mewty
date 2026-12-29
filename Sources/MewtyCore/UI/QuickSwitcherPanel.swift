import AppKit
import Foundation
import QuartzCore

// MARK: - Borderless Floating Palette Panel & Pooled Row View

@MainActor
private final class PaletteFloatingPanel: NSPanel {
    var onUnhandledKeyEvent: ((NSEvent) -> Bool)?

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }

    override func keyDown(with event: NSEvent) {
        if onUnhandledKeyEvent?(event) == true {
            return
        }
        super.keyDown(with: event)
    }
}

@MainActor
private final class QuickSwitcherRowView: HoverTrackingView {
    private(set) var currentItem: QuickSwitcherItem?
    private var theme: MewtyTheme
    private var indicatorStyle: TabStatusIndicatorStyle = .glowDot
    private var isSelected: Bool = false
    private var lastSymbolName: String?

    private let dotView = StatusDotView(diameter: 6)
    private let iconView = NSImageView()
    private let titleField = NSTextField(labelWithString: "")
    private let subtitleField = NSTextField(labelWithString: "")
    private let shortcutField = NSTextField(labelWithString: "")

    private var heightConstraint: NSLayoutConstraint!
    private var dotLeadingConstraint: NSLayoutConstraint!
    private var titleLeadingConstraint: NSLayoutConstraint!
    private var titleTopConstraint: NSLayoutConstraint!
    private var titleCenterYConstraint: NSLayoutConstraint!

    init(theme: MewtyTheme) {
        self.theme = theme
        super.init(frame: .zero)
        setup()
    }

    private func setup() {
        tracksOutsideKeyWindow = true
        isInteractive = true
        layer?.cornerRadius = UIRadius.sm
        translatesAutoresizingMaskIntoConstraints = false

        iconView.imageScaling = .scaleProportionallyDown
        iconView.translatesAutoresizingMaskIntoConstraints = false

        titleField.font = UITypography.compactRowTitle(weight: .medium)
        titleField.lineBreakMode = .byTruncatingTail
        titleField.maximumNumberOfLines = 1
        titleField.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        titleField.translatesAutoresizingMaskIntoConstraints = false

        subtitleField.font = UITypography.compactRowSubtitle
        subtitleField.lineBreakMode = .byTruncatingTail
        subtitleField.maximumNumberOfLines = 1
        subtitleField.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        subtitleField.translatesAutoresizingMaskIntoConstraints = false

        shortcutField.font = UITypography.monoCaption
        shortcutField.alignment = .right
        shortcutField.setContentHuggingPriority(.required, for: .horizontal)
        shortcutField.setContentCompressionResistancePriority(.required, for: .horizontal)
        shortcutField.translatesAutoresizingMaskIntoConstraints = false

        addSubview(dotView)
        addSubview(iconView)
        addSubview(titleField)
        addSubview(subtitleField)
        addSubview(shortcutField)

        heightConstraint = heightAnchor.constraint(equalToConstant: 40)
        dotLeadingConstraint = dotView.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 12)
        titleLeadingConstraint = titleField.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 28)
        titleTopConstraint = titleField.topAnchor.constraint(equalTo: topAnchor, constant: 5)
        titleCenterYConstraint = titleField.centerYAnchor.constraint(equalTo: centerYAnchor)

        NSLayoutConstraint.activate([
            heightConstraint,
            dotLeadingConstraint,
            dotView.centerYAnchor.constraint(equalTo: centerYAnchor),

            iconView.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 10),
            iconView.centerYAnchor.constraint(equalTo: centerYAnchor),
            iconView.widthAnchor.constraint(equalToConstant: 14),
            iconView.heightAnchor.constraint(equalToConstant: 14),

            titleLeadingConstraint,
            titleField.trailingAnchor.constraint(lessThanOrEqualTo: shortcutField.leadingAnchor, constant: -10),
            titleTopConstraint,

            subtitleField.leadingAnchor.constraint(equalTo: titleField.leadingAnchor),
            subtitleField.topAnchor.constraint(equalTo: titleField.bottomAnchor, constant: 1),
            subtitleField.trailingAnchor.constraint(lessThanOrEqualTo: shortcutField.leadingAnchor, constant: -10),

            shortcutField.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -12),
            shortcutField.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
    }

    func configure(
        item: QuickSwitcherItem,
        isSelected: Bool,
        theme: MewtyTheme,
        indicatorStyle: TabStatusIndicatorStyle
    ) {
        self.currentItem = item
        self.isSelected = isSelected
        self.theme = theme
        self.indicatorStyle = indicatorStyle

        let hasSubtitle = !(item.subtitle?.isEmpty ?? true)
        let usesDot = (item.category == .tab || item.category == .subagent)
        let leadingIndent: CGFloat = item.category == .subagent ? 22 : 12

        titleField.stringValue = item.title
        subtitleField.stringValue = item.subtitle ?? ""
        subtitleField.isHidden = !hasSubtitle

        let hasShortcut = !(item.shortcutHint?.isEmpty ?? true)
        shortcutField.stringValue = item.shortcutHint ?? ""
        shortcutField.isHidden = !hasShortcut

        dotView.isHidden = !usesDot
        iconView.isHidden = usesDot

        if !usesDot {
            if item.symbolName != lastSymbolName {
                lastSymbolName = item.symbolName
                if let symbol = item.symbolName {
                    let cfg = NSImage.SymbolConfiguration(pointSize: 12, weight: .medium)
                    iconView.image = NSImage(systemSymbolName: symbol, accessibilityDescription: item.title)?
                        .withSymbolConfiguration(cfg)
                } else {
                    iconView.image = nil
                }
            }
        } else {
            lastSymbolName = nil
            iconView.image = nil
        }

        heightConstraint.constant = hasSubtitle ? 40 : 32
        dotLeadingConstraint.constant = leadingIndent
        titleLeadingConstraint.constant = leadingIndent + 16
        if hasSubtitle {
            titleCenterYConstraint.isActive = false
            titleTopConstraint.isActive = true
        } else {
            titleTopConstraint.isActive = false
            titleCenterYConstraint.isActive = true
        }

        if let subtitle = item.subtitle, !subtitle.isEmpty {
            setAccessibilityLabel("\(item.title), \(subtitle)")
        } else {
            setAccessibilityLabel(item.title)
        }

        syncHoverStateFromCursor()
        performAppearanceUpdate()
    }

    func applyTheme(_ theme: MewtyTheme, indicatorStyle: TabStatusIndicatorStyle) {
        self.theme = theme
        self.indicatorStyle = indicatorStyle
        performAppearanceUpdate()
    }

    func setSelected(_ selected: Bool) {
        guard isSelected != selected else { return }
        isSelected = selected
        performAppearanceUpdate()
    }

    override func updateAppearance() {
        let isFinished = currentItem?.isFinished ?? false

        if isSelected || isPressed {
            layer?.backgroundColor = theme.tabActiveBackground.cgColor
            titleField.textColor = theme.tabActiveForeground.nsColor
            subtitleField.textColor = theme.tabActiveForeground.withAlpha(0.62).nsColor
            shortcutField.textColor = theme.tabActiveForeground.withAlpha(0.58).nsColor
            iconView.contentTintColor = theme.accent.nsColor
        } else if isHovered {
            layer?.backgroundColor = theme.tabHoverBackground.cgColor
            titleField.textColor = theme.foreground.withAlpha(0.92).nsColor
            subtitleField.textColor = theme.secondary.nsColor
            shortcutField.textColor = theme.tertiary.nsColor
            iconView.contentTintColor = theme.secondary.nsColor
        } else {
            layer?.backgroundColor = NSColor.clear.cgColor
            titleField.textColor = theme.foreground.withAlpha(isFinished ? 0.62 : 0.88).nsColor
            subtitleField.textColor = theme.tertiary.nsColor
            shortcutField.textColor = theme.tertiary.withAlpha(0.85).nsColor
            iconView.contentTintColor = theme.secondary.withAlpha(0.82).nsColor
        }

        if let item = currentItem, let status = item.status {
            let isBreathing: Bool
            let dotColor: NSColor
            let glowOpacity: Float
            let glowRadius: CGFloat
            if item.category == .tab, let agentKind = item.agentKind {
                dotColor = theme.statusColor(for: status, agentKind: agentKind)
                isBreathing = (status == .running)
                if indicatorStyle == .glowDot {
                    switch status {
                    case .waitingInput: (glowOpacity, glowRadius) = (0.80, 3.2)
                    case .running: (glowOpacity, glowRadius) = (0.65, 2.8)
                    case .idle: (glowOpacity, glowRadius) = (agentKind == .shell ? 0 : 0.25, agentKind == .shell ? 0 : 1.8)
                    }
                } else {
                    (glowOpacity, glowRadius) = (0, 0)
                }
            } else {
                dotColor = theme.subagentDotColor(
                    isFinished: item.isFinished,
                    isError: item.isError,
                    status: status
                ).nsColor
                isBreathing = !item.isFinished && !item.isError && status == .running
                if indicatorStyle == .glowDot {
                    if item.isError || (!item.isFinished && status == .waitingInput) {
                        (glowOpacity, glowRadius) = (0.80, 3.2)
                    } else if isBreathing {
                        (glowOpacity, glowRadius) = (0.65, 2.8)
                    } else {
                        (glowOpacity, glowRadius) = (0, 0)
                    }
                } else {
                    (glowOpacity, glowRadius) = (0, 0)
                }
            }
            dotView.configure(
                color: dotColor,
                glowOpacity: glowOpacity,
                glowRadius: glowRadius,
                breathing: isBreathing
            )
        }
    }
}

// MARK: - QuickSwitcherPanel Controller (⌘⇧P Command Palette & Quick Switcher)

/// Minimalist borderless floating `NSPanel` combining Ghostty's Command Palette (`⌘⇧P`)
/// with Mewty's multi-agent Tab / Subagent Quick Switcher and direct Agent launcher.
@MainActor
public final class QuickSwitcherPanel: NSObject, NSTextFieldDelegate, NSWindowDelegate {
    private static let panelWidth: CGFloat = 540
    private static let maxResultsHeight: CGFloat = 310

    public var onSelectAction: ((QuickSwitcherAction) -> Void)?
    public var onDismiss: (() -> Void)?

    public var isVisible: Bool {
        panel.isVisible
    }

    var panelFrameForTesting: NSRect {
        panel.frame
    }

    public private(set) var filteredItems: [QuickSwitcherItem] = []
    public private(set) var selectedIndex: Int = 0

    private let panel: PaletteFloatingPanel
    private let backdrop = NSVisualEffectView()
    private let tintOverlay = NSView()
    private let searchIcon = NSImageView()
    private let searchField = NSTextField()
    private let topDivider = NSView()
    private let scrollView = NSScrollView()
    private let documentView = FlippedView()
    private let resultsStack = NSStackView()
    private let emptyLabel = NSTextField(labelWithString: "No matching tabs, subagents, or commands")
    private let bottomDivider = NSView()
    private let footerLabel = NSTextField(labelWithString: "↑↓ Navigate   ↵ Open   ! Waiting   > Commands   Esc Close")

    private var catalog: [QuickSwitcherItem] = []
    private var rowPool: [QuickSwitcherRowView] = []
    private var theme: MewtyTheme
    private var displayPreferences: ChromeDisplayPreferences
    private var hasAppliedInitialTheme = false
    private var isDismissing = false
    private weak var parentWindow: NSWindow?

    public init(
        theme: MewtyTheme = ThemeManager.shared.activeTheme,
        displayPreferences: ChromeDisplayPreferences = .default
    ) {
        self.theme = theme
        self.displayPreferences = displayPreferences
        self.panel = PaletteFloatingPanel(
            contentRect: NSRect(x: 0, y: 0, width: Self.panelWidth, height: 390),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        super.init()
        setupPanel()
        applyTheme(theme)

        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleApplicationDidResignActive(_:)),
            name: NSApplication.didResignActiveNotification,
            object: nil
        )
    }

    deinit {
        NotificationCenter.default.removeObserver(self)
    }

    private func setupPanel() {
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.level = .floating
        panel.isMovable = false
        panel.hidesOnDeactivate = true
        panel.delegate = self
        panel.onUnhandledKeyEvent = { [weak self] event in
            self?.handleFallbackKeyEvent(event) ?? false
        }

        let root = NSView(frame: NSRect(x: 0, y: 0, width: Self.panelWidth, height: 390))
        root.wantsLayer = true
        root.layer?.cornerRadius = UIRadius.xl
        root.layer?.masksToBounds = true
        root.layer?.borderWidth = 1

        backdrop.blendingMode = .behindWindow
        backdrop.material = .popover
        backdrop.state = .active
        backdrop.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(backdrop)

        tintOverlay.wantsLayer = true
        tintOverlay.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(tintOverlay)

        let searchCfg = NSImage.SymbolConfiguration(pointSize: 14, weight: .medium)
        searchIcon.image = NSImage(systemSymbolName: "magnifyingglass", accessibilityDescription: "Search")?
            .withSymbolConfiguration(searchCfg)
        searchIcon.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(searchIcon)

        searchField.isBordered = false
        searchField.drawsBackground = false
        searchField.focusRingType = .none
        searchField.font = UITypography.searchInput
        searchField.delegate = self
        searchField.setAccessibilityLabel("Quick switcher search")
        searchField.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(searchField)

        topDivider.wantsLayer = true
        topDivider.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(topDivider)

        scrollView.drawsBackground = false
        scrollView.hasVerticalScroller = true
        scrollView.hasHorizontalScroller = false
        scrollView.autohidesScrollers = true
        scrollView.borderType = .noBorder
        scrollView.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(scrollView)

        documentView.translatesAutoresizingMaskIntoConstraints = false
        scrollView.documentView = documentView

        resultsStack.orientation = .vertical
        resultsStack.alignment = .leading
        resultsStack.detachesHiddenViews = true
        resultsStack.spacing = UISpacing.xxs
        resultsStack.translatesAutoresizingMaskIntoConstraints = false
        documentView.addSubview(resultsStack)

        emptyLabel.font = UITypography.compactRowTitle
        emptyLabel.alignment = .center
        emptyLabel.isHidden = true
        emptyLabel.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(emptyLabel)

        bottomDivider.wantsLayer = true
        bottomDivider.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(bottomDivider)

        footerLabel.font = UITypography.compactRowSubtitle
        footerLabel.alignment = .center
        footerLabel.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(footerLabel)

        NSLayoutConstraint.activate([
            backdrop.topAnchor.constraint(equalTo: root.topAnchor),
            backdrop.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            backdrop.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            backdrop.bottomAnchor.constraint(equalTo: root.bottomAnchor),

            tintOverlay.topAnchor.constraint(equalTo: root.topAnchor),
            tintOverlay.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            tintOverlay.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            tintOverlay.bottomAnchor.constraint(equalTo: root.bottomAnchor),

            searchIcon.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 16),
            searchIcon.topAnchor.constraint(equalTo: root.topAnchor, constant: 16),
            searchIcon.widthAnchor.constraint(equalToConstant: 16),
            searchIcon.heightAnchor.constraint(equalToConstant: 16),

            searchField.leadingAnchor.constraint(equalTo: searchIcon.trailingAnchor, constant: 10),
            searchField.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -16),
            searchField.centerYAnchor.constraint(equalTo: searchIcon.centerYAnchor),

            topDivider.topAnchor.constraint(equalTo: root.topAnchor, constant: 48),
            topDivider.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            topDivider.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            topDivider.heightAnchor.constraint(equalToConstant: 1),

            scrollView.topAnchor.constraint(equalTo: topDivider.bottomAnchor, constant: 6),
            scrollView.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            scrollView.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            scrollView.bottomAnchor.constraint(equalTo: bottomDivider.topAnchor, constant: -6),

            documentView.topAnchor.constraint(equalTo: scrollView.contentView.topAnchor),
            documentView.leadingAnchor.constraint(equalTo: scrollView.contentView.leadingAnchor),
            documentView.trailingAnchor.constraint(equalTo: scrollView.contentView.trailingAnchor),

            resultsStack.topAnchor.constraint(equalTo: documentView.topAnchor),
            resultsStack.leadingAnchor.constraint(equalTo: documentView.leadingAnchor, constant: 8),
            resultsStack.trailingAnchor.constraint(equalTo: documentView.trailingAnchor, constant: -8),
            resultsStack.bottomAnchor.constraint(equalTo: documentView.bottomAnchor),

            emptyLabel.centerXAnchor.constraint(equalTo: scrollView.centerXAnchor),
            emptyLabel.centerYAnchor.constraint(equalTo: scrollView.centerYAnchor),

            bottomDivider.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            bottomDivider.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            bottomDivider.bottomAnchor.constraint(equalTo: root.bottomAnchor, constant: -26),
            bottomDivider.heightAnchor.constraint(equalToConstant: 1),

            footerLabel.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 12),
            footerLabel.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -12),
            footerLabel.bottomAnchor.constraint(equalTo: root.bottomAnchor, constant: -6),
        ])

        panel.contentView = root
    }

    public func applyTheme(_ theme: MewtyTheme) {
        guard !hasAppliedInitialTheme || self.theme != theme else { return }
        hasAppliedInitialTheme = true
        self.theme = theme
        panel.appearance = NSAppearance(named: theme.isDark ? .darkAqua : .aqua)

        CATransaction.withoutActions {
            panel.contentView?.layer?.borderColor = theme.panelBorder.cgColor
            tintOverlay.layer?.backgroundColor = theme.panelBackground.withAlpha(theme.isDark ? 0.86 : 0.90).cgColor
            topDivider.layer?.backgroundColor = theme.panelBorder.cgColor
            bottomDivider.layer?.backgroundColor = theme.panelBorder.cgColor

            searchIcon.contentTintColor = theme.secondary.nsColor
            searchField.font = UITypography.searchInput
            searchField.textColor = theme.foreground.nsColor
            searchField.placeholderAttributedString = NSAttributedString(
                string: "Switch tabs, subagents, launch agents, or run commands…",
                attributes: [
                    .font: UITypography.searchInput,
                    .foregroundColor: theme.tertiary.nsColor,
                ]
            )
            emptyLabel.textColor = theme.tertiary.nsColor
            footerLabel.textColor = theme.tertiary.nsColor
        }

        for row in rowPool {
            row.applyTheme(theme, indicatorStyle: displayPreferences.statusIndicatorStyle)
        }
    }

    public func applyDisplayPreferences(_ preferences: ChromeDisplayPreferences) {
        guard displayPreferences != preferences else { return }
        displayPreferences = preferences
        for row in rowPool {
            row.applyTheme(theme, indicatorStyle: preferences.statusIndicatorStyle)
        }
    }

    /// Refreshes the open palette's item list in place when tabs/subagents change underneath it.
    public func refreshCatalog(snapshots: [TabSnapshot], defaultAgent: AgentKind = .claude) {
        guard isVisible else { return }
        let previouslySelectedID = filteredItems.indices.contains(selectedIndex)
            ? filteredItems[selectedIndex].id
            : nil
        catalog = QuickSwitcherSearchEngine.buildCatalog(
            snapshots: snapshots,
            defaultAgent: defaultAgent
        )
        filteredItems = QuickSwitcherSearchEngine.filter(items: catalog, query: searchField.stringValue)
        if let previouslySelectedID,
           let preservedIdx = filteredItems.firstIndex(where: { $0.id == previouslySelectedID })
        {
            selectedIndex = preservedIdx
        } else {
            selectedIndex = 0
        }
        syncRows()
        resizePanelHeightForCurrentResults()
    }

    /// Toggles the Command Palette open or closed relative to `parentWindow`.
    public func toggle(
        in parentWindow: NSWindow,
        snapshots: [TabSnapshot],
        activeTheme: MewtyTheme,
        defaultAgent: AgentKind = .claude
    ) {
        if isVisible {
            dismiss(restoreParentFocus: true)
            return
        }
        present(
            snapshots: snapshots,
            defaultAgent: defaultAgent,
            theme: activeTheme,
            in: parentWindow
        )
    }

    /// Presents (or refreshes) the Command Palette centered in the upper third of `parentWindow`.
    public func present(
        snapshots: [TabSnapshot],
        defaultAgent: AgentKind = .claude,
        theme: MewtyTheme,
        in parentWindow: NSWindow,
        initialQuery: String = ""
    ) {
        self.parentWindow = parentWindow
        applyTheme(theme)
        catalog = QuickSwitcherSearchEngine.buildCatalog(
            snapshots: snapshots,
            defaultAgent: defaultAgent
        )
        searchField.stringValue = initialQuery
        applyQuery(initialQuery)

        let pFrame = parentWindow.frame
        let height = desiredPanelHeight()
        let rawOrigin = NSPoint(
            x: round(pFrame.midX - Self.panelWidth / 2),
            y: round(pFrame.maxY - min(max(pFrame.height * 0.16, 72), 140) - height)
        )
        let clampedFrame = clampedPanelFrame(
            NSRect(origin: rawOrigin, size: NSSize(width: Self.panelWidth, height: height)),
            relativeTo: parentWindow
        )
        panel.setFrame(clampedFrame, display: true)

        if parentWindow.isVisible {
            if panel.parent !== parentWindow {
                panel.parent?.removeChildWindow(panel)
                parentWindow.addChildWindow(panel, ordered: .above)
            }
        } else if let existingParent = panel.parent {
            existingParent.removeChildWindow(panel)
        }

        panel.makeKeyAndOrderFront(nil)
        panel.makeFirstResponder(searchField)
        if let editor = searchField.currentEditor() {
            editor.selectedRange = NSRange(location: initialQuery.utf16.count, length: 0)
        }
    }

    /// Dismisses the floating palette. Only restores focus back to `parentWindow` and invokes
    /// `onDismiss` when `restoreParentFocus` is `true` so clicking Settings or switching apps
    /// never hijacks focus back to the main terminal window.
    public func dismiss(restoreParentFocus: Bool = true) {
        guard panel.isVisible, !isDismissing else { return }
        isDismissing = true
        defer { isDismissing = false }

        if let parent = panel.parent {
            parent.removeChildWindow(panel)
        }
        panel.orderOut(nil)

        if restoreParentFocus {
            parentWindow?.makeKey()
            onDismiss?()
        }
    }

    public func applyQuery(_ query: String) {
        filteredItems = QuickSwitcherSearchEngine.filter(items: catalog, query: query)
        selectedIndex = 0
        syncRows()
        resizePanelHeightForCurrentResults()
    }

    public func moveSelection(by delta: Int) {
        guard !filteredItems.isEmpty else { return }
        let count = filteredItems.count
        selectedIndex = (selectedIndex + delta % count + count) % count
        updateSelectionHighlight()
        scrollSelectedRowIntoView()
    }

    public func confirmSelection() {
        guard selectedIndex >= 0, selectedIndex < filteredItems.count else {
            dismiss(restoreParentFocus: true)
            return
        }
        let chosen = filteredItems[selectedIndex]
        activateItem(chosen)
    }

    // MARK: - NSTextFieldDelegate & Keyboard Navigation

    public func controlTextDidChange(_: Notification) {
        applyQuery(searchField.stringValue)
    }

    public func control(
        _: NSControl,
        textView: NSTextView,
        doCommandBy commandSelector: Selector
    ) -> Bool {
        if textView.hasMarkedText() {
            return false
        }
        switch commandSelector {
        case #selector(NSResponder.moveDown(_:)), #selector(NSResponder.insertTab(_:)):
            moveSelection(by: 1)
            return true
        case #selector(NSResponder.moveUp(_:)), #selector(NSResponder.insertBacktab(_:)):
            moveSelection(by: -1)
            return true
        case #selector(NSResponder.insertNewline(_:)):
            confirmSelection()
            return true
        case #selector(NSResponder.cancelOperation(_:)):
            dismiss(restoreParentFocus: true)
            return true
        default:
            return false
        }
    }

    private func handleFallbackKeyEvent(_ event: NSEvent) -> Bool {
        let mods = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        switch event.keyCode {
        case KeyCode.downArrow:
            moveSelection(by: 1)
            return true
        case KeyCode.upArrow:
            moveSelection(by: -1)
            return true
        case KeyCode.tab:
            guard mods.isDisjoint(with: [.command, .control, .option]) else { return false }
            moveSelection(by: mods.contains(.shift) ? -1 : 1)
            return true
        case KeyCode.escape:
            dismiss(restoreParentFocus: true)
            return true
        case let code where KeyCode.isReturn(code):
            confirmSelection()
            return true
        default:
            return false
        }
    }

    // MARK: - NSWindowDelegate & App Lifecycle

    public func windowDidResignKey(_: Notification) {
        dismiss(restoreParentFocus: false)
    }

    @objc private func handleApplicationDidResignActive(_: Notification) {
        dismiss(restoreParentFocus: false)
    }

    // MARK: - Pooled Row Rendering

    private func syncRows() {
        emptyLabel.isHidden = !filteredItems.isEmpty

        while rowPool.count < filteredItems.count {
            let row = QuickSwitcherRowView(theme: theme)
            row.onAction = { [weak self, weak row] in
                guard let item = row?.currentItem else { return }
                self?.activateItem(item)
            }
            resultsStack.addArrangedSubview(row)
            row.widthAnchor.constraint(equalTo: resultsStack.widthAnchor).isActive = true
            rowPool.append(row)
        }

        for (idx, item) in filteredItems.enumerated() {
            let row = rowPool[idx]
            row.configure(
                item: item,
                isSelected: idx == selectedIndex,
                theme: theme,
                indicatorStyle: displayPreferences.statusIndicatorStyle
            )
            if row.isHidden {
                row.isHidden = false
            }
        }

        if filteredItems.count < rowPool.count {
            let maxRetained = max(filteredItems.count, 24)
            if rowPool.count > maxRetained {
                let excess = rowPool[maxRetained...]
                for row in excess {
                    resultsStack.removeArrangedSubview(row)
                    row.removeFromSuperview()
                }
                rowPool.removeSubrange(maxRetained...)
            }
            for idx in filteredItems.count ..< rowPool.count {
                if !rowPool[idx].isHidden {
                    rowPool[idx].isHidden = true
                }
            }
        }

        scrollView.contentView.scroll(to: .zero)
        scrollView.reflectScrolledClipView(scrollView.contentView)
    }

    private func updateSelectionHighlight() {
        for idx in 0 ..< filteredItems.count where idx < rowPool.count {
            rowPool[idx].setSelected(idx == selectedIndex)
        }
    }

    private func scrollSelectedRowIntoView() {
        guard selectedIndex >= 0, selectedIndex < filteredItems.count, selectedIndex < rowPool.count else {
            return
        }
        let row = rowPool[selectedIndex]
        row.scrollToVisible(row.bounds)
    }

    private func activateItem(_ item: QuickSwitcherItem) {
        let keepsParentKey: Bool = switch item.action {
        case .runCommand(.openSettings), .runCommand(.openThemes):
            false
        default:
            true
        }
        // Dismiss without firing `onDismiss`, execute the chosen action BEFORE making
        // `parentWindow` key so `windowDidBecomeKey` lands on the newly selected tab
        // instead of clearing unread badges or focusing the previous tab first.
        dismiss(restoreParentFocus: false)
        onSelectAction?(item.action)
        if keepsParentKey {
            parentWindow?.makeKey()
        }
    }

    private func desiredPanelHeight() -> CGFloat {
        let chromeHeight: CGFloat = 48 + 12 + 27 // search bar + margins + footer
        guard !filteredItems.isEmpty else { return chromeHeight + 84 }
        let estimatedRows = filteredItems.reduce(into: CGFloat(0)) { total, item in
            let rowH: CGFloat = (item.subtitle?.isEmpty ?? true) ? 32 : 40
            total += rowH + UISpacing.xxs
        }
        let contentH = min(max(estimatedRows, 44), Self.maxResultsHeight)
        return chromeHeight + contentH
    }

    private func resizePanelHeightForCurrentResults() {
        guard panel.isVisible else { return }
        let newHeight = desiredPanelHeight()
        var frame = panel.frame
        let topY = frame.maxY
        frame.size.height = newHeight
        frame.origin.y = topY - newHeight
        panel.setFrame(clampedPanelFrame(frame, relativeTo: parentWindow), display: true)
    }

    private func clampedPanelFrame(_ desired: NSRect, relativeTo parent: NSWindow?) -> NSRect {
        guard let visible = (parent?.screen ?? NSScreen.main)?.visibleFrame else {
            return desired
        }
        let margin: CGFloat = 12
        var frame = desired
        let maxX = max(visible.minX + margin, visible.maxX - frame.width - margin)
        let maxY = max(visible.minY + margin, visible.maxY - frame.height - margin)
        frame.origin.x = min(max(frame.origin.x, visible.minX + margin), maxX)
        frame.origin.y = min(max(frame.origin.y, visible.minY + margin), maxY)
        return frame
    }
}
