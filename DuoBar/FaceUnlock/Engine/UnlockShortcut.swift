import AppKit
import Carbon.HIToolbox

/// The lock-screen unlock shortcut: one key plus its modifiers, stored in
/// UserDefaults. The lock-screen monitor listens to raw HID usages, so the
/// macOS virtual key code from the recorder is mapped to the USB HID keyboard
/// usage (page 0x07) once, here.
struct UnlockShortcut: Equatable, Codable, Sendable {
    enum Modifier: String, CaseIterable, Codable, Sendable {
        case control, option, shift, command

        var symbol: String {
            switch self {
            case .control: "⌃"
            case .option: "⌥"
            case .shift: "⇧"
            case .command: "⌘"
            }
        }

        var flag: NSEvent.ModifierFlags {
            switch self {
            case .control: .control
            case .option: .option
            case .shift: .shift
            case .command: .command
            }
        }

        /// The same modifier as a `CGEventFlags` bit, for key-state polling.
        var cgFlag: CGEventFlags {
            switch self {
            case .control: .maskControl
            case .option: .maskAlternate
            case .shift: .maskShift
            case .command: .maskCommand
            }
        }

        /// Left and right HID usages of this modifier.
        var hidUsages: Set<UInt32> {
            switch self {
            case .control: [0xE0, 0xE4]
            case .option: [0xE2, 0xE6]
            case .shift: [0xE1, 0xE5]
            case .command: [0xE3, 0xE7]
            }
        }
    }

    struct Key: Sendable, Equatable {
        let usage: UInt32
        let name: String
    }

    var keyCode: UInt16
    var modifiers: Set<Modifier>

    /// ⌥⌘U: the letter of «Unlock», two modifiers instead of three, and ⌘
    /// keeps the keystroke from typing into the password field.
    static let standard = UnlockShortcut(keyCode: UInt16(kVK_ANSI_U), modifiers: [.option, .command])

    /// Every HID modifier usage (keyboard page 0x07, 0xE0…0xE7).
    static let allModifierUsages: Set<UInt32> = Set(Modifier.allCases.flatMap(\.hidUsages))

    var key: Key? { Self.keys[keyCode] }
    var hidUsage: UInt32? { key?.usage }
    var isValid: Bool { !modifiers.isEmpty && hidUsage != nil }

    var display: String {
        Modifier.allCases.filter(modifiers.contains).map(\.symbol).joined() + (key?.name ?? "?")
    }

    /// True when a key-down of `usage` with these HID modifier usages held is
    /// the shortcut. Extra modifiers do not block it.
    func matches(usage: UInt32, heldModifiers: Set<UInt32>) -> Bool {
        guard usage == hidUsage else { return false }
        return modifiers.allSatisfy { !heldModifiers.isDisjoint(with: $0.hidUsages) }
    }

    /// Key-state polling twin of `matches(usage:heldModifiers:)`: true when the
    /// shortcut key is down and every configured modifier is held.
    func matches(keyDown: Bool, flags: CGEventFlags) -> Bool {
        guard keyDown else { return false }
        return modifiers.allSatisfy { flags.contains($0.cgFlag) }
    }

    static func modifiers(of flags: NSEvent.ModifierFlags) -> Set<Modifier> {
        var result: Set<Modifier> = []
        for modifier in Modifier.allCases where flags.contains(modifier.flag) { result.insert(modifier) }
        return result
    }

    /// The shortcut a key-down describes, or nil when the key cannot be one
    /// (no modifiers, a modifier key itself, a key without a HID usage).
    static func from(keyCode: UInt16, flags: NSEvent.ModifierFlags) -> UnlockShortcut? {
        let shortcut = UnlockShortcut(keyCode: keyCode, modifiers: modifiers(of: flags))
        return shortcut.isValid ? shortcut : nil
    }

