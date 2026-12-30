import AppKit

@MainActor
final class AboutWindow: NSWindow {
    static func appName(in bundle: Bundle = .main) -> String {
        if let display = bundle.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String, !display.isEmpty {
            return display
        }
        #if DEBUG
            return "Mewty Dev"
        #else
            return "Mewty"
        #endif
    }

    static var menuTitle: String { "About \(appName())" }

    init(bundle: Bundle = .main) {
        let displayName = Self.appName(in: bundle)
        super.init(
            contentRect: NSRect(x: 0, y: 0, width: 344, height: 272),
            styleMask: [.titled, .closable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        title = "About \(displayName)"
        titleVisibility = .hidden
        titlebarAppearsTransparent = true
        isMovableByWindowBackground = true
        isReleasedWhenClosed = false
        isExcludedFromWindowsMenu = true
        tabbingMode = .disallowed
        collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary]

        let icon = NSImageView(image: NSApp.applicationIconImage)
        icon.imageScaling = .scaleProportionallyUpOrDown
        icon.setAccessibilityElement(false)

        let name = NSTextField(labelWithString: displayName)
        name.font = .systemFont(ofSize: 26, weight: .bold)
        let nickname = NSTextField(labelWithString: "喵缇")
        nickname.font = .systemFont(ofSize: 15, weight: .medium)
        nickname.textColor = .secondaryLabelColor
        let identity = NSStackView(views: [name, nickname])
        identity.distribution = .fill
        identity.alignment = .firstBaseline

        let slogan = NSTextField(labelWithString: "Many agents. One little cat.")
        slogan.font = NSFontManager.shared.convert(.systemFont(ofSize: 14), toHaveTrait: .italicFontMask)

        let terminal = NSImageView()
        terminal.image = NSImage(systemSymbolName: "terminal", accessibilityDescription: "Command line")
        terminal.contentTintColor = .secondaryLabelColor
        let command = NSTextField(labelWithString: "mew")
        command.font = .monospacedSystemFont(ofSize: 12, weight: .medium)
        command.isSelectable = true
        command.textColor = .secondaryLabelColor
        let footer = NSStackView(views: [terminal, command])
        footer.distribution = .fill
        footer.spacing = 5
        if let version = bundle.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String {
            let build = bundle.object(forInfoDictionaryKey: "CFBundleVersion") as? String
            let label = NSTextField(labelWithString: "Version \(version)" + (build.map { " (\($0))" } ?? ""))
            label.font = .systemFont(ofSize: 12)
            label.textColor = .secondaryLabelColor
            let divider = NSBox()
            divider.boxType = .separator
            divider.heightAnchor.constraint(equalToConstant: 12).isActive = true
            footer.addArrangedSubview(divider)
            footer.addArrangedSubview(label)
            footer.setCustomSpacing(12, after: command)
            footer.setCustomSpacing(12, after: divider)
        }

        let stack = NSStackView(views: [icon, identity, slogan, footer])
        stack.orientation = .vertical
        stack.alignment = .centerX
        stack.spacing = 6
        stack.setCustomSpacing(14, after: icon)
        stack.setCustomSpacing(24, after: slogan)
        stack.translatesAutoresizingMaskIntoConstraints = false
        if let contentView {
            contentView.addSubview(stack)
            NSLayoutConstraint.activate([
                icon.widthAnchor.constraint(equalToConstant: 92),
                icon.heightAnchor.constraint(equalTo: icon.widthAnchor),
                stack.centerXAnchor.constraint(equalTo: contentView.centerXAnchor),
                stack.centerYAnchor.constraint(equalTo: contentView.centerYAnchor, constant: -4),
            ])
        }
        center()
    }

    // The terminal's close commands should only dismiss the foreground window.
    @objc func closeActiveTab(_ sender: Any?) { performClose(sender) }
    @objc func closeCurrentWindow(_ sender: Any?) { performClose(sender) }
    override func cancelOperation(_ sender: Any?) { performClose(sender) }
}
