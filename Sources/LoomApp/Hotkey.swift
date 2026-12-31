import Carbon.HIToolbox
import Foundation

/// A global keyboard shortcut expressed as Carbon virtual key code and modifier flags.
struct HotkeyShortcut: Codable, Sendable, Equatable, Identifiable {
    let keyCode: UInt32
    let modifiers: UInt32

    var id: String { "\(modifiers):\(keyCode)" }

    var displayString: String {
        Hotkey.displayString(keyCode: keyCode, modifiers: modifiers)
    }

    static let defaultShortcut = HotkeyShortcut(
        keyCode: UInt32(kVK_Space),
        modifiers: UInt32(optionKey)
    )

    static let presets: [HotkeyShortcut] = [
        HotkeyShortcut(keyCode: UInt32(kVK_Space), modifiers: UInt32(optionKey)),
        HotkeyShortcut(keyCode: UInt32(kVK_Space), modifiers: UInt32(controlKey)),
        HotkeyShortcut(keyCode: UInt32(kVK_Space), modifiers: UInt32(cmdKey | shiftKey)),
        HotkeyShortcut(keyCode: UInt32(kVK_Space), modifiers: UInt32(optionKey | cmdKey))
    ]
}

enum HotkeyError: Error, Sendable, Equatable, LocalizedError {
    case installHandlerFailed(OSStatus)
    case registerFailed(OSStatus)

    var errorDescription: String? {
        switch self {
        case .installHandlerFailed(let status):
            return "Failed to install Carbon hotkey event handler (OSStatus \(status))."
        case .registerFailed(let status):
            return "Failed to register global hotkey (OSStatus \(status))."
        }
    }
}

/// Manages a single Carbon global hotkey (`'LOOM'`, id `1`) with safe lifecycle teardown.
@MainActor
final class Hotkey {
    nonisolated static let signature: FourCharCode = 0x4C4F4F4D // 'LOOM'
    nonisolated static let hotKeyID: UInt32 = 1

    nonisolated(unsafe) private var eventHandlerRef: EventHandlerRef?
    nonisolated(unsafe) private var hotKeyRef: EventHotKeyRef?
    private(set) var currentShortcut: HotkeyShortcut?
    var onPress: (@MainActor () -> Void)?

    init(onPress: (@MainActor () -> Void)? = nil) {
        self.onPress = onPress
    }

    deinit {
        if let hotKeyRef {
            UnregisterEventHotKey(hotKeyRef)
        }
        if let eventHandlerRef {
            RemoveEventHandler(eventHandlerRef)
        }
    }

    /// Registers (or re-registers) the global hotkey.
    /// If registering the new shortcut fails, attempts to restore the previously active shortcut.
    func register(keyCode: UInt32, modifiers: UInt32) throws {
        try register(HotkeyShortcut(keyCode: keyCode, modifiers: modifiers))
    }

    /// Registers (or re-registers) the given shortcut.
    func register(_ shortcut: HotkeyShortcut) throws {
        try installEventHandlerIfNeeded()

        let previousShortcut = currentShortcut
        unregisterHotKeyOnly()

        let status = registerCarbonHotKey(shortcut)
        guard status == noErr else {
            DebugLog.shared.error(
                "Failed to register hotkey \(shortcut.displayString) (OSStatus \(status)).",
                category: "hotkey"
            )
            if let previousShortcut, registerCarbonHotKey(previousShortcut) == noErr {
                currentShortcut = previousShortcut
            }
            throw HotkeyError.registerFailed(status)
        }

        currentShortcut = shortcut
        DebugLog.shared.info("Registered global hotkey \(shortcut.displayString).", category: "hotkey")
    }

    /// Unregisters the hotkey and removes the Carbon event handler.
    func unregister() {
        unregisterHotKeyOnly()
        if let eventHandlerRef {
            RemoveEventHandler(eventHandlerRef)
            self.eventHandlerRef = nil
        }
    }

    private func unregisterHotKeyOnly() {
        if let hotKeyRef {
            UnregisterEventHotKey(hotKeyRef)
            self.hotKeyRef = nil
        }
        currentShortcut = nil
    }

