import GhosttyTerminal

/// A setting of Mewty that Ghostty has as well. Until the user changes it in Mewty, the value in their
/// own Ghostty config counts.
///
/// This is the only place that has to know about a new one, besides its property in `MewtySettingsValues`.
struct GhosttySetting: Sendable {
    typealias Output = @Sendable (inout TerminalConfiguration.Builder, MewtySettingsValues) -> Void

    /// What `customizedGhosttyKeys` calls it, which is the name of its property.
    let key: String
    /// Whether Ghostty would do something else by default, so Mewty's default goes before the user's config.
    let hasOwnDefault: Bool
    let differs: @Sendable (MewtySettingsValues, MewtySettingsValues) -> Bool
    let write: Output

    private init<Value: Equatable & Sendable>(
        _ key: String,
        _ value: KeyPath<MewtySettingsValues, Value> & Sendable,
        hasOwnDefault: Bool = false,
        write: @escaping @Sendable (inout TerminalConfiguration.Builder, Value) -> Void
    ) {
        self.key = key
        self.hasOwnDefault = hasOwnDefault
        differs = { $0[keyPath: value] != $1[keyPath: value] }
        self.write = { write(&$0, $1[keyPath: value]) }
    }

    /// Reaches the terminal through its environment instead of the config.
    static let term = GhosttySetting("termValue", \.termValue) { _, _ in }

    static let all: [GhosttySetting] = [
        GhosttySetting("fontSize", \.fontSize) { $0.withFontSize(Float(min(max($1, 9), 28))) },
        GhosttySetting("fontThicken", \.fontThicken) { $0.withFontThicken($1) },
        GhosttySetting("cursorStyle", \.cursorStyle) { $0.withCursorStyle($1.ghosttyStyle) },
        GhosttySetting("cursorBlink", \.cursorBlink) { $0.withCursorStyleBlink($1) },
        GhosttySetting("windowPaddingX", \.windowPaddingX, hasOwnDefault: true) {
            $0.withWindowPaddingX(min(max($1, 0), 32))
        },
        GhosttySetting("windowPaddingY", \.windowPaddingY, hasOwnDefault: true) {
            $0.withWindowPaddingY(min(max($1, 0), 32))
        },
        GhosttySetting("optionAsAlt", \.optionAsAlt, hasOwnDefault: true) {
            $0.withCustom("macos-option-as-alt", $1 ? "true" : "false")
        },
        GhosttySetting("shellIntegration", \.shellIntegration, hasOwnDefault: true) {
            $0.withCustom("shell-integration", $1 ? "detect" : "none")
        },
        GhosttySetting("scrollbackLimitMB", \.scrollbackLimitMB, hasOwnDefault: true) {
            $0.withCustom("scrollback-limit", "\(max(1, $1) * 1_000_000)")
        },
        GhosttySetting("copyOnSelect", \.copyOnSelect) { $0.withCustom("copy-on-select", $1 ? "clipboard" : "false") },
        GhosttySetting("pasteProtection", \.pasteProtection, hasOwnDefault: true) {
            $0.withCustom("clipboard-paste-protection", $1 ? "true" : "false")
        },
        term,
    ]
}
