import AppKit
import Foundation
import QuartzCore

/// Slim invisible click-through hover sensor along the right edge of the terminal viewport
/// so moving the cursor to the right edge also reveals the aligned right-sidebar toggle button.
@MainActor
private final class RightEdgeHoverSensorView: HoverTrackingView {
    var onHoverChanged: ((Bool) -> Void)?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        isInteractive = false
        tracksOutsideKeyWindow = true
    }

    override func hitTest(_: NSPoint) -> NSView? { nil }

    override func mouseEntered(with event: NSEvent) {
        super.mouseEntered(with: event)
        onHoverChanged?(true)
    }

    override func mouseExited(with event: NSEvent) {
        super.mouseExited(with: event)
        onHoverChanged?(false)
    }
}

/// Integrated minimal header bar across the top of the terminal stage:
/// - Exact same height & vertical centerline as macOS `.unifiedCompact` traffic lights.
/// - Displays the active tab / agent title + status dot.
/// - Hosts hover-revealed `Show Left Sidebar` (when left rail is collapsed) and
///   `Show Details Panel` (when right panel is hidden) controls aligned with traffic lights.
@MainActor
public final class StageHeaderView: WindowDragHeaderView {
    private struct HeaderSignature: Equatable {
        let displayTitle: String
        let workingDirectory: String
        let agentKind: AgentKind
        let status: AgentStatus
        let statusIndicatorStyle: TabStatusIndicatorStyle
    }

    public var onShowLeftSidebar: (() -> Void)?
    public var onToggleDetailsPanel: (() -> Void)?

    public private(set) var currentTitleText: String = ""
    var currentAgentSuffixForTesting: String? {
        agentSuffixLabel.isHidden ? nil : agentSuffixLabel.stringValue
    }

    private var theme: MewtyTheme
    private var displayPreferences: ChromeDisplayPreferences
    private var chromeLayout = WindowChromeMetrics.Layout()
    private var isLeftSidebarCollapsed = false
    private var isDetailsPanelVisible = false
    private var isHeaderHovered = false
    private var isRightEdgeHovered = false
    private var currentSnapshot: TabSnapshot?
    private var lastHeaderSignature: HeaderSignature?
    private var trackingArea: NSTrackingArea?

    private let showLeftSidebarButton: IconButton
    private let toggleDetailsButton: IconButton
    private let titleStack = NSStackView()
    private let statusDot = StatusDotView(diameter: 6)
    private let titleLabel = NSTextField(labelWithString: "")
    private let agentSuffixLabel = NSTextField(labelWithString: "")

    private var heightConstraint: NSLayoutConstraint?
    private var leftButtonLeadingConstraint: NSLayoutConstraint?
    private var leftButtonCenterYConstraint: NSLayoutConstraint?
    private var titleCenterYConstraint: NSLayoutConstraint?
    private var titleLeadingMinConstraint: NSLayoutConstraint?
    private var rightButtonCenterYConstraint: NSLayoutConstraint?

    public init(
        theme: MewtyTheme,
        displayPreferences: ChromeDisplayPreferences = .default
    ) {
        self.theme = theme
        self.displayPreferences = displayPreferences
        self.showLeftSidebarButton = IconButton(
            symbolName: "sidebar.left",
            accessibilityDescription: "Show Sidebar",
            theme: theme
        )
        self.toggleDetailsButton = IconButton(
            symbolName: "sidebar.right",
            accessibilityDescription: "Toggle Details Panel",
            theme: theme
        )
        super.init(frame: .zero)
        setup()
        applyTheme(theme)
    }

