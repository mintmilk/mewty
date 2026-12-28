import AppKit
import Foundation

/// Regular macOS `NSSwitch` wrapper with closure callback, ergonomic `isOn` property,
/// and `PaletteUpdatable` conformance.
@MainActor
public final class ToggleSwitch: NSSwitch, PaletteUpdatable {
    public var onToggle: ((Bool) -> Void)?

    public var isOn: Bool {
        get { state == .on }
        set { state = newValue ? .on : .off }
    }

    public init(
        isOn: Bool,
        accessibilityLabel: String? = nil,
        onToggle: ((Bool) -> Void)? = nil
    ) {
        self.onToggle = onToggle
        super.init(frame: .zero)
        controlSize = .regular
        state = isOn ? .on : .off
        target = self
        action = #selector(handleChanged)
        if let accessibilityLabel {
            setAccessibilityLabel(accessibilityLabel)
        }
        translatesAutoresizingMaskIntoConstraints = false
    }

    @available(*, unavailable)
    public required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    public func applyPalette(_: SurfacePalette) {
        // Native `NSSwitch` automatically follows the owning window's effective `NSAppearance`.
    }

    @objc private func handleChanged() {
        window?.commitActiveTextEditor()
        onToggle?(state == .on)
    }
}
