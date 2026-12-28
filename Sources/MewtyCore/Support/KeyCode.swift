import Foundation

/// Named macOS Carbon hardware key codes used across terminal input, overlays, and shortcuts.
public enum KeyCode {
    public static let returnKey: UInt16 = 36
    public static let tab: UInt16 = 48
    public static let delete: UInt16 = 51
    public static let escape: UInt16 = 53
    public static let keypadEnter: UInt16 = 76
    public static let forwardDelete: UInt16 = 117
    public static let leftArrow: UInt16 = 123
    public static let rightArrow: UInt16 = 124
    public static let downArrow: UInt16 = 125
    public static let upArrow: UInt16 = 126

    public static func isReturn(_ keyCode: UInt16) -> Bool {
        keyCode == returnKey || keyCode == keypadEnter
    }
}