    @available(*, unavailable)
    public required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    private func setup() {
        wantsLayer = true
        translatesAutoresizingMaskIntoConstraints = false
        setAccessibilityIdentifier("stageHeader.container")

        showLeftSidebarButton.setAccessibilityIdentifier("stageHeader.leftSidebarButton")
        showLeftSidebarButton.toolTip = "Show Sidebar (⌘\\)"
        showLeftSidebarButton.isHidden = true
        showLeftSidebarButton.alphaValue = 0
        showLeftSidebarButton.onClick = { [weak self] in
            self?.onShowLeftSidebar?()
        }
        addSubview(showLeftSidebarButton)

        toggleDetailsButton.setAccessibilityIdentifier("stageHeader.rightSidebarButton")
        toggleDetailsButton.toolTip = "Show Details Panel (⌘⇧R)"
        toggleDetailsButton.alphaValue = 0
        toggleDetailsButton.onClick = { [weak self] in
            self?.onToggleDetailsPanel?()
        }
        addSubview(toggleDetailsButton)

        statusDot.setAccessibilityIdentifier("stageHeader.statusDot")

        titleLabel.font = UITypography.panelHeader
        titleLabel.lineBreakMode = .byTruncatingTail
        titleLabel.maximumNumberOfLines = 1
        titleLabel.allowsDefaultTighteningForTruncation = true
        titleLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        titleLabel.translatesAutoresizingMaskIntoConstraints = false
        titleLabel.setAccessibilityIdentifier("stageHeader.titleLabel")

        agentSuffixLabel.font = UITypography.caption
        agentSuffixLabel.lineBreakMode = .byClipping
        agentSuffixLabel.maximumNumberOfLines = 1
        agentSuffixLabel.setContentHuggingPriority(.required, for: .horizontal)
        agentSuffixLabel.setContentCompressionResistancePriority(.required, for: .horizontal)
        agentSuffixLabel.isHidden = true
        agentSuffixLabel.translatesAutoresizingMaskIntoConstraints = false

        titleStack.orientation = .horizontal
        titleStack.alignment = .centerY
        titleStack.spacing = 6
        titleStack.translatesAutoresizingMaskIntoConstraints = false
        titleStack.addArrangedSubview(statusDot)
        titleStack.addArrangedSubview(titleLabel)
        titleStack.addArrangedSubview(agentSuffixLabel)
        addSubview(titleStack)

        let height = heightAnchor.constraint(equalToConstant: chromeLayout.headerHeight)
        let leftLeading = showLeftSidebarButton.leadingAnchor.constraint(
            equalTo: leadingAnchor,
            constant: chromeLayout.trafficLightsMaxX + 10
        )
        let leftCenterY = showLeftSidebarButton.centerYAnchor.constraint(
            equalTo: topAnchor,
            constant: chromeLayout.trafficLightCenterY
        )
        let titleCenterY = titleStack.centerYAnchor.constraint(
            equalTo: topAnchor,
            constant: chromeLayout.trafficLightCenterY
        )
        let titleLeadingMin = titleStack.leadingAnchor.constraint(
            greaterThanOrEqualTo: leadingAnchor,
            constant: 16
        )
        let rightCenterY = toggleDetailsButton.centerYAnchor.constraint(
            equalTo: topAnchor,
            constant: chromeLayout.trafficLightCenterY
        )

        let titleCenterX = titleStack.centerXAnchor.constraint(equalTo: centerXAnchor)
        titleCenterX.priority = .defaultHigh

        heightConstraint = height
        leftButtonLeadingConstraint = leftLeading
        leftButtonCenterYConstraint = leftCenterY
        titleCenterYConstraint = titleCenterY
        titleLeadingMinConstraint = titleLeadingMin
        rightButtonCenterYConstraint = rightCenterY

        NSLayoutConstraint.activate([
            height,

            leftLeading,
            leftCenterY,

            titleCenterX,
            titleCenterY,
            titleLeadingMin,
            titleStack.trailingAnchor.constraint(lessThanOrEqualTo: toggleDetailsButton.leadingAnchor, constant: -10),

            toggleDetailsButton.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -8),
            rightCenterY,
        ])
    }

    public func applyChromeLayout(_ layout: WindowChromeMetrics.Layout) {
        chromeLayout = layout
        heightConstraint?.constant = layout.headerHeight
        leftButtonLeadingConstraint?.constant = layout.trafficLightsMaxX + 10
        leftButtonCenterYConstraint?.constant = layout.trafficLightCenterY
        titleCenterYConstraint?.constant = layout.trafficLightCenterY
        rightButtonCenterYConstraint?.constant = layout.trafficLightCenterY
        updateTitleLeadingClearance()
    }

    public var leftSidebarButtonForTesting: NSView { showLeftSidebarButton }
    public var rightSidebarButtonForTesting: NSView { toggleDetailsButton }
    public var titleContainerForTesting: NSView { titleStack }

    public func setSidebarStates(leftCollapsed: Bool, detailsVisible: Bool) {
        isLeftSidebarCollapsed = leftCollapsed
        isDetailsPanelVisible = detailsVisible
        showLeftSidebarButton.isHidden = !leftCollapsed
        toggleDetailsButton.isHidden = detailsVisible
        if detailsVisible {
            isRightEdgeHovered = false
        }
        updateTitleLeadingClearance()
        updateButtonVisibility(animated: false)
    }

    public func setRightEdgeHovered(_ hovered: Bool) {
        guard isRightEdgeHovered != hovered else { return }
        isRightEdgeHovered = hovered
        updateButtonVisibility(animated: true)
    }

    public func applyDisplayPreferences(_ preferences: ChromeDisplayPreferences) {
        guard displayPreferences != preferences else { return }
        let previous = displayPreferences
        displayPreferences = preferences

        if previous.statusIndicatorStyle != preferences.statusIndicatorStyle,
           let snapshot = currentSnapshot
        {
            lastHeaderSignature = nil
            applyStatusStyle(for: snapshot)
        }
    }

    public func update(snapshot: TabSnapshot?) {
        currentSnapshot = snapshot
        guard let snapshot else {
            lastHeaderSignature = nil
            currentTitleText = "Mewty"
            titleLabel.stringValue = currentTitleText
            agentSuffixLabel.isHidden = true
            statusDot.isHidden = true
            toolTip = nil
            return
        }

        let signature = HeaderSignature(
            displayTitle: snapshot.displayTitle,
            workingDirectory: snapshot.workingDirectory,
            agentKind: snapshot.agentKind,
            status: snapshot.status,
            statusIndicatorStyle: displayPreferences.statusIndicatorStyle
        )
        guard signature != lastHeaderSignature else { return }
        lastHeaderSignature = signature

        statusDot.isHidden = false
        currentTitleText = snapshot.displayTitle
        titleLabel.stringValue = snapshot.displayTitle

        // Whole-word check so project names like `api` or `pipeline` do not suppress `· pi`.
        let lowerTitle = snapshot.displayTitle.lowercased()
        let agentWord = snapshot.agentKind.displayName.lowercased()
        let titleMentionsAgent = StringSanitizers.containsPhrase(agentWord, inLowercased: lowerTitle)
        let showSeparateAgentTag = snapshot.agentKind != .shell && !titleMentionsAgent
        if showSeparateAgentTag {
            agentSuffixLabel.stringValue = "· \(snapshot.agentKind.displayName)"
            agentSuffixLabel.isHidden = false
        } else {
            agentSuffixLabel.stringValue = ""
            agentSuffixLabel.isHidden = true
        }

        toolTip = "\(snapshot.displayTitle) — \(snapshot.workingDirectory)"
        applyStatusStyle(for: snapshot)
    }

    public func applyTheme(_ theme: MewtyTheme) {
        self.theme = theme

        CATransaction.withoutActions {
            layer?.backgroundColor = theme.terminalBackground.cgColor
            titleLabel.textColor = theme.foreground.withAlpha(0.84).nsColor
            agentSuffixLabel.textColor = theme.tertiary.nsColor
        }

        showLeftSidebarButton.applyTheme(theme)
        toggleDetailsButton.applyTheme(theme)

        if let snapshot = currentSnapshot {
            applyStatusStyle(for: snapshot)
        }
    }

    private func applyStatusStyle(for snapshot: TabSnapshot) {
        statusDot.configure(
            status: snapshot.status,
            theme: theme,
            indicatorStyle: displayPreferences.statusIndicatorStyle,
            hasUnreadNotification: false,
            isActiveTab: true,
            agentKind: snapshot.agentKind
        )
    }

    private func updateTitleLeadingClearance() {
        let minLeading: CGFloat = isLeftSidebarCollapsed
            ? (chromeLayout.trafficLightsMaxX + 10 + 24 + 10)
            : 16
        titleLeadingMinConstraint?.constant = minLeading
    }

    private func updateButtonVisibility(animated: Bool) {
        let showLeftAlpha: CGFloat = (isLeftSidebarCollapsed && isHeaderHovered) ? 1.0 : 0.0
        let showRightAlpha: CGFloat = (!isDetailsPanelVisible && (isHeaderHovered || isRightEdgeHovered)) ? 1.0 : 0.0

        if animated {
            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = MotionTokens.hoverRevealDuration
                showLeftSidebarButton.animator().alphaValue = showLeftAlpha
                toggleDetailsButton.animator().alphaValue = showRightAlpha
            }
        } else {
            showLeftSidebarButton.alphaValue = showLeftAlpha
            toggleDetailsButton.alphaValue = showRightAlpha
        }
    }

    public override func viewWillMove(toWindow newWindow: NSWindow?) {
        super.viewWillMove(toWindow: newWindow)
        if newWindow == nil {
            removeHoverTrackingArea(&trackingArea)
            if isHeaderHovered {
                isHeaderHovered = false
                updateButtonVisibility(animated: false)
            }
        }
    }

    public override func updateTrackingAreas() {
        super.updateTrackingAreas()
        let inside = reinstallHoverTrackingArea(existing: &trackingArea)
        if isHeaderHovered != inside {
            isHeaderHovered = inside
            updateButtonVisibility(animated: false)
        }
    }

    public override func mouseEntered(with _: NSEvent) {
        guard !isHeaderHovered else { return }
        isHeaderHovered = true
        updateButtonVisibility(animated: true)
    }

    public override func mouseExited(with _: NSEvent) {
        guard isHeaderHovered else { return }
        isHeaderHovered = false
        updateButtonVisibility(animated: true)
    }
}

