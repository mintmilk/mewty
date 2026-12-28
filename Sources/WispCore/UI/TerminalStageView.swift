import AppKit
import Foundation

@MainActor
private final class ClickThroughOverlayHostView: NSView {
    override var isOpaque: Bool { false }
    override func hitTest(_: NSPoint) -> NSView? { nil }
}

/// Pure AppKit host keeping every open tab's `WispTerminalView` attached to the window
/// hierarchy so `libghostty` keeps draining background PTY I/O, while pausing Metal
/// rendering (`setSurfaceVisible(false)`) on all hidden tabs.
///
/// Hosts a dedicated non-Metal `overlayHostView` strictly above `terminalHostView` so
/// grey inline autocomplete ghost text composites cleanly on top of Ghostty's `CAMetalLayer`.
///
/// Also supports Otty `[container]` card styling (e.g. `Floating Card` rounded shadowed
/// viewport inset over a frosted glass window) and transparent glass terminal surfaces.
@MainActor
public final class TerminalStageView: NSView {
    private let cardShadowHost = NSView()
    private let cardClipHost = NSView()
    private let terminalHostView = NSView()
    private let overlayHostView = ClickThroughOverlayHostView()

    private var cardTopConstraint: NSLayoutConstraint?
    private var cardLeadingConstraint: NSLayoutConstraint?
    private var cardTrailingConstraint: NSLayoutConstraint?
    private var cardBottomConstraint: NSLayoutConstraint?

    private var mountedViews: [UUID: WispTerminalView] = [:]
    private var activeTabID: UUID?
    private var collapsedTopInset: CGFloat = 0
    private var currentTheme: WispTheme?

    public override init(frame frameRect: NSRect) {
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

        let top = cardShadowHost.topAnchor.constraint(equalTo: topAnchor)
        let leading = cardShadowHost.leadingAnchor.constraint(equalTo: leadingAnchor)
        let trailing = cardShadowHost.trailingAnchor.constraint(equalTo: trailingAnchor)
        let bottom = cardShadowHost.bottomAnchor.constraint(equalTo: bottomAnchor)
        cardTopConstraint = top
        cardLeadingConstraint = leading
        cardTrailingConstraint = trailing
        cardBottomConstraint = bottom

        NSLayoutConstraint.activate([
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
        ])
    }

    public func setTopInset(_ inset: CGFloat) {
        guard collapsedTopInset != inset else { return }
        collapsedTopInset = inset
        applyContainerLayout()
    }

    public func applyTheme(_ theme: WispTheme) {
        currentTheme = theme

        // Stage backdrop: transparent when window carries vibrancy/glass; solid window bg otherwise.
        if theme.windowMaterial.isTranslucent {
            layer?.backgroundColor = NSColor.clear.cgColor
        } else {
            layer?.backgroundColor = theme.windowBackground.cgColor
        }

        let container = theme.container
        let isCard = container.isCard

        // Terminal container fill
        if theme.terminalBackgroundIsTransparent {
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
            cardShadowHost.layer?.backgroundColor = (container.background ?? theme.terminalBackground).cgColor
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
        // Ensure traffic-light breathing room when left rail is collapsed; for card themes
        // keep balanced top spacing since Wisp's stage reaches the top edge of the window.
        let baseTop: CGFloat = isCard ? max(12, margin.top) : margin.top
        let topOffset: CGFloat = collapsedTopInset > 0
            ? max(collapsedTopInset, baseTop)
            : baseTop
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
            activeView.setSurfaceVisible(true)
            layoutSubtreeIfNeeded()
            activeView.fitToSize()
            if window?.isKeyWindow == true {
                activeView.focusTerminal()
            }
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
