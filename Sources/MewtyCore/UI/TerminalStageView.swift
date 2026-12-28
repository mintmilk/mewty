import AppKit
import Foundation
import QuartzCore

@MainActor
private final class ClickThroughOverlayHostView: NSView {
    override var isOpaque: Bool { false }
    override func hitTest(_: NSPoint) -> NSView? { nil }
}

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
/// - Displays the active tab / agent title (synced live with agent-returned OSC 0/2 titles) + status dot.
/// - Hosts hover-revealed `Show Left Sidebar` (when left rail is collapsed) and
///   `Show Details Panel` (when right panel is hidden) controls aligned with traffic lights.
/// - Inherits window dragging & double-click zoom from `WindowDragHeaderView`.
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
        applyTheme(theme, opacityPercent: displayPreferences.backgroundOpacityPercent)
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

    public func applyDisplayPreferences(_ preferences: ChromeDisplayPreferences) {
        guard displayPreferences != preferences else { return }
        let previous = displayPreferences
        displayPreferences = preferences

        if previous.backgroundOpacityPercent != preferences.backgroundOpacityPercent {
            applyTheme(theme, opacityPercent: preferences.backgroundOpacityPercent)
        }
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

    public func applyTheme(_ theme: MewtyTheme, opacityPercent: Int? = nil) {
        self.theme = theme
        if let opacityPercent {
            displayPreferences = displayPreferences.withBackgroundOpacityPercent(opacityPercent)
        }
        let range = MewtySettingsValues.opacityRange
        let clampedOpacity = displayPreferences.backgroundOpacityPercent
        let isCard = theme.container.isCard
        let customOpacityActive = clampedOpacity < range.upperBound && !theme.terminalBackgroundIsTransparent

        CATransaction.withoutActions {
            if isCard || theme.windowMaterial.isTranslucent || theme.terminalBackgroundIsTransparent || customOpacityActive {
                layer?.backgroundColor = NSColor.clear.cgColor
            } else {
                layer?.backgroundColor = theme.terminalBackground.cgColor
            }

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
                ctx.duration = MotionTokens.hoverRevealDuration
                showLeftSidebarButton.animator().alphaValue = showLeftAlpha
                toggleDetailsButton.animator().alphaValue = showRightAlpha
            }
        } else {
            showLeftSidebarButton.alphaValue = showLeftAlpha
            toggleDetailsButton.alphaValue = showRightAlpha
        }
    }

    public override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let trackingArea { removeTrackingArea(trackingArea) }

        let inside = isCursorCurrentlyInside()
        if isHeaderHovered != inside {
            isHeaderHovered = inside
            updateButtonVisibility(animated: false)
        }

        var options: NSTrackingArea.Options = [
            .mouseEnteredAndExited,
            .activeAlways,
            .inVisibleRect,
        ]
        if inside {
            options.insert(.assumeInside)
        }

        let area = NSTrackingArea(
            rect: bounds,
            options: options,
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        trackingArea = area
    }

    private func isCursorCurrentlyInside() -> Bool {
        guard let window, !isHiddenOrHasHiddenAncestor, bounds.width > 0, bounds.height > 0 else {
            return false
        }
        let point = convert(window.mouseLocationOutsideOfEventStream, from: nil)
        return bounds.contains(point)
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
///
/// Hosts:
/// - Top `StageHeaderView` (aligned to Apple's traffic lights, displaying the active
///   tab/agent title and left/right sidebar toggle buttons)
/// - Dedicated non-Metal `overlayHostView` strictly above `terminalHostView` so grey inline
///   autocomplete ghost text composites cleanly on top of Ghostty's `CAMetalLayer`.
/// - Theme `[container]` card styling (e.g. `Floating Card` rounded shadowed viewport) and
///   transparent glass / background-opacity terminal surfaces.
@MainActor
public final class TerminalStageView: NSView {
    public let headerView: StageHeaderView

    /// Optional external focus guard (e.g. `DetailsPanelView.isFilterFieldFocused`) preventing
    /// window activation from yanking focus out of an active search/text input.
    public var shouldPreserveExternalFocus: (() -> Bool)?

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
    private var displayPreferences: ChromeDisplayPreferences
    private weak var observedWindow: NSWindow?
    public private(set) var isWindowOccluded: Bool = false

    // Clean internal test accessors (Wave 4 migration away from subviews positional indexing).
    var cardShadowHostForTesting: NSView { cardShadowHost }
    var cardClipHostForTesting: NSView { cardClipHost }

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
        setupCardHierarchy()
    }

    @available(*, unavailable)
    public required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    deinit {
        NotificationCenter.default.removeObserver(self)
    }

    private func setupCardHierarchy() {
        // Keep `headerView` at subviews[0] and `cardShadowHost` at subviews[1] for existing tests.
        addSubview(headerView)

        cardShadowHost.wantsLayer = true
        cardShadowHost.layer?.masksToBounds = false
        cardShadowHost.translatesAutoresizingMaskIntoConstraints = false
        cardShadowHost.setAccessibilityIdentifier("terminalStage.cardShadowHost")
        addSubview(cardShadowHost)

        cardClipHost.wantsLayer = true
        cardClipHost.layer?.masksToBounds = true
        cardClipHost.translatesAutoresizingMaskIntoConstraints = false
        cardClipHost.setAccessibilityIdentifier("terminalStage.cardClipHost")
        cardShadowHost.addSubview(cardClipHost)

        terminalHostView.wantsLayer = true
        terminalHostView.translatesAutoresizingMaskIntoConstraints = false
        terminalHostView.setAccessibilityIdentifier("terminalStage.terminalHostView")
        cardClipHost.addSubview(terminalHostView)

        overlayHostView.wantsLayer = true
        overlayHostView.layer?.backgroundColor = NSColor.clear.cgColor
        overlayHostView.translatesAutoresizingMaskIntoConstraints = false
        overlayHostView.setAccessibilityIdentifier("terminalStage.overlayHostView")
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

    public func applyDisplayPreferences(_ preferences: ChromeDisplayPreferences) {
        guard displayPreferences != preferences else { return }
        let opacityChanged = displayPreferences.backgroundOpacityPercent != preferences.backgroundOpacityPercent
        displayPreferences = preferences
        headerView.applyDisplayPreferences(preferences)
        if opacityChanged, let currentTheme {
            applyTheme(currentTheme, opacityPercent: preferences.backgroundOpacityPercent)
        }
    }

    public func applyTheme(_ theme: MewtyTheme, opacityPercent: Int? = nil) {
        currentTheme = theme
        if let opacityPercent {
            displayPreferences = displayPreferences.withBackgroundOpacityPercent(opacityPercent)
        }

        let range = MewtySettingsValues.opacityRange
        let clampedOpacity = displayPreferences.backgroundOpacityPercent
        let customOpacityActive = clampedOpacity < range.upperBound && !theme.terminalBackgroundIsTransparent
        let effectiveAlpha = Double(clampedOpacity) / 100.0

        headerView.applyTheme(theme, opacityPercent: clampedOpacity)

        let container = theme.container
        let isCard = container.isCard

        CATransaction.withoutActions {
            // Stage backdrop: transparent when window carries vibrancy/glass or user reduced opacity;
            // solid window bg otherwise.
            if theme.windowMaterial.isTranslucent || customOpacityActive {
                layer?.backgroundColor = NSColor.clear.cgColor
            } else {
                layer?.backgroundColor = theme.windowBackground.cgColor
            }

            // Terminal container fill: must be clear when opacity < 100% so Ghostty's Metal
            // `background-opacity` actually renders translucency through the window.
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

            // Shadow on outer host so inner corner clip never clips the shadow.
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
        }

        applyContainerLayout()
    }

    private func applyContainerLayout() {
        let isCard = currentTheme?.container.isCard ?? false
        let margin = currentTheme?.container.margin ?? .zero
        // HeaderView already occupies the titlebar zone; card themes add gentle breathing room below it.
        let topOffset: CGFloat = isCard ? max(4, margin.top) : 0
        cardTopConstraint?.constant = topOffset
        cardLeadingConstraint?.constant = margin.left
        cardTrailingConstraint?.constant = -margin.right
        cardBottomConstraint?.constant = -margin.bottom
        needsLayout = true
    }

    public func sync(sessions: [TerminalSession], activeID: UUID?) {
        let validIDs = Set(sessions.map(\.id))
        let mountedSetMatches = (mountedViews.count == validIDs.count)
            && validIDs.allSatisfy { mountedViews[$0] != nil }

        // Fast path: when mounted session set and active tab are unchanged, skip all
        // layout, autocomplete clearing, surface resize, and focus stealing.
        if activeTabID == activeID && mountedSetMatches {
            return
        }

        let previousActiveID = activeTabID
        let activeWasAlreadyMounted = activeID.flatMap { mountedViews[$0] } != nil
        let activeSelectionChanged = (previousActiveID != activeID) || (activeID != nil && !activeWasAlreadyMounted)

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

        // Only update visibility, resize, and focus when the active tab actually changed
        // (never yank focus away from DetailsPanelView search inputs on background tab ticks).
        guard activeSelectionChanged else { return }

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
            guard let self, self.shouldFocusTerminalOnWindowActivation() else { return }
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