/// Pure AppKit host keeping every open tab's `MewtyTerminalView` attached to the window
/// hierarchy so `libghostty` keeps draining background PTY I/O, while pausing Metal
/// rendering (`setSurfaceVisible(false)`) on all hidden tabs.
@MainActor
public final class TerminalStageView: NSView {
    public let headerView: StageHeaderView

    /// Optional external focus guard (e.g. `DetailsPanelView.isFilterFieldFocused`) preventing
    /// window activation from yanking focus out of an active search/text input.
    public var shouldPreserveExternalFocus: (() -> Bool)?

    private let terminalHostView = NSView()
    private let rightEdgeHoverSensor = RightEdgeHoverSensorView()

    private var mountedViews: [UUID: MewtyTerminalView] = [:]
    private var activeTabID: UUID?
    private var currentTheme: MewtyTheme?
    private var displayPreferences: ChromeDisplayPreferences
    private weak var observedWindow: NSWindow?
    public private(set) var isWindowOccluded: Bool = false

    public init(
        frame frameRect: NSRect = .zero,
        theme: MewtyTheme = ThemeManager.shared.activeTheme,
        displayPreferences: ChromeDisplayPreferences = .default
    ) {
        self.displayPreferences = displayPreferences
        self.headerView = StageHeaderView(theme: theme, displayPreferences: displayPreferences)
        super.init(frame: frameRect)
        wantsLayer = true
        setAccessibilityIdentifier("terminalStage.container")
        setupHierarchy()
    }