    private func registerCarbonHotKey(_ shortcut: HotkeyShortcut) -> OSStatus {
        let id = EventHotKeyID(signature: Self.signature, id: Self.hotKeyID)
        var ref: EventHotKeyRef?
        let status = RegisterEventHotKey(
            shortcut.keyCode,
            shortcut.modifiers,
            id,
            GetApplicationEventTarget(),
            0,
            &ref
        )
        if status == noErr {
            hotKeyRef = ref
        }
        return status
    }

    private func installEventHandlerIfNeeded() throws {
        guard eventHandlerRef == nil else { return }

        var eventType = EventTypeSpec(
            eventClass: OSType(kEventClassKeyboard),
            eventKind: UInt32(kEventHotKeyPressed)
        )
        let userData = Unmanaged.passUnretained(self).toOpaque()
        var handlerRef: EventHandlerRef?

        let status = InstallEventHandler(
            GetApplicationEventTarget(),
            Self.carbonEventCallback,
            1,
            &eventType,
            userData,
            &handlerRef
        )
        guard status == noErr, let handlerRef else {
            DebugLog.shared.error("Failed to install hotkey event handler (OSStatus \(status)).", category: "hotkey")
            throw HotkeyError.installHandlerFailed(status)
        }
        eventHandlerRef = handlerRef
    }

    private func handlePress() {
        onPress?()
    }

    private static let carbonEventCallback: EventHandlerUPP = { _, event, userData in
        guard let event, let userData else {
            return OSStatus(eventNotHandledErr)
        }

        var pressedID = EventHotKeyID()
        let status = GetEventParameter(
            event,
            EventParamName(kEventParamDirectObject),
            EventParamType(typeEventHotKeyID),
            nil,
            MemoryLayout<EventHotKeyID>.size,
            nil,
            &pressedID
        )

        guard status == noErr,
              pressedID.signature == Hotkey.signature,
              pressedID.id == Hotkey.hotKeyID else {
            return OSStatus(eventNotHandledErr)
        }

        let hotkey = Unmanaged<Hotkey>.fromOpaque(userData).takeUnretainedValue()
        if Thread.isMainThread {
            MainActor.assumeIsolated {
                hotkey.handlePress()
            }
        } else {
            Task { @MainActor in
                hotkey.handlePress()
            }
        }
        return noErr
    }

    // MARK: - Formatting & Conversion

    /// Converts Carbon modifier flags to canonical macOS modifier symbols (`⌃⌥⇧⌘`).
    nonisolated static func modifierSymbols(for modifiers: UInt32) -> String {
        var symbols = ""
        if modifiers & UInt32(controlKey) != 0 { symbols.append("⌃") }
        if modifiers & UInt32(optionKey) != 0 { symbols.append("⌥") }
        if modifiers & UInt32(shiftKey) != 0 { symbols.append("⇧") }
        if modifiers & UInt32(cmdKey) != 0 { symbols.append("⌘") }
        return symbols
    }

    /// Parses modifier symbols (`⌃`, `⌥`, `⇧`, `⌘`) inside a display string into Carbon modifier flags.
    nonisolated static func carbonModifiers(from displayString: String) -> UInt32 {
        var modifiers: UInt32 = 0
        if displayString.contains("⌃") { modifiers |= UInt32(controlKey) }
        if displayString.contains("⌥") { modifiers |= UInt32(optionKey) }
        if displayString.contains("⇧") { modifiers |= UInt32(shiftKey) }
        if displayString.contains("⌘") { modifiers |= UInt32(cmdKey) }
        return modifiers
    }

    /// Converts a Carbon key code and modifier bitmask to a human-readable string (e.g. `"⌥Space"`).
    nonisolated static func displayString(keyCode: UInt32, modifiers: UInt32) -> String {
        modifierSymbols(for: modifiers) + keyName(for: keyCode)
    }

    /// Parses a display string such as `"⌥Space"` or `"⌘⇧Space"` back into a `HotkeyShortcut`.
    nonisolated static func shortcut(from displayString: String) -> HotkeyShortcut? {
        let modifiers = carbonModifiers(from: displayString)
        let keyPart = displayString
            .filter { !"⌃⌥⇧⌘".contains($0) }
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard let keyCode = keyCode(for: keyPart) else { return nil }
        return HotkeyShortcut(keyCode: keyCode, modifiers: modifiers)
    }

