import AppKit
import Testing
@testable import MewtyCore

@Suite("Main Window")
@MainActor
struct MainWindowControllerTests {
    @Test("A window for tabs that exist opens no other")
    func existingTabs() throws {
        let tempDir = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let settings = MewtySettings(configFileURL: tempDir.appendingPathComponent("settings.json"))
        let store = TabStore(settings: settings) { profile in
            TerminalSession(profile: profile, settings: settings)
        }
        let existing = store.createTab(profile: TabLaunchProfile(agentKind: .shell, command: "/bin/cat"))
        #expect(store.sessions.count == 1)

        let controller = MainWindowController(tabStore: store, settings: settings)
        defer { controller.close() }
        #expect(store.sessions.count == 1)
        #expect(store.activeTabID == existing.id)
    }

    @Test("Reloading the configuration applies a width edited on disk")
    func reloadedSidebarWidth() throws {
        let tempDir = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let settings = MewtySettings(configFileURL: tempDir.appendingPathComponent("settings.json"))
        let store = TabStore(settings: settings) { profile in
            TerminalSession(profile: profile, settings: settings)
        }
        let controller = MainWindowController(tabStore: store, settings: settings)
        defer { controller.close() }

        try #"{"sidebarWidth": 228}"#.write(to: settings.configFileURL, atomically: true, encoding: .utf8)
        controller.reloadConfiguration(nil)
        #expect(settings.values.sidebarWidth == 228)
        controller.window?.contentView?.layoutSubtreeIfNeeded()
        #expect(abs(controller.railView.frame.width - 228) < 1.5)
    }

    @Test("The header of the terminal has no divider")
    func headerWithoutDivider() {
        let stage = TerminalStageView(frame: NSRect(x: 0, y: 0, width: 640, height: 400))
        stage.layoutSubtreeIfNeeded()
        #expect(!stage.headerView.subviews.contains { $0.frame.height == 1 && $0.frame.width > 100 })
    }
}