    @available(*, unavailable)
    public required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    deinit {
        NotificationCenter.default.removeObserver(self)
    }

    private func setupHierarchy() {
        addSubview(headerView)

        terminalHostView.wantsLayer = true
        terminalHostView.translatesAutoresizingMaskIntoConstraints = false
        terminalHostView.setAccessibilityIdentifier("terminalStage.terminalHostView")
        addSubview(terminalHostView)

        rightEdgeHoverSensor.translatesAutoresizingMaskIntoConstraints = false
        rightEdgeHoverSensor.onHoverChanged = { [weak self] hovered in
            self?.headerView.setRightEdgeHovered(hovered)
        }
        addSubview(rightEdgeHoverSensor)

        NSLayoutConstraint.activate([
            headerView.topAnchor.constraint(equalTo: topAnchor),
            headerView.leadingAnchor.constraint(equalTo: leadingAnchor),
            headerView.trailingAnchor.constraint(equalTo: trailingAnchor),

            terminalHostView.topAnchor.constraint(equalTo: headerView.bottomAnchor),
            terminalHostView.leadingAnchor.constraint(equalTo: leadingAnchor),
            terminalHostView.trailingAnchor.constraint(equalTo: trailingAnchor),
            terminalHostView.bottomAnchor.constraint(equalTo: bottomAnchor),

            rightEdgeHoverSensor.topAnchor.constraint(equalTo: headerView.bottomAnchor),
            rightEdgeHoverSensor.trailingAnchor.constraint(equalTo: trailingAnchor),
            rightEdgeHoverSensor.bottomAnchor.constraint(equalTo: bottomAnchor),
            rightEdgeHoverSensor.widthAnchor.constraint(equalToConstant: 18),
        ])
    }

    public func applyChromeLayout(_ layout: WindowChromeMetrics.Layout) {
        headerView.applyChromeLayout(layout)
    }

    public func setSidebarStates(leftCollapsed: Bool, detailsVisible: Bool) {
        headerView.setSidebarStates(leftCollapsed: leftCollapsed, detailsVisible: detailsVisible)
        rightEdgeHoverSensor.isHidden = detailsVisible
    }

    public func updateHeader(snapshot: TabSnapshot?) {
        headerView.update(snapshot: snapshot)
    }

    public func applyDisplayPreferences(_ preferences: ChromeDisplayPreferences) {
        guard displayPreferences != preferences else { return }
        displayPreferences = preferences
        headerView.applyDisplayPreferences(preferences)
    }

