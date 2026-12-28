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
    /// and settings previews. Honors explicit `fontFamily` overrides, falls back to
    /// JetBrains Mono when available, and finally falls back to the system monospaced font.
    func resolveTerminalFont(clampedTo range: ClosedRange<CGFloat> = 9 ... 28) -> NSFont {
        let clampedSize = min(max(CGFloat(fontSize), range.lowerBound), range.upperBound)
        let weight: NSFont.Weight = fontThicken ? .medium : .regular
        let family = fontFamily.trimmingCharacters(in: .whitespacesAndNewlines)

        if !family.isEmpty {
            if let custom = NSFont(name: family, size: clampedSize) {
                return custom
            }
            let weightedDescriptor = NSFontDescriptor(fontAttributes: [
                .family: family,
                .traits: [NSFontDescriptor.TraitKey.weight: weight],
            ])
            if let matched = NSFont(descriptor: weightedDescriptor, size: clampedSize),
               matched.familyName?.caseInsensitiveCompare(family) == .orderedSame
            {
                return matched
            }
            let familyDescriptor = NSFontDescriptor(fontAttributes: [.family: family])
            if let matched = NSFont(descriptor: familyDescriptor, size: clampedSize),
               matched.familyName?.caseInsensitiveCompare(family) == .orderedSame
            {
                return matched
            }
        } else {
            let preferred = fontThicken
                ? ["JetBrainsMono-Medium", "JetBrains Mono Medium", "JetBrainsMono-Regular", "JetBrains Mono"]
                : ["JetBrainsMono-Regular", "JetBrains Mono"]
            for name in preferred {
                if let jb = NSFont(name: name, size: clampedSize) {
                    return jb
                }
            }
        }

        return NSFont.monospacedSystemFont(ofSize: clampedSize, weight: weight)
    }
}
