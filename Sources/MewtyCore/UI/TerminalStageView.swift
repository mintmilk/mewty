import AppKit
import Foundation

@MainActor
private final class ClickThroughOverlayHostView: NSView {
    override var isOpaque: Bool { false }
    override func hitTest(_: NSPoint) -> NSView? { nil }
}

/// Slim invisible click-through hover sensor along the right edge of the terminal viewport
/// so moving the cursor to the right edge also reveals the aligned right-sidebar toggle button.
@MainActor
private final class RightEdgeHoverSensorView: NSView {
    var onHoverChanged: ((Bool) -> Void)?
    private var trackingArea: NSTrackingArea?

    override func hitTest(_: NSPoint) -> NSView? { nil }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let trackingArea { removeTrackingArea(trackingArea) }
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
        onHoverChanged?(true)
    }

    override func mouseExited(with _: NSEvent) {
        onHoverChanged?(false)
    }
}

/// Integrated minimal Otty-style header bar across the top of the terminal stage:
/// - Exact same height & vertical centerline as macOS official `.unifiedCompact` traffic lights.
/// - Displays the active tab / agent title (synced live with agent-returned OSC 0/2 titles) + status dot.
/// - Hosts the hover-revealed `Show Left Sidebar` button (when left rail is collapsed) and
///   `Show Details Panel` button (when right panel is hidden), both pixel-aligned with the traffic lights.
/// - Supports window dragging and double-click zoom.
@MainActor
public final class StageHeaderView: NSView {
    public var onShowLeftSidebar: (() -> Void)?
    public var onToggleDetailsPanel: (() -> Void)?

    public private(set) var currentTitleText: String = ""

    private var theme: MewtyTheme
    private var chromeLayout = WindowChromeMetrics.Layout()
    private var isLeftSidebarCollapsed = false
    private var isDetailsPanelVisible = false
    private var isHeaderHovered = false
    private var isRightEdgeHovered = false
    private var currentSnapshot: TabSnapshot?
    private var trackingArea: NSTrackingArea?

    private let showLeftSidebarButton: OttyIconButton
    private let toggleDetailsButton: OttyIconButton
    private let titleStack = NSStackView()
    private let statusDot = NSView()
    private let titleLabel = NSTextField(labelWithString: "")
    private let agentSuffixLabel = NSTextField(labelWithString: "")
    private let bottomDivider = NSView()

    private var heightConstraint: NSLayoutConstraint?
    private var leftButtonLeadingConstraint: NSLayoutConstraint?
    private var leftButtonCenterYConstraint: NSLayoutConstraint?
    private var titleCenterYConstraint: NSLayoutConstraint?
    private var titleLeadingMinConstraint: NSLayoutConstraint?
    private var rightButtonCenterYConstraint: NSLayoutConstraint?

    public override var mouseDownCanMoveWindow: Bool { true }

