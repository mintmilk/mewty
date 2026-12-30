import Foundation

/// Immutable display preferences snapshot passed from `MainWindowController` down into
/// chrome views (`TerminalStageView`, `TabRailView`, `TabRowView`, `SubagentRowView`,
/// `DetailsPanelView`) so leaf views never bypass dependency injection.
public struct ChromeDisplayPreferences: Equatable, Sendable {
    public let showTabShortcutNumbers: Bool
    public let defaultAgent: AgentKind

    public static let `default` = ChromeDisplayPreferences(from: MewtySettingsValues())

    public init(
        showTabShortcutNumbers: Bool = true,
        defaultAgent: AgentKind = .claude
    ) {
        self.showTabShortcutNumbers = showTabShortcutNumbers
        self.defaultAgent = defaultAgent
    }

    public init(from values: MewtySettingsValues) {
        self.showTabShortcutNumbers = values.showTabShortcutNumbers
        self.defaultAgent = values.resolvedDefaultAgent
    }
}
