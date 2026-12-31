import CoreGraphics
import Foundation

/// Modifier key flags independent of AppKit/Carbon, convertible to `CGEventFlags`.
public struct ModifierFlags: OptionSet, Sendable, Equatable {
    public let rawValue: UInt

    public init(rawValue: UInt) {
        self.rawValue = rawValue
    }

    public static let command = ModifierFlags(rawValue: 1 << 0)
    public static let option  = ModifierFlags(rawValue: 1 << 1)
    public static let control = ModifierFlags(rawValue: 1 << 2)
    public static let shift   = ModifierFlags(rawValue: 1 << 3)

    /// Equivalent `CGEventFlags` mask for posting `CGEvent` keyboard events.
    public var cgEventFlags: CGEventFlags {
        var flags: CGEventFlags = []
        if contains(.command) { flags.insert(.maskCommand) }
        if contains(.option)  { flags.insert(.maskAlternate) }
        if contains(.control) { flags.insert(.maskControl) }
        if contains(.shift)   { flags.insert(.maskShift) }
        return flags
    }
}

/// Virtual key code paired with whether Shift is required on a US ANSI layout.
public struct KeyMapping: Sendable, Equatable {
    public let keyCode: CGKeyCode
    public let requiresShift: Bool

    public init(keyCode: CGKeyCode, requiresShift: Bool = false) {
        self.keyCode = keyCode
        self.requiresShift = requiresShift
    }
}

/// Errors thrown when resolving key names or modifier names.
public enum KeyTableError: Error, Sendable, Equatable, LocalizedError {
    case unknownKey(String)
    case unknownModifier(String)

    public var errorDescription: String? {
        switch self {
        case .unknownKey(let key):
            return "Unknown key name: '\(key)'"
        case .unknownModifier(let modifier):
            return "Unknown modifier name: '\(modifier)'"
        }
    }
}

/// US ANSI virtual key code and modifier lookup tables (values from HIToolbox/Events.h).
public enum KeyTables {
    // Non-modifier keys and US ANSI layout key codes (`kVK_*`).
    private static let keyMap: [String: UInt16] = [
        // Special / navigation keys
        "return": 0x24,
        "enter": 0x24,
        "tab": 0x30,
        "space": 0x31,
        "delete": 0x33,
        "backspace": 0x33,
        "esc": 0x35,
        "escape": 0x35,
        "forward_delete": 0x75,
        "forwarddelete": 0x75,
        "home": 0x73,
        "end": 0x77,
        "page_up": 0x74,
        "pageup": 0x74,
        "page_down": 0x79,
        "pagedown": 0x79,
        "left": 0x7B,
        "arrow_left": 0x7B,
        "right": 0x7C,
        "arrow_right": 0x7C,
        "down": 0x7D,
        "arrow_down": 0x7D,
        "up": 0x7E,
        "arrow_up": 0x7E,

        // Letters a-z
        "a": 0x00,
        "s": 0x01,
        "d": 0x02,
        "f": 0x03,
        "h": 0x04,
        "g": 0x05,
        "z": 0x06,
        "x": 0x07,
        "c": 0x08,
        "v": 0x09,
        "b": 0x0B,
        "q": 0x0C,
        "w": 0x0D,
        "e": 0x0E,
        "r": 0x0F,
        "y": 0x10,
        "t": 0x11,
        "o": 0x1F,
        "u": 0x20,
        "i": 0x22,
        "p": 0x23,
        "l": 0x25,
        "j": 0x26,
        "k": 0x28,
        "n": 0x2D,
        "m": 0x2E,

        // Digits 0-9
        "1": 0x12,
        "2": 0x13,
        "3": 0x14,
        "4": 0x15,
        "6": 0x16,
        "5": 0x17,
        "9": 0x19,
        "7": 0x1A,
        "8": 0x1C,
        "0": 0x1D,

        // Function keys f1-f12
        "f1": 0x7A,
        "f2": 0x78,
        "f3": 0x63,
        "f4": 0x76,
        "f5": 0x60,
        "f6": 0x61,
        "f7": 0x62,
        "f8": 0x64,
        "f9": 0x65,
        "f10": 0x6D,
        "f11": 0x67,
        "f12": 0x6F,

        // Common US ANSI symbols
        "=": 0x18,
        "-": 0x1B,
        "]": 0x1E,
        "[": 0x21,
        "'": 0x27,
        ";": 0x29,
        "\\": 0x2A,
        ",": 0x2B,
        "/": 0x2C,
        ".": 0x2F,
        "`": 0x32
    ]

    private static let modifierMap: [String: ModifierFlags] = [
        "cmd": .command,
        "command": .command,
        "meta": .command,
        "super": .command,
        "opt": .option,
        "option": .option,
        "alt": .option,
        "ctrl": .control,
        "control": .control,
        "shift": .shift
    ]

    /// Returns the macOS virtual key code for a key name (case-insensitive, trimmed), or `nil` if unknown.
    public static func keyCode(for name: String) -> UInt16? {
        let normalized = name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return keyMap[normalized]
    }

    /// Parses modifier names into `ModifierFlags`, throwing `KeyTableError.unknownModifier` on invalid entries.
    public static func modifiers(from names: [String]) throws -> ModifierFlags {
        var result: ModifierFlags = []
        for raw in names {
            let normalized = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            guard let flag = modifierMap[normalized] else {
                throw KeyTableError.unknownModifier(raw)
            }
            result.insert(flag)
        }
        return result
    }

    /// Resolves a key name and modifier name array into a `(keyCode, modifiers)` tuple.
    public static func resolveCombo(key: String, modifiers: [String]) throws -> (keyCode: UInt16, modifiers: ModifierFlags) {
        let parsedModifiers = try Self.modifiers(from: modifiers)
        guard let code = keyCode(for: key) else {
            throw KeyTableError.unknownKey(key)
        }
        return (keyCode: code, modifiers: parsedModifiers)
    }
}