    public func applyTheme(_ theme: MewtyTheme) {
        guard currentTheme != theme else { return }
        currentTheme = theme
        headerView.applyTheme(theme)

        CATransaction.withoutActions {
            layer?.backgroundColor = theme.terminalBackground.cgColor
            terminalHostView.layer?.backgroundColor = theme.terminalBackground.cgColor
        }
    }

    public func sync(sessions: [TerminalSession], activeID: UUID?) {
        let validIDs = Set(sessions.map(\.id))
        let mountedSetMatches = (mountedViews.count == validIDs.count)
            && validIDs.allSatisfy { mountedViews[$0] != nil }

        if activeTabID == activeID && mountedSetMatches {
            return
        }

        let previousActiveID = activeTabID
        let activeWasAlreadyMounted = activeID.flatMap { mountedViews[$0] } != nil
        let activeSelectionChanged = (previousActiveID != activeID) || (activeID != nil && !activeWasAlreadyMounted)

        for (id, view) in mountedViews where !validIDs.contains(id) {
            view.setSurfaceVisible(false)
            view.removeFromSuperview()
            mountedViews.removeValue(forKey: id)
        }

        for session in sessions where mountedViews[session.id] == nil {
            let terminalView = session.terminalView
            terminalView.translatesAutoresizingMaskIntoConstraints = false
            terminalView.isHidden = session.id != activeID
            terminalHostView.addSubview(terminalView)

            NSLayoutConstraint.activate([
                terminalView.topAnchor.constraint(equalTo: terminalHostView.topAnchor),
                terminalView.leadingAnchor.constraint(equalTo: terminalHostView.leadingAnchor),
                terminalView.trailingAnchor.constraint(equalTo: terminalHostView.trailingAnchor),
                terminalView.bottomAnchor.constraint(equalTo: terminalHostView.bottomAnchor),
            ])

            mountedViews[session.id] = terminalView
        }

        activeTabID = activeID
        guard activeSelectionChanged else { return }

        for (id, view) in mountedViews where id != activeID {
            if window?.firstResponder === view {
                window?.makeFirstResponder(nil)
            }
            view.setSurfaceVisible(false)
            view.isHidden = true
        }

        if let activeID, let activeView = mountedViews[activeID] {
            activeView.isHidden = false
            activeView.setSurfaceVisible(!isWindowOccluded)
            layoutSubtreeIfNeeded()
            if !isWindowOccluded {
                activeView.fitToSize()
                if window?.isKeyWindow == true && shouldFocusTerminalOnWindowActivation() {
                    activeView.focusTerminal()
                }
            }
        }
    }

    public func setWindowOccluded(_ occluded: Bool) {
        guard isWindowOccluded != occluded else { return }
        isWindowOccluded = occluded
        guard let activeTabID, let activeView = mountedViews[activeTabID] else { return }
        if occluded {
            activeView.setSurfaceVisible(false)
        } else {
            activeView.setSurfaceVisible(true)
            activeView.fitToSize()
        }
    }

    public func focusActiveTerminal() {
        guard let activeTabID, let activeView = mountedViews[activeTabID] else { return }
        activeView.focusTerminal()
    }

    public override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if let previousWindow = observedWindow, previousWindow !== window {
            NotificationCenter.default.removeObserver(
                self,
                name: NSWindow.didBecomeKeyNotification,
                object: previousWindow
            )
            observedWindow = nil
        }

        guard let window else { return }
        if observedWindow !== window {
            NotificationCenter.default.addObserver(
                self,
                selector: #selector(handleWindowDidBecomeKey(_:)),
                name: NSWindow.didBecomeKeyNotification,
                object: window
            )
            observedWindow = window
        }

        DispatchQueue.main.async { [weak self] in
            guard let self,
                  self.window?.isKeyWindow == true,
                  self.window?.attachedSheet == nil,
                  self.shouldFocusTerminalOnWindowActivation()
            else { return }
            self.focusActiveTerminal()
        }
    }

    @objc private func handleWindowDidBecomeKey(_ notification: Notification) {
        guard let window, notification.object as? NSWindow === window else { return }
        guard shouldFocusTerminalOnWindowActivation() else { return }
        focusActiveTerminal()
    }

    private func shouldFocusTerminalOnWindowActivation() -> Bool {
        guard let window else { return false }
        if shouldPreserveExternalFocus?() == true {
            return false
        }
        if let responder = window.firstResponder,
           responder is NSTextView || responder is NSTextField
        {
            return false
        }
        return true
    }
}
