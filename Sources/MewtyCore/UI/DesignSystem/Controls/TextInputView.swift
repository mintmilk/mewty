import AppKit
import Foundation
import QuartzCore

/// `NSTextField` subclass that notifies its host container immediately upon becoming
/// first responder (on mouse click or Tab focus), rather than waiting until the first keystroke.
@MainActor
private final class FocusNotifyingTextField: NSTextField {
    var onBecomeFirstResponder: (() -> Void)?

    override func becomeFirstResponder() -> Bool {
        let ok = super.becomeFirstResponder()
        if ok {
            onBecomeFirstResponder?()
        }
        return ok
    }
}

/// Recessed single-line text input with immediate click-to-focus ring, IME-safe Return-to-commit /
/// Escape-to-revert handling, horizontal scrolling, dirty-checked commits, and in-place `SurfacePalette` updates.
@MainActor
public final class TextInputView: NSView, NSTextFieldDelegate, PaletteUpdatable {
    public let textField: NSTextField

    private var palette: SurfacePalette
    private let placeholderText: String
    private let monospaced: Bool
    private let onCommit: (String) -> Void
    private var lastCommittedValue: String
    private var isFocused = false

    public var stringValue: String {
        get { textField.stringValue }
        set {
            textField.stringValue = newValue
            lastCommittedValue = newValue
        }
    }

    public init(
        value: String,
        placeholder: String,
        width: CGFloat = 200,
        palette: SurfacePalette,
        monospaced: Bool = true,
        accessibilityLabel: String? = nil,
        onCommit: @escaping (String) -> Void
    ) {
        self.palette = palette
        self.placeholderText = placeholder
        self.monospaced = monospaced
        self.onCommit = onCommit
        self.lastCommittedValue = value
        let field = FocusNotifyingTextField()
        self.textField = field
        super.init(frame: .zero)

        wantsLayer = true
        layer?.cornerRadius = UIRadius.md
        layer?.borderWidth = 0.75
        translatesAutoresizingMaskIntoConstraints = false

        field.stringValue = value
        field.isBordered = false
        field.drawsBackground = false
        field.focusRingType = .none
        field.usesSingleLineMode = true
        field.lineBreakMode = .byClipping
        field.cell?.isScrollable = true
        field.font = monospaced ? UITypography.monoRow : UITypography.controlLabel(weight: .regular)
        field.delegate = self
        field.setAccessibilityLabel(accessibilityLabel ?? placeholder)
        field.translatesAutoresizingMaskIntoConstraints = false
        field.onBecomeFirstResponder = { [weak self] in
            self?.setFocusedAppearance(true)
        }
        addSubview(field)

        NSLayoutConstraint.activate([
            widthAnchor.constraint(equalToConstant: width),
            heightAnchor.constraint(equalToConstant: 30),
            field.leadingAnchor.constraint(equalTo: leadingAnchor, constant: UISpacing.md),
            field.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -UISpacing.md),
            field.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])

        applyPalette(palette)
    }

    @available(*, unavailable)
    public required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    public override func mouseDown(with event: NSEvent) {
        window?.makeFirstResponder(textField)
        super.mouseDown(with: event)
    }

    public func setValue(_ value: String, notify: Bool = false) {
        textField.stringValue = value
        let changed = (value != lastCommittedValue)
        lastCommittedValue = value
        if notify && changed {
            onCommit(value)
        }
    }

    public func applyPalette(_ palette: SurfacePalette) {
        self.palette = palette
        let placeholderFont = monospaced ? UITypography.monoRow : UITypography.rowSubtitle
        CATransaction.withoutActions {
            layer?.backgroundColor = palette.inputFill.cgColor
            layer?.borderWidth = isFocused ? 1.25 : 0.75
            layer?.borderColor = (isFocused ? palette.sidebarSearchFocusBorder : palette.inputBorder).cgColor
            textField.textColor = palette.primaryText.nsColor
            textField.placeholderAttributedString = NSAttributedString(
                string: placeholderText,
                attributes: [
                    .font: placeholderFont,
                    .foregroundColor: palette.tertiaryText.nsColor,
                ]
            )
        }
    }

    private func setFocusedAppearance(_ focused: Bool) {
        guard isFocused != focused else { return }
        isFocused = focused
        CATransaction.withoutActions {
            layer?.borderWidth = focused ? 1.25 : 0.75
            layer?.borderColor = (focused ? palette.sidebarSearchFocusBorder : palette.inputBorder).cgColor
        }
    }

    // MARK: - NSTextFieldDelegate

    public func controlTextDidBeginEditing(_: Notification) {
        setFocusedAppearance(true)
    }

    public func controlTextDidEndEditing(_: Notification) {
        setFocusedAppearance(false)
        let current = textField.stringValue
        guard current != lastCommittedValue else { return }
        lastCommittedValue = current
        onCommit(current)
    }

    public func control(_: NSControl, textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
        if textView.hasMarkedText() {
            return false
        }
        if commandSelector == #selector(NSResponder.insertNewline(_:)) {
            window?.makeFirstResponder(nil)
            return true
        }
        if commandSelector == #selector(NSResponder.cancelOperation(_:)) {
            textField.stringValue = lastCommittedValue
            window?.makeFirstResponder(nil)
            return true
        }
        return false
    }
}
