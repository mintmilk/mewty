import Foundation

/// Immutable display preferences snapshot passed from `MainWindowController` down into
/// chrome views (`TerminalStageView`, `TabRailView`, `TabRowView`, `SubagentRowView`,
/// `DetailsPanelView`) so leaf views never bypass dependency injection.
public struct ChromeDisplayPreferences: Equatable, Sendable {
    public let statusIndicatorStyle: TabStatusIndicatorStyle
    public let showTabShortcutNumbers: Bool
    public let defaultAgent: AgentKind
    public let clickFileBehavior: FileClickBehavior
    public let externalEditor: ExternalEditorApp

    public static let `default` = ChromeDisplayPreferences(from: MewtySettingsValues())

    public init(
        statusIndicatorStyle: TabStatusIndicatorStyle = .glowDot,
        showTabShortcutNumbers: Bool = true,
        defaultAgent: AgentKind = .claude,
        clickFileBehavior: FileClickBehavior = .copyPath,
        externalEditor: ExternalEditorApp = .vsCode
    ) {
        self.statusIndicatorStyle = statusIndicatorStyle
        self.showTabShortcutNumbers = showTabShortcutNumbers
        self.defaultAgent = defaultAgent
        self.clickFileBehavior = clickFileBehavior
        self.externalEditor = externalEditor
    }

    public init(from values: MewtySettingsValues) {
        self.statusIndicatorStyle = values.statusIndicatorStyle
        self.showTabShortcutNumbers = values.showTabShortcutNumbers
        self.defaultAgent = values.resolvedDefaultAgent
        self.clickFileBehavior = values.clickFileBehavior
        self.externalEditor = values.externalEditor
    }
}
