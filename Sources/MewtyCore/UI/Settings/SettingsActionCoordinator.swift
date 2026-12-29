import AppKit
import Foundation

/// Encapsulates Settings side effects (folder reveal, non-blocking sheet confirmations)
/// so section builders remain purely declarative.
@MainActor
final class SettingsActionCoordinator {
    private let settings: MewtySettings
    private let themeManager: ThemeManager
    private let recipeStore: RecipeStore

    init(
        settings: MewtySettings,
        themeManager: ThemeManager,
        recipeStore: RecipeStore
    ) {
        self.settings = settings
        self.themeManager = themeManager
        self.recipeStore = recipeStore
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

    func openThemesDirectory() {
        let directory = themeManager.primaryUserThemesDirectory()
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        NSWorkspace.shared.open(directory)
    }

    func revealSettingsFile() {
        settings.ensureConfigFileExists()
        NSWorkspace.shared.activateFileViewerSelecting([settings.configFileURL])
    }

    func promptSaveRecipe(
        in window: NSWindow?,
        snapshots: [TabSnapshot],
        defaultName: String,
        onSaved: @escaping () -> Void
    ) {
        guard !snapshots.isEmpty else {
            presentErrorSheet(
                title: "No Open Terminal Tabs",
                message: "Open a Mewty terminal window with one or more tabs before saving a workspace snapshot.",
                in: window
            )
            return
        }

        let alert = NSAlert()
        alert.messageText = "Save Workspace Recipe"
        alert.informativeText = "Save \(snapshots.count) open tab(s) so you can relaunch this workspace anytime."
        alert.addButton(withTitle: "Save")
        alert.addButton(withTitle: "Cancel")

        let input = NSTextField(frame: NSRect(x: 0, y: 0, width: 260, height: 24))
        input.placeholderString = "e.g. Mewty Dev"
        input.stringValue = defaultName
        alert.accessoryView = input
        alert.layout()
        alert.window.initialFirstResponder = input

        let handleResponse: (NSApplication.ModalResponse) -> Void = { [weak self] response in
            guard response == .alertFirstButtonReturn else { return }
            if self?.recipeStore.saveRecipe(name: input.stringValue, snapshots: snapshots) != nil {
                onSaved()
            }
        }

        if let window {
            alert.beginSheetModal(for: window, completionHandler: handleResponse)
        } else {
            handleResponse(alert.runModal())
        }
    }

    func promptResetSettings(in window: NSWindow?, onReset: @escaping () -> Void) {
        let alert = NSAlert()
        alert.messageText = "Reset All Settings?"
        alert.informativeText = "Restores all Mewty preferences to their default values. Your themes and saved recipes will not be deleted."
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

    private func presentErrorSheet(title: String, message: String, in window: NSWindow?) {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = title
        alert.informativeText = message
        alert.addButton(withTitle: "OK")

        if let window {
            alert.beginSheetModal(for: window, completionHandler: nil)
        } else {
            _ = alert.runModal()
        }
    }
}