    public init(theme: MewtyTheme) {
        self.theme = theme
        self.showLeftSidebarButton = OttyIconButton(
            symbolName: "sidebar.left",
            accessibilityDescription: "Show Sidebar",
            theme: theme
        )
        self.toggleDetailsButton = OttyIconButton(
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

        showLeftSidebarButton.toolTip = "Show Sidebar (⌘\\)"
        showLeftSidebarButton.isHidden = true
        showLeftSidebarButton.alphaValue = 0
        showLeftSidebarButton.onClick = { [weak self] in
            self?.onShowLeftSidebar?()
        }
        addSubview(showLeftSidebarButton)

        toggleDetailsButton.toolTip = "Show Details Panel (⌘⇧R)"
        toggleDetailsButton.alphaValue = 0
        toggleDetailsButton.onClick = { [weak self] in
            self?.onToggleDetailsPanel?()
        }
        addSubview(toggleDetailsButton)

        statusDot.wantsLayer = true
        statusDot.layer?.cornerRadius = 3
        statusDot.layer?.masksToBounds = false
        statusDot.translatesAutoresizingMaskIntoConstraints = false

        titleLabel.font = NSFont.systemFont(ofSize: 12.5, weight: .medium)
        titleLabel.lineBreakMode = .byTruncatingTail
        titleLabel.maximumNumberOfLines = 1
        titleLabel.allowsDefaultTighteningForTruncation = true
        titleLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        titleLabel.translatesAutoresizingMaskIntoConstraints = false

        agentSuffixLabel.font = NSFont.systemFont(ofSize: 11.5, weight: .regular)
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

        bottomDivider.wantsLayer = true
        bottomDivider.translatesAutoresizingMaskIntoConstraints = false
        addSubview(bottomDivider)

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

            statusDot.widthAnchor.constraint(equalToConstant: 6),
            statusDot.heightAnchor.constraint(equalToConstant: 6),

            titleCenterX,
            titleCenterY,
            titleLeadingMin,
            titleStack.trailingAnchor.constraint(lessThanOrEqualTo: toggleDetailsButton.leadingAnchor, constant: -10),

            toggleDetailsButton.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -8),
            rightCenterY,

            bottomDivider.leadingAnchor.constraint(equalTo: leadingAnchor),
            bottomDivider.trailingAnchor.constraint(equalTo: trailingAnchor),
            bottomDivider.bottomAnchor.constraint(equalTo: bottomAnchor),
            bottomDivider.heightAnchor.constraint(equalToConstant: 1),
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

    /// Exposes header subviews for exact pixel-alignment verification against macOS traffic lights.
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

    public func update(snapshot: TabSnapshot?) {
        currentSnapshot = snapshot
        guard let snapshot else {
            currentTitleText = "Mewty"
            titleLabel.stringValue = currentTitleText
            agentSuffixLabel.isHidden = true
            statusDot.isHidden = true
            toolTip = nil
            return
        }

        statusDot.isHidden = false
        currentTitleText = snapshot.displayTitle
        titleLabel.stringValue = snapshot.displayTitle

        // Show subtle `· agent` tag when displaying a custom agent-returned title that does not
        // already contain the agent name (e.g. `Fix sidebar layout · claude`).
        let showSeparateAgentTag = snapshot.agentKind != .shell
            && !snapshot.displayTitle.lowercased().contains(snapshot.agentKind.displayName.lowercased())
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

    public func applyTheme(_ theme: MewtyTheme, opacityPercent: Int = 100) {
        self.theme = theme
        let isCard = theme.container.isCard
        let customOpacityActive = opacityPercent < 100 && !theme.terminalBackgroundIsTransparent

        if isCard || theme.windowMaterial.isTranslucent || theme.terminalBackgroundIsTransparent || customOpacityActive {
            layer?.backgroundColor = NSColor.clear.cgColor
        } else {
            layer?.backgroundColor = theme.terminalBackground.cgColor
        }

        // Whisper-thin divider matching DetailsPanelView's top hairline on flush themes;
        // hidden on Floating Card themes where the card floats cleanly below the transparent titlebar.
        bottomDivider.isHidden = isCard
        bottomDivider.layer?.backgroundColor = (theme.detailsDividerColor ?? theme.panelBorder)
            .withAlpha(theme.isDark ? 0.55 : 0.75)
            .cgColor

        titleLabel.textColor = theme.foreground.withAlpha(0.84).nsColor
        agentSuffixLabel.textColor = theme.tertiary.nsColor
        showLeftSidebarButton.applyTheme(theme)
        toggleDetailsButton.applyTheme(theme)

        if let snapshot = currentSnapshot {
            applyStatusStyle(for: snapshot)
        }
    }

    private func applyStatusStyle(for snapshot: TabSnapshot) {
        let dotColor = theme.statusColor(for: snapshot.status)
        statusDot.layer?.backgroundColor = dotColor.cgColor

        let style = MewtySettings.shared.values.statusIndicatorStyle
        if style == .glowDot && (snapshot.status == .running || snapshot.status == .waitingInput) {
            statusDot.layer?.shadowColor = dotColor.cgColor
            statusDot.layer?.shadowOpacity = snapshot.status == .waitingInput ? 0.72 : 0.55
            statusDot.layer?.shadowRadius = 3.0
            statusDot.layer?.shadowOffset = .zero
        } else {
            statusDot.layer?.shadowOpacity = 0
            statusDot.layer?.shadowRadius = 0
        }
    }

    private func updateTitleLeadingClearance() {
        // When the left sidebar is collapsed, keep clear of traffic lights + Show Sidebar button.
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
                ctx.duration = 0.14
                showLeftSidebarButton.animator().alphaValue = showLeftAlpha
                toggleDetailsButton.animator().alphaValue = showRightAlpha
            }
        } else {
            showLeftSidebarButton.alphaValue = showLeftAlpha
            toggleDetailsButton.alphaValue = showRightAlpha
        }
    }

