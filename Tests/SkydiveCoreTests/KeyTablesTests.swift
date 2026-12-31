import CoreGraphics
import Testing
@testable import SkydiveCore

@Suite("KeyTables Tests")
struct KeyTablesTests {
    @Test("All letters a-z resolve to distinct US ANSI key codes")
    func lettersAZ() {
        let letters = "abcdefghijklmnopqrstuvwxyz".map(String.init)
        let codes = letters.compactMap { KeyTables.keyCode(for: $0) }
        #expect(codes.count == 26)
        #expect(Set(codes).count == 26)
        #expect(KeyTables.keyCode(for: "a") == 0x00)
        #expect(KeyTables.keyCode(for: "z") == 0x06)
    }

    @Test("All digits 0-9 resolve to distinct US ANSI key codes")
    func digits09() {
        let digits = "0123456789".map(String.init)
        let codes = digits.compactMap { KeyTables.keyCode(for: $0) }
        #expect(codes.count == 10)
        #expect(Set(codes).count == 10)
        #expect(KeyTables.keyCode(for: "0") == 0x1D)
        #expect(KeyTables.keyCode(for: "1") == 0x12)
    }

    @Test("Named special keys and aliases resolve accurately")
    func namedKeysAndAliases() {
        #expect(KeyTables.keyCode(for: "return") == 0x24)
        #expect(KeyTables.keyCode(for: "enter") == 0x24)
        #expect(KeyTables.keyCode(for: "tab") == 0x30)
        #expect(KeyTables.keyCode(for: "space") == 0x31)
        #expect(KeyTables.keyCode(for: "delete") == 0x33)
        #expect(KeyTables.keyCode(for: "backspace") == 0x33)
        #expect(KeyTables.keyCode(for: "esc") == 0x35)
        #expect(KeyTables.keyCode(for: "escape") == 0x35)
        #expect(KeyTables.keyCode(for: "forward_delete") == 0x75)
        #expect(KeyTables.keyCode(for: "forwarddelete") == 0x75)
        #expect(KeyTables.keyCode(for: "home") == 0x73)
        #expect(KeyTables.keyCode(for: "end") == 0x77)
        #expect(KeyTables.keyCode(for: "page_up") == 0x74)
        #expect(KeyTables.keyCode(for: "pageup") == 0x74)
        #expect(KeyTables.keyCode(for: "page_down") == 0x79)
        #expect(KeyTables.keyCode(for: "pagedown") == 0x79)
    }

    @Test("Arrow keys resolve with both short and arrow_ prefixes")
    func arrowKeys() {
        #expect(KeyTables.keyCode(for: "left") == 0x7B)
        #expect(KeyTables.keyCode(for: "arrow_left") == 0x7B)
        #expect(KeyTables.keyCode(for: "right") == 0x7C)
        #expect(KeyTables.keyCode(for: "arrow_right") == 0x7C)
        #expect(KeyTables.keyCode(for: "down") == 0x7D)
        #expect(KeyTables.keyCode(for: "arrow_down") == 0x7D)
        #expect(KeyTables.keyCode(for: "up") == 0x7E)
        #expect(KeyTables.keyCode(for: "arrow_up") == 0x7E)
    }

    @Test("Function keys f1-f12 resolve to distinct key codes")
    func functionKeys() {
        let keys = (1...12).map { "f\($0)" }
        let codes = keys.compactMap { KeyTables.keyCode(for: $0) }
        #expect(codes.count == 12)
        #expect(Set(codes).count == 12)
        #expect(KeyTables.keyCode(for: "f1") == 0x7A)
        #expect(KeyTables.keyCode(for: "f12") == 0x6F)
    }

    @Test("Common symbols resolve accurately")
    func symbols() {
        let symbols = ["-", "=", "[", "]", "\\", ";", "'", ",", ".", "/", "`"]
        let codes = symbols.compactMap { KeyTables.keyCode(for: $0) }
        #expect(codes.count == symbols.count)
        #expect(Set(codes).count == symbols.count)
    }

    @Test("Key and modifier lookups are case-insensitive and trimmed")
    func caseInsensitivityAndTrimming() throws {
        #expect(KeyTables.keyCode(for: "  RETURN ") == 0x24)
        #expect(KeyTables.keyCode(for: "\tEscape\n") == 0x35)
        #expect(KeyTables.keyCode(for: "F10") == 0x6D)

        let flags = try KeyTables.modifiers(from: [" CMD ", "Opt", "CTRL", "shift", "Meta", "Super", "Alt"])
        #expect(flags == [.command, .option, .control, .shift])
        #expect(flags.cgEventFlags.contains(.maskCommand))
        #expect(flags.cgEventFlags.contains(.maskAlternate))
        #expect(flags.cgEventFlags.contains(.maskControl))
        #expect(flags.cgEventFlags.contains(.maskShift))
    }

    @Test("resolveCombo combines key code and modifiers")
    func resolveComboSuccess() throws {
        let combo = try KeyTables.resolveCombo(key: "c", modifiers: ["command", "shift"])
        #expect(combo.keyCode == 0x08)
        #expect(combo.modifiers == [.command, .shift])
    }

    @Test("Unknown key and unknown modifier throw descriptive errors")
    func errorHandling() {
        #expect(throws: KeyTableError.unknownKey("nonexistent")) {
            try KeyTables.resolveCombo(key: "nonexistent", modifiers: ["cmd"])
        }

        #expect(throws: KeyTableError.unknownModifier("hyper")) {
            try KeyTables.modifiers(from: ["cmd", "hyper"])
        }

        #expect(throws: KeyTableError.unknownModifier("badmod")) {
            try KeyTables.resolveCombo(key: "a", modifiers: ["badmod"])
        }

        #expect(KeyTables.keyCode(for: "") == nil)
    }
}