    nonisolated private static let keyNames: [UInt32: String] = [
        UInt32(kVK_Space): "Space",
        UInt32(kVK_Return): "Return",
        UInt32(kVK_Tab): "Tab",
        UInt32(kVK_Delete): "Delete",
        UInt32(kVK_ForwardDelete): "Forward Delete",
        UInt32(kVK_Escape): "Esc",
        UInt32(kVK_LeftArrow): "←",
        UInt32(kVK_RightArrow): "→",
        UInt32(kVK_UpArrow): "↑",
        UInt32(kVK_DownArrow): "↓",
        UInt32(kVK_Home): "Home",
        UInt32(kVK_End): "End",
        UInt32(kVK_PageUp): "Page Up",
        UInt32(kVK_PageDown): "Page Down",
        UInt32(kVK_ANSI_A): "A", UInt32(kVK_ANSI_B): "B", UInt32(kVK_ANSI_C): "C", UInt32(kVK_ANSI_D): "D",
        UInt32(kVK_ANSI_E): "E", UInt32(kVK_ANSI_F): "F", UInt32(kVK_ANSI_G): "G", UInt32(kVK_ANSI_H): "H",
        UInt32(kVK_ANSI_I): "I", UInt32(kVK_ANSI_J): "J", UInt32(kVK_ANSI_K): "K", UInt32(kVK_ANSI_L): "L",
        UInt32(kVK_ANSI_M): "M", UInt32(kVK_ANSI_N): "N", UInt32(kVK_ANSI_O): "O", UInt32(kVK_ANSI_P): "P",
        UInt32(kVK_ANSI_Q): "Q", UInt32(kVK_ANSI_R): "R", UInt32(kVK_ANSI_S): "S", UInt32(kVK_ANSI_T): "T",
        UInt32(kVK_ANSI_U): "U", UInt32(kVK_ANSI_V): "V", UInt32(kVK_ANSI_W): "W", UInt32(kVK_ANSI_X): "X",
        UInt32(kVK_ANSI_Y): "Y", UInt32(kVK_ANSI_Z): "Z",
        UInt32(kVK_ANSI_0): "0", UInt32(kVK_ANSI_1): "1", UInt32(kVK_ANSI_2): "2", UInt32(kVK_ANSI_3): "3",
        UInt32(kVK_ANSI_4): "4", UInt32(kVK_ANSI_5): "5", UInt32(kVK_ANSI_6): "6", UInt32(kVK_ANSI_7): "7",
        UInt32(kVK_ANSI_8): "8", UInt32(kVK_ANSI_9): "9",
        UInt32(kVK_ANSI_Minus): "-", UInt32(kVK_ANSI_Equal): "=",
        UInt32(kVK_ANSI_LeftBracket): "[", UInt32(kVK_ANSI_RightBracket): "]",
        UInt32(kVK_ANSI_Semicolon): ";", UInt32(kVK_ANSI_Quote): "'",
        UInt32(kVK_ANSI_Comma): ",", UInt32(kVK_ANSI_Period): ".",
        UInt32(kVK_ANSI_Slash): "/", UInt32(kVK_ANSI_Backslash): "\\",
        UInt32(kVK_ANSI_Grave): "`",
        UInt32(kVK_F1): "F1", UInt32(kVK_F2): "F2", UInt32(kVK_F3): "F3", UInt32(kVK_F4): "F4",
        UInt32(kVK_F5): "F5", UInt32(kVK_F6): "F6", UInt32(kVK_F7): "F7", UInt32(kVK_F8): "F8",
        UInt32(kVK_F9): "F9", UInt32(kVK_F10): "F10", UInt32(kVK_F11): "F11", UInt32(kVK_F12): "F12",
        UInt32(kVK_F13): "F13", UInt32(kVK_F14): "F14", UInt32(kVK_F15): "F15", UInt32(kVK_F16): "F16",
        UInt32(kVK_F17): "F17", UInt32(kVK_F18): "F18", UInt32(kVK_F19): "F19", UInt32(kVK_F20): "F20"
    ]

    nonisolated private static let keyCodesByName: [String: UInt32] = Dictionary(
        uniqueKeysWithValues: keyNames.map { ($1.lowercased(), $0) }
    )

    nonisolated private static func keyName(for keyCode: UInt32) -> String {
        keyNames[keyCode] ?? "Key(\(keyCode))"
    }

    nonisolated private static func keyCode(for name: String) -> UInt32? {
        keyCodesByName[name.lowercased()]
    }
}