    /// macOS virtual key code → USB HID keyboard usage and its label.
    static let keys: [UInt16: Key] = [
        UInt16(kVK_ANSI_A): Key(usage: 0x04, name: "A"),
        UInt16(kVK_ANSI_B): Key(usage: 0x05, name: "B"),
        UInt16(kVK_ANSI_C): Key(usage: 0x06, name: "C"),
        UInt16(kVK_ANSI_D): Key(usage: 0x07, name: "D"),
        UInt16(kVK_ANSI_E): Key(usage: 0x08, name: "E"),
        UInt16(kVK_ANSI_F): Key(usage: 0x09, name: "F"),
        UInt16(kVK_ANSI_G): Key(usage: 0x0A, name: "G"),
        UInt16(kVK_ANSI_H): Key(usage: 0x0B, name: "H"),
        UInt16(kVK_ANSI_I): Key(usage: 0x0C, name: "I"),
        UInt16(kVK_ANSI_J): Key(usage: 0x0D, name: "J"),
        UInt16(kVK_ANSI_K): Key(usage: 0x0E, name: "K"),
        UInt16(kVK_ANSI_L): Key(usage: 0x0F, name: "L"),
        UInt16(kVK_ANSI_M): Key(usage: 0x10, name: "M"),
        UInt16(kVK_ANSI_N): Key(usage: 0x11, name: "N"),
        UInt16(kVK_ANSI_O): Key(usage: 0x12, name: "O"),
        UInt16(kVK_ANSI_P): Key(usage: 0x13, name: "P"),
        UInt16(kVK_ANSI_Q): Key(usage: 0x14, name: "Q"),
        UInt16(kVK_ANSI_R): Key(usage: 0x15, name: "R"),
        UInt16(kVK_ANSI_S): Key(usage: 0x16, name: "S"),
        UInt16(kVK_ANSI_T): Key(usage: 0x17, name: "T"),
        UInt16(kVK_ANSI_U): Key(usage: 0x18, name: "U"),
        UInt16(kVK_ANSI_V): Key(usage: 0x19, name: "V"),
        UInt16(kVK_ANSI_W): Key(usage: 0x1A, name: "W"),
        UInt16(kVK_ANSI_X): Key(usage: 0x1B, name: "X"),
        UInt16(kVK_ANSI_Y): Key(usage: 0x1C, name: "Y"),
        UInt16(kVK_ANSI_Z): Key(usage: 0x1D, name: "Z"),
        UInt16(kVK_ANSI_1): Key(usage: 0x1E, name: "1"),
        UInt16(kVK_ANSI_2): Key(usage: 0x1F, name: "2"),
        UInt16(kVK_ANSI_3): Key(usage: 0x20, name: "3"),
        UInt16(kVK_ANSI_4): Key(usage: 0x21, name: "4"),
        UInt16(kVK_ANSI_5): Key(usage: 0x22, name: "5"),
        UInt16(kVK_ANSI_6): Key(usage: 0x23, name: "6"),
        UInt16(kVK_ANSI_7): Key(usage: 0x24, name: "7"),
        UInt16(kVK_ANSI_8): Key(usage: 0x25, name: "8"),
        UInt16(kVK_ANSI_9): Key(usage: 0x26, name: "9"),
        UInt16(kVK_ANSI_0): Key(usage: 0x27, name: "0"),
        UInt16(kVK_Return): Key(usage: 0x28, name: "↩"),
        UInt16(kVK_Escape): Key(usage: 0x29, name: "⎋"),
        UInt16(kVK_Delete): Key(usage: 0x2A, name: "⌫"),
        UInt16(kVK_Tab): Key(usage: 0x2B, name: "⇥"),
        UInt16(kVK_Space): Key(usage: 0x2C, name: "Space"),
        UInt16(kVK_ANSI_Minus): Key(usage: 0x2D, name: "-"),
        UInt16(kVK_ANSI_Equal): Key(usage: 0x2E, name: "="),
        UInt16(kVK_ANSI_LeftBracket): Key(usage: 0x2F, name: "["),
        UInt16(kVK_ANSI_RightBracket): Key(usage: 0x30, name: "]"),
        UInt16(kVK_ANSI_Backslash): Key(usage: 0x31, name: "\\"),
        UInt16(kVK_ANSI_Semicolon): Key(usage: 0x33, name: ";"),
        UInt16(kVK_ANSI_Quote): Key(usage: 0x34, name: "'"),
        UInt16(kVK_ANSI_Grave): Key(usage: 0x35, name: "`"),
        UInt16(kVK_ANSI_Comma): Key(usage: 0x36, name: ","),
        UInt16(kVK_ANSI_Period): Key(usage: 0x37, name: "."),
        UInt16(kVK_ANSI_Slash): Key(usage: 0x38, name: "/"),
        UInt16(kVK_CapsLock): Key(usage: 0x39, name: "⇪"),
        UInt16(kVK_F1): Key(usage: 0x3A, name: "F1"),
        UInt16(kVK_F2): Key(usage: 0x3B, name: "F2"),
        UInt16(kVK_F3): Key(usage: 0x3C, name: "F3"),
        UInt16(kVK_F4): Key(usage: 0x3D, name: "F4"),
        UInt16(kVK_F5): Key(usage: 0x3E, name: "F5"),
        UInt16(kVK_F6): Key(usage: 0x3F, name: "F6"),
        UInt16(kVK_F7): Key(usage: 0x40, name: "F7"),
        UInt16(kVK_F8): Key(usage: 0x41, name: "F8"),
        UInt16(kVK_F9): Key(usage: 0x42, name: "F9"),
        UInt16(kVK_F10): Key(usage: 0x43, name: "F10"),
        UInt16(kVK_F11): Key(usage: 0x44, name: "F11"),
        UInt16(kVK_F12): Key(usage: 0x45, name: "F12"),
        UInt16(kVK_Help): Key(usage: 0x49, name: "Help"),
        UInt16(kVK_Home): Key(usage: 0x4A, name: "↖"),
        UInt16(kVK_PageUp): Key(usage: 0x4B, name: "⇞"),
        UInt16(kVK_ForwardDelete): Key(usage: 0x4C, name: "⌦"),
        UInt16(kVK_End): Key(usage: 0x4D, name: "↘"),
        UInt16(kVK_PageDown): Key(usage: 0x4E, name: "⇟"),
        UInt16(kVK_RightArrow): Key(usage: 0x4F, name: "→"),
        UInt16(kVK_LeftArrow): Key(usage: 0x50, name: "←"),
        UInt16(kVK_DownArrow): Key(usage: 0x51, name: "↓"),
        UInt16(kVK_UpArrow): Key(usage: 0x52, name: "↑")
    ]
}
