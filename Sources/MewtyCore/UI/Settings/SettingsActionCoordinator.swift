import AppKit
import Foundation

/// Encapsulates Settings side effects (folder reveal, non-blocking sheet confirmations)
/// so section builders remain purely declarative.
@MainActor
final class SettingsActionCoordinator {
    private let settings: MewtySettings

    init(settings: MewtySettings) {
        self.settings = settings
    }

    func pickDirectory(
        title: String,
        initialPath: String?,
        in window: NSWindow?,
        onSelected: @escaping (String) -> Void
    ) {
        let panel = NSOpenPanel()
        panel.title = title
        panel.prompt = "Select"
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        panel.canCreateDirectories = true
        panel.showsHiddenFiles = true

        if let initialPath, !initialPath.isEmpty {
            let expanded = PathUtils.expandTilde(initialPath)
            if FileManager.default.fileExists(atPath: expanded) {
                panel.directoryURL = URL(fileURLWithPath: expanded, isDirectory: true)
            }
        }

        let handleResponse: (NSApplication.ModalResponse) -> Void = { response in
            guard response == .OK, let url = panel.url else { return }
            onSelected(PathUtils.abbreviateHome(url.path))
        }

        if let window {
            panel.beginSheetModal(for: window, completionHandler: handleResponse)
        } else {
            handleResponse(panel.runModal())
        }
    }

    func revealSettingsFile() {
        settings.ensureConfigFileExists()
        NSWorkspace.shared.activateFileViewerSelecting([settings.configFileURL])
    }

    func promptResetSettings(in window: NSWindow?, onReset: @escaping () -> Void) {
        let alert = NSAlert()
        alert.messageText = "Reset All Settings?"
        alert.informativeText = "Restores all Mewty preferences to their default values."
        alert.alertStyle = .warning
        alert.addButton(withTitle: "Reset")
        alert.addButton(withTitle: "Cancel")

        let handleResponse: (NSApplication.ModalResponse) -> Void = { [weak self] response in
            guard response == .alertFirstButtonReturn else { return }
            self?.settings.resetToDefaults()
            onReset()
        }

        if let window {
            alert.beginSheetModal(for: window, completionHandler: handleResponse)
        } else {
            handleResponse(alert.runModal())
        }
    }
}