    public override func mouseDown(with event: NSEvent) {
        if event.clickCount == 2 {
            window?.zoom(nil)
        }
    }

    public override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let trackingArea { removeTrackingArea(trackingArea) }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        trackingArea = area
    }

    public override func mouseEntered(with _: NSEvent) {
        isHeaderHovered = true
        updateButtonVisibility(animated: true)
    }

    public override func mouseExited(with _: NSEvent) {
        isHeaderHovered = false
        updateButtonVisibility(animated: true)
    }
}

/// Pure AppKit host keeping every open tab's `MewtyTerminalView` attached to the window
/// hierarchy so `libghostty` keeps draining background PTY I/O, while pausing Metal
/// rendering (`setSurfaceVisible(false)`) on all hidden tabs.
///
/// Hosts:
/// - Top `StageHeaderView` (aligned to Apple's official traffic lights, displaying the active
///   tab/agent title and left/right sidebar toggle buttons)
/// - Dedicated non-Metal `overlayHostView` strictly above `terminalHostView` so grey inline
///   autocomplete ghost text composites cleanly on top of Ghostty's `CAMetalLayer`.
/// - Otty `[container]` card styling (e.g. `Floating Card` rounded shadowed viewport) and
///   transparent glass / background-opacity terminal surfaces.
@MainActor
public final class TerminalStageView: NSView {
    public let headerView: StageHeaderView

    private let cardShadowHost = NSView()
    private let cardClipHost = NSView()
    private let terminalHostView = NSView()
    private let overlayHostView = ClickThroughOverlayHostView()
    private let rightEdgeHoverSensor = RightEdgeHoverSensorView()

    private var cardTopConstraint: NSLayoutConstraint?
    private var cardLeadingConstraint: NSLayoutConstraint?
    private var cardTrailingConstraint: NSLayoutConstraint?
    private var cardBottomConstraint: NSLayoutConstraint?

    private var mountedViews: [UUID: MewtyTerminalView] = [:]
    private var activeTabID: UUID?
    private var currentTheme: MewtyTheme?
    public private(set) var isWindowOccluded: Bool = false

