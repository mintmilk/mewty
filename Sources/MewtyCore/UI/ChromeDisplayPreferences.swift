import Foundation

/// Immutable display preferences snapshot passed from `MainWindowController` down into
/// chrome views (`TerminalStageView`, `TabRailView`, `TabRowView`, `SubagentRowView`)
/// so leaf views never bypass dependency injection to read `MewtySettings.shared`.
public struct ChromeDisplayPreferences: Equatable, Sendable {
    public let statusIndicatorStyle: TabStatusIndicatorStyle
    public let showTabShortcutNumbers: Bool
    public let backgroundOpacityPercent: Int
    public let defaultAgent: AgentKind
    public let clickFileBehavior: FileClickBehavior
    public let externalEditor: ExternalEditorApp

    public static let `default` = ChromeDisplayPreferences(from: MewtySettingsValues())

    public init(
        statusIndicatorStyle: TabStatusIndicatorStyle = .glowDot,
        showTabShortcutNumbers: Bool = true,
        backgroundOpacityPercent: Int = 100,
        defaultAgent: AgentKind = .claude,
        clickFileBehavior: FileClickBehavior = .copyPath,
        externalEditor: ExternalEditorApp = .vsCode
    ) {
        let range = MewtySettingsValues.opacityRange
        self.statusIndicatorStyle = statusIndicatorStyle
        self.showTabShortcutNumbers = showTabShortcutNumbers
        self.backgroundOpacityPercent = min(max(backgroundOpacityPercent, range.lowerBound), range.upperBound)
        self.defaultAgent = defaultAgent
        self.clickFileBehavior = clickFileBehavior
        self.externalEditor = externalEditor
    }

    public init(from values: MewtySettingsValues) {
        self.statusIndicatorStyle = values.statusIndicatorStyle
        self.showTabShortcutNumbers = values.showTabShortcutNumbers
        self.backgroundOpacityPercent = values.clampedBackgroundOpacityPercent
        self.defaultAgent = values.resolvedDefaultAgent
        self.clickFileBehavior = values.clickFileBehavior
        self.externalEditor = values.externalEditor
    }

    public func withBackgroundOpacityPercent(_ percent: Int) -> ChromeDisplayPreferences {
        ChromeDisplayPreferences(
            statusIndicatorStyle: statusIndicatorStyle,
            showTabShortcutNumbers: showTabShortcutNumbers,
            backgroundOpacityPercent: percent,
            defaultAgent: defaultAgent,
            clickFileBehavior: clickFileBehavior,
            externalEditor: externalEditor
        )
    }
}
