import Foundation
import GhosttyKit
@testable import MewtyCore

/// What the tests ask libghostty and the theme, none of which the app needs.
extension GhosttyConfigLoader {
    static func validateWithGhostty(_ configText: String) -> [String] {
        withFinalizedConfig(configText) { cfg in
            (0 ..< ghostty_config_diagnostics_count(cfg)).map { String(cString: ghostty_config_get_diagnostic(cfg, $0).message) }
        } ?? ["ghostty_config_new returned nil"]
    }

    static func hasActionBinding(_ action: String, in configText: String) -> Bool {
        withFinalizedConfig(configText) { cfg in
            let trigger = action.withCString { ghostty_config_trigger(cfg, $0, UInt(action.utf8.count)) }
            return switch trigger.tag {
            case GHOSTTY_TRIGGER_PHYSICAL: trigger.key.physical != GHOSTTY_KEY_UNIDENTIFIED
            case GHOSTTY_TRIGGER_UNICODE: trigger.key.unicode != 0
            case GHOSTTY_TRIGGER_CATCH_ALL: true
            default: false
            }
        } ?? false
    }

    static func isCodepointBound(_ scalar: UnicodeScalar, mods: ghostty_input_mods_e, in configText: String) -> Bool {
        withFinalizedConfig(configText) { cfg in
            var event = ghostty_input_key_s()
            event.action = GHOSTTY_ACTION_PRESS
            event.mods = mods
            event.unshifted_codepoint = scalar.value
            return ghostty_config_key_is_binding(cfg, event)
        } ?? false
    }

    private static func withFinalizedConfig<T>(_ configText: String, body: (ghostty_config_t) -> T) -> T? {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("mewty-cfg-\(UUID().uuidString)")
        try? configText.write(to: url, atomically: false, encoding: .utf8)
        defer { try? FileManager.default.removeItem(at: url) }
        guard let cfg = ghostty_config_new() else { return nil }
        defer { ghostty_config_free(cfg) }
        ghostty_config_load_file(cfg, url.path)
        ghostty_config_finalize(cfg)
        return body(cfg)
    }
}

extension GhosttyRuntime {
    func readEffectiveRuntimeValues() -> GhosttyEffectiveConfigValues { GhosttyConfigLoader.readEffectiveValues(from: controller.renderedConfig) }
}

extension MewtyColor {
    func composited(over backdrop: MewtyColor) -> MewtyColor { withAlpha(1).blended(withFraction: 1 - alpha, of: backdrop) }
}