    public init(frame frameRect: NSRect = .zero, theme: MewtyTheme = ThemeManager.shared.activeTheme) {
        self.headerView = StageHeaderView(theme: theme)
        super.init(frame: frameRect)
        wantsLayer = true
        setupCardHierarchy()
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(windowDidBecomeKey(_:)),
            name: NSWindow.didBecomeKeyNotification,
            object: nil
        )
    }

    @available(*, unavailable)
    public required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    deinit {
        NotificationCenter.default.removeObserver(self)
    }

    private func setupCardHierarchy() {
        addSubview(headerView)

        cardShadowHost.wantsLayer = true
        cardShadowHost.layer?.masksToBounds = false
        cardShadowHost.translatesAutoresizingMaskIntoConstraints = false
        addSubview(cardShadowHost)

        cardClipHost.wantsLayer = true
        cardClipHost.layer?.masksToBounds = true
        cardClipHost.translatesAutoresizingMaskIntoConstraints = false
        cardShadowHost.addSubview(cardClipHost)

        terminalHostView.wantsLayer = true
        terminalHostView.translatesAutoresizingMaskIntoConstraints = false
        cardClipHost.addSubview(terminalHostView)

        overlayHostView.wantsLayer = true
        overlayHostView.layer?.backgroundColor = NSColor.clear.cgColor
        overlayHostView.translatesAutoresizingMaskIntoConstraints = false
        cardClipHost.addSubview(overlayHostView)

        rightEdgeHoverSensor.translatesAutoresizingMaskIntoConstraints = false
        rightEdgeHoverSensor.onHoverChanged = { [weak self] hovered in
            self?.headerView.setRightEdgeHovered(hovered)
        }
        addSubview(rightEdgeHoverSensor)

        let top = cardShadowHost.topAnchor.constraint(equalTo: headerView.bottomAnchor)
        let leading = cardShadowHost.leadingAnchor.constraint(equalTo: leadingAnchor)
        let trailing = cardShadowHost.trailingAnchor.constraint(equalTo: trailingAnchor)
        let bottom = cardShadowHost.bottomAnchor.constraint(equalTo: bottomAnchor)
        cardTopConstraint = top
        cardLeadingConstraint = leading
        cardTrailingConstraint = trailing
        cardBottomConstraint = bottom

        NSLayoutConstraint.activate([
            headerView.topAnchor.constraint(equalTo: topAnchor),
            headerView.leadingAnchor.constraint(equalTo: leadingAnchor),
            headerView.trailingAnchor.constraint(equalTo: trailingAnchor),

            top,
            leading,
            trailing,
            bottom,

            cardClipHost.topAnchor.constraint(equalTo: cardShadowHost.topAnchor),
            cardClipHost.leadingAnchor.constraint(equalTo: cardShadowHost.leadingAnchor),
            cardClipHost.trailingAnchor.constraint(equalTo: cardShadowHost.trailingAnchor),
            cardClipHost.bottomAnchor.constraint(equalTo: cardShadowHost.bottomAnchor),

            terminalHostView.topAnchor.constraint(equalTo: cardClipHost.topAnchor),
            terminalHostView.leadingAnchor.constraint(equalTo: cardClipHost.leadingAnchor),
            terminalHostView.trailingAnchor.constraint(equalTo: cardClipHost.trailingAnchor),
            terminalHostView.bottomAnchor.constraint(equalTo: cardClipHost.bottomAnchor),

            overlayHostView.topAnchor.constraint(equalTo: cardClipHost.topAnchor),
            overlayHostView.leadingAnchor.constraint(equalTo: cardClipHost.leadingAnchor),
            overlayHostView.trailingAnchor.constraint(equalTo: cardClipHost.trailingAnchor),
            overlayHostView.bottomAnchor.constraint(equalTo: cardClipHost.bottomAnchor),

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

    public func applyTheme(_ theme: MewtyTheme, opacityPercent: Int = 100) {
        currentTheme = theme

        let customOpacityActive = opacityPercent < 100 && !theme.terminalBackgroundIsTransparent
        let effectiveAlpha = Double(min(max(opacityPercent, 60), 100)) / 100.0

        // Stage backdrop: transparent when window carries vibrancy/glass or user reduced opacity;
        // solid window bg otherwise.
        if theme.windowMaterial.isTranslucent || customOpacityActive {
            layer?.backgroundColor = NSColor.clear.cgColor
        } else {
            layer?.backgroundColor = theme.windowBackground.cgColor
        }

        headerView.applyTheme(theme, opacityPercent: opacityPercent)

        let container = theme.container
        let isCard = container.isCard

        // Terminal container fill: MUST be clear when opacity < 100% so Ghostty's Metal
        // `background-opacity` actually renders translucency through the window!
        if theme.terminalBackgroundIsTransparent || customOpacityActive {
            cardClipHost.layer?.backgroundColor = NSColor.clear.cgColor
        } else if let explicitBg = container.background {
            cardClipHost.layer?.backgroundColor = explicitBg.cgColor
        } else {
            cardClipHost.layer?.backgroundColor = theme.terminalBackground.cgColor
        }

        cardClipHost.layer?.cornerRadius = isCard ? container.cornerRadius : 0
        if isCard, let border = container.borderColor, container.borderWidth > 0 {
            cardClipHost.layer?.borderWidth = container.borderWidth
            cardClipHost.layer?.borderColor = border.cgColor
        } else {
            cardClipHost.layer?.borderWidth = 0
            cardClipHost.layer?.borderColor = nil
        }

        // Shadow on outer host so inner corner clip never clips the shadow
        if isCard && container.hasShadow {
            cardShadowHost.layer?.cornerRadius = container.cornerRadius
            let baseShadowBg = container.background ?? theme.terminalBackground
            cardShadowHost.layer?.backgroundColor = customOpacityActive
                ? baseShadowBg.withAlpha(min(baseShadowBg.alpha, effectiveAlpha)).cgColor
                : baseShadowBg.cgColor
            cardShadowHost.layer?.shadowColor = NSColor.black.cgColor
            cardShadowHost.layer?.shadowOpacity = theme.isDark ? 0.36 : 0.14
            cardShadowHost.layer?.shadowRadius = 7
            cardShadowHost.layer?.shadowOffset = CGSize(width: 0, height: -2)
        } else {
            cardShadowHost.layer?.backgroundColor = NSColor.clear.cgColor
            cardShadowHost.layer?.shadowOpacity = 0
            cardShadowHost.layer?.shadowRadius = 0
        }

        applyContainerLayout()
    }

    private func applyContainerLayout() {
        let isCard = currentTheme?.container.isCard ?? false
        let margin = currentTheme?.container.margin ?? .zero
        // HeaderView already occupies the 40pt titlebar zone; card themes add gentle breathing room below it.
        let topOffset: CGFloat = isCard ? max(4, margin.top) : 0
        cardTopConstraint?.constant = topOffset
        cardLeadingConstraint?.constant = margin.left
        cardTrailingConstraint?.constant = -margin.right
        cardBottomConstraint?.constant = -margin.bottom
        needsLayout = true
    }

    public func sync(sessions: [TerminalSession], activeID: UUID?) {
        let validIDs = Set(sessions.map(\.id))

        for (id, view) in mountedViews where !validIDs.contains(id) {
            view.inlineSuggestionOverlay.hide()
            view.inlineSuggestionOverlay.removeFromSuperview()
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

            // Mount inline ghost suggestion overlay strictly above Metal in the sibling host.
            let overlay = terminalView.inlineSuggestionOverlay
            if overlay.superview !== overlayHostView {
                overlay.removeFromSuperview()
                overlayHostView.addSubview(overlay)
            }

            mountedViews[session.id] = terminalView
        }

        activeTabID = activeID

        for (id, view) in mountedViews where id != activeID {
            if window?.firstResponder === view {
                window?.makeFirstResponder(nil)
            }
            view.inlineSuggestionOverlay.hide()
            view.setSurfaceVisible(false)
            view.isHidden = true
        }
        for session in sessions where session.id != activeID {
            session.clearAutocompleteUI()
        }

        if let activeID, let activeView = mountedViews[activeID] {
            activeView.isHidden = false
            activeView.setSurfaceVisible(!isWindowOccluded)
            layoutSubtreeIfNeeded()
            if !isWindowOccluded {
                activeView.fitToSize()
                if window?.isKeyWindow == true {
                    activeView.focusTerminal()
                }
            }
        }
    }

    /// Pauses the active tab's Metal `DisplayLink` whenever the window is minimized, hidden,
    /// or completely occluded while keeping every surface mounted to drain background PTY I/O.
    public func setWindowOccluded(_ occluded: Bool) {
        guard isWindowOccluded != occluded else { return }
        isWindowOccluded = occluded
        guard let activeTabID, let activeView = mountedViews[activeTabID] else { return }
        if occluded {
            activeView.inlineSuggestionOverlay.hide()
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
        guard window != nil else { return }
        DispatchQueue.main.async { [weak self] in
            self?.focusActiveTerminal()
        }
    }

    @objc private func windowDidBecomeKey(_ notification: Notification) {
        guard let window, notification.object as? NSWindow === window else { return }
        focusActiveTerminal()
    }
}
