import AppKit
import Foundation

public extension ExternalEditorApp {
    func open(path: String) {
        let expanded = PathUtils.expandTilde(path)
        let url = URL(fileURLWithPath: expanded)
        if let bundleID = bundleIdentifier,
           let appURL = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID)
        {
            let config = NSWorkspace.OpenConfiguration()
            NSWorkspace.shared.open([url], withApplicationAt: appURL, configuration: config)
        } else {
            NSWorkspace.shared.activateFileViewerSelecting([url])
        }
    }
}

public extension MewtySettingsValues {
    /// Single source of truth for resolving the active terminal `NSFont` across overlays
    /// and settings previews. Honors explicit `fontFamily` overrides, then an optional
    /// Ghostty user-config `fallbackFontFamily`, then JetBrains Mono, and finally the
    /// system monospaced font.
    func resolveTerminalFont(
        clampedTo range: ClosedRange<CGFloat> = 9 ... 28,
        fallbackFontFamily: String? = nil
    ) -> NSFont {
        let clampedSize = min(max(CGFloat(fontSize), range.lowerBound), range.upperBound)
        let weight: NSFont.Weight = fontThicken ? .medium : .regular

        let explicitFamily = fontFamily.trimmingCharacters(in: .whitespacesAndNewlines)
        let ghosttyFamily = fallbackFontFamily?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let requestedFamily = !explicitFamily.isEmpty ? explicitFamily : ghosttyFamily

        if !requestedFamily.isEmpty {
            if let matched = Self.matchFont(familyOrName: requestedFamily, size: clampedSize, weight: weight) {
                return matched
            }
        }

        let preferred = fontThicken
            ? ["JetBrainsMono-Medium", "JetBrains Mono Medium", "JetBrainsMono-Regular", "JetBrains Mono"]
            : ["JetBrainsMono-Regular", "JetBrains Mono"]
        for name in preferred {
            if let jb = NSFont(name: name, size: clampedSize) {
                return jb
            }
        }

        return NSFont.monospacedSystemFont(ofSize: clampedSize, weight: weight)
    }

    private static func matchFont(
        familyOrName family: String,
        size: CGFloat,
        weight: NSFont.Weight
    ) -> NSFont? {
        // When requesting a non-regular weight (e.g. `fontThicken == true`), try the weighted
        // family descriptor FIRST so families like "Menlo" or "Monaco" honor medium weight
        // instead of short-circuiting to regular via `NSFont(name:)`.
        if weight != .regular {
            let weightedDescriptor = NSFontDescriptor(fontAttributes: [
                .family: family,
                .traits: [NSFontDescriptor.TraitKey.weight: weight],
            ])
            if let matched = NSFont(descriptor: weightedDescriptor, size: size),
               matched.familyName?.caseInsensitiveCompare(family) == .orderedSame
            {
                return matched
            }
        }
        if let custom = NSFont(name: family, size: size) {
            return custom
        }
        let familyDescriptor = NSFontDescriptor(fontAttributes: [.family: family])
        if let matched = NSFont(descriptor: familyDescriptor, size: size),
           matched.familyName?.caseInsensitiveCompare(family) == .orderedSame
        {
            return matched
        }
        return nil
    }
}
