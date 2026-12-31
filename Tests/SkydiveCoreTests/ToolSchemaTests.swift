import Foundation
import Testing
@testable import SkydiveCore

@Suite("ToolSchema")
struct ToolSchemaTests {
    private static let expectedToolNames: Set<String> = [
        "click",
        "double_click",
        "right_click",
        "drag",
        "scroll",
        "type_text",
        "press_key",
        "open_app",
        "open_url",
        "wait",
        "finish"
    ]

    private static let validSchemaTypes: Set<String> = [
        "OBJECT",
        "INTEGER",
        "NUMBER",
        "STRING",
        "ARRAY"
    ]

    private func assertUppercaseSchemaTypes(_ node: [String: Any]) {
        if let type = node["type"] as? String {
            #expect(Self.validSchemaTypes.contains(type))
        }
        if let properties = node["properties"] as? [String: [String: Any]] {
            for (_, property) in properties {
                assertUppercaseSchemaTypes(property)
            }
        }
        if let items = node["items"] as? [String: Any] {
            assertUppercaseSchemaTypes(items)
        }
    }

    @Test("All 11 declarations are present, BLOCKING, and use uppercase schema types")
    func declarationsAreCompleteAndValid() {
        let declarations = ToolSchema.allDeclarations
        #expect(declarations.count == 11)

        let names = Set(declarations.compactMap { $0["name"] as? String })
        #expect(names == Self.expectedToolNames)

        for decl in declarations {
            let name = decl["name"] as? String ?? "<missing>"
            #expect(decl["behavior"] as? String == "BLOCKING", "Expected BLOCKING for \(name)")

            let description = decl["description"] as? String ?? ""
            #expect(!description.isEmpty)
            if ["click", "double_click", "right_click", "drag", "scroll"].contains(name) {
                #expect(description.contains("0-1000"), "Expected 0-1000 in description for \(name)")
            }

            guard let parameters = decl["parameters"] as? [String: Any] else {
                Issue.record("Missing parameters dict for \(name)")
                continue
            }
            #expect(parameters["type"] as? String == "OBJECT")
            assertUppercaseSchemaTypes(parameters)
        }
    }

    @Test("Decodes valid arguments for all 11 tools and formats status descriptions")
    func decodesAllValidTools() throws {
        let click = try ToolSchema.decode(name: "click", args: ["x": .number(512), "y": .number(733)])
        #expect(click == .click(x: 512, y: 733))
        #expect(click.statusDescription == "Clicking (512, 733)…")

        let doubleClick = try ToolSchema.decode(name: "double_click", args: ["x": .number(0), "y": .number(1000)])
        #expect(doubleClick == .doubleClick(x: 0, y: 1000))
        #expect(doubleClick.statusDescription == "Double-clicking (0, 1000)…")

        let rightClick = try ToolSchema.decode(name: "right_click", args: ["x": .number(250), "y": .number(300)])
        #expect(rightClick == .rightClick(x: 250, y: 300))
        #expect(rightClick.statusDescription == "Right-clicking (250, 300)…")

        let drag = try ToolSchema.decode(
            name: "drag",
            args: ["from_x": .number(10), "from_y": .number(20), "to_x": .number(900), "to_y": .number(800)]
        )
        #expect(drag == .drag(fromX: 10, fromY: 20, toX: 900, toY: 800))
        #expect(drag.statusDescription == "Dragging (10, 20) to (900, 800)…")

        let scroll = try ToolSchema.decode(
            name: "scroll",
            args: ["x": .number(500), "y": .number(500), "direction": .string("down"), "amount": .number(5)]
        )
        #expect(scroll == .scroll(x: 500, y: 500, direction: .down, amount: 5))
        #expect(scroll.statusDescription == "Scrolling down…")

        let typeText = try ToolSchema.decode(name: "type_text", args: ["text": .string("hello world")])
        #expect(typeText == .typeText(text: "hello world"))
        #expect(typeText.statusDescription == "Typing…")

        let pressKey = try ToolSchema.decode(
            name: "press_key",
            args: ["key": .string("l"), "modifiers": .array([.string("cmd")])]
        )
        #expect(pressKey == .pressKey(key: "l", modifiers: ["cmd"]))
        #expect(pressKey.statusDescription == "Pressing cmd+l…")

        let pressKeyNoMods = try ToolSchema.decode(name: "press_key", args: ["key": .string("return")])
        #expect(pressKeyNoMods == .pressKey(key: "return", modifiers: []))
        #expect(pressKeyNoMods.statusDescription == "Pressing return…")

        let openApp = try ToolSchema.decode(name: "open_app", args: ["name": .string("  Notes  ")])
        #expect(openApp == .openApp(name: "Notes"))
        #expect(openApp.statusDescription == "Opening Notes…")

        let openURL = try ToolSchema.decode(name: "open_url", args: ["url": .string("https://example.com/docs")])
        #expect(openURL == .openURL(url: try #require(URL(string: "https://example.com/docs"))))
        #expect(openURL.statusDescription == "Opening example.com…")

        let wait = try ToolSchema.decode(name: "wait", args: ["seconds": .number(1.5)])
        #expect(wait == .wait(seconds: 1.5))
        #expect(wait.statusDescription == "Waiting 1.5s…")

        let finish = try ToolSchema.decode(name: "finish", args: ["summary": .string("Created note")])
        #expect(finish == .finish(summary: "Created note"))
        #expect(finish.statusDescription == "Finished: Created note")
    }

    @Test("Rejects missing arguments, wrong types, and unknown tools")
    func rejectsMissingWrongTypeAndUnknown() {
        #expect(throws: ToolDecodeError.unknownTool("launch_rocket")) {
            _ = try ToolSchema.decode(name: "launch_rocket", args: [:])
        }

        #expect(throws: ToolDecodeError.missingArgument(tool: "click", argument: "y")) {
            _ = try ToolSchema.decode(name: "click", args: ["x": .number(100)])
        }

        #expect(throws: ToolDecodeError.invalidType(tool: "click", argument: "x", expected: "integer")) {
            _ = try ToolSchema.decode(name: "click", args: ["x": .string("100"), "y": .number(200)])
        }

        #expect(throws: ToolDecodeError.invalidType(tool: "click", argument: "x", expected: "integer")) {
            _ = try ToolSchema.decode(name: "click", args: ["x": .number(100.5), "y": .number(200)])
        }

        #expect(throws: ToolDecodeError.invalidType(tool: "click", argument: "x", expected: "integer")) {
            _ = try ToolSchema.decode(name: "click", args: ["x": .bool(true), "y": .number(200)])
        }

        #expect(throws: ToolDecodeError.invalidType(tool: "wait", argument: "seconds", expected: "finite number")) {
            _ = try ToolSchema.decode(name: "wait", args: ["seconds": .bool(true)])
        }

        #expect(throws: ToolDecodeError.invalidType(tool: "press_key", argument: "modifiers", expected: "array of strings")) {
            _ = try ToolSchema.decode(name: "press_key", args: ["key": .string("a"), "modifiers": .array([.number(1)])])
        }
    }

    @Test("Rejects out-of-range coordinates, scroll amount, and wait seconds")
    func rejectsOutOfRangeValues() {
        #expect(throws: ToolDecodeError.outOfRange(tool: "click", argument: "x", value: "-1", allowed: "0...1000")) {
            _ = try ToolSchema.decode(name: "click", args: ["x": .number(-1), "y": .number(500)])
        }

        #expect(throws: ToolDecodeError.outOfRange(tool: "click", argument: "y", value: "1001", allowed: "0...1000")) {
            _ = try ToolSchema.decode(name: "click", args: ["x": .number(500), "y": .number(1001)])
        }

        #expect(throws: ToolDecodeError.outOfRange(tool: "scroll", argument: "amount", value: "0", allowed: "1...50")) {
            _ = try ToolSchema.decode(
                name: "scroll",
                args: ["x": .number(500), "y": .number(500), "direction": .string("up"), "amount": .number(0)]
            )
        }

        #expect(throws: ToolDecodeError.outOfRange(tool: "scroll", argument: "amount", value: "51", allowed: "1...50")) {
            _ = try ToolSchema.decode(
                name: "scroll",
                args: ["x": .number(500), "y": .number(500), "direction": .string("up"), "amount": .number(51)]
            )
        }

        #expect(throws: ToolDecodeError.outOfRange(tool: "scroll", argument: "direction", value: "diagonal", allowed: "up, down, left, right")) {
            _ = try ToolSchema.decode(
                name: "scroll",
                args: ["x": .number(500), "y": .number(500), "direction": .string("diagonal"), "amount": .number(3)]
            )
        }

        #expect(throws: ToolDecodeError.outOfRange(tool: "wait", argument: "seconds", value: "0.1", allowed: "0.2...5.0")) {
            _ = try ToolSchema.decode(name: "wait", args: ["seconds": .number(0.1)])
        }

        #expect(throws: ToolDecodeError.outOfRange(tool: "wait", argument: "seconds", value: "6.0", allowed: "0.2...5.0")) {
            _ = try ToolSchema.decode(name: "wait", args: ["seconds": .number(6.0)])
        }
    }

    @Test("Rejects non-http URLs, invalid keys/modifiers, and empty strings")
    func rejectsInvalidURLsKeysAndEmptyStrings() {
        #expect(throws: ToolDecodeError.invalidURLScheme(tool: "open_url", url: "file:///etc/passwd")) {
            _ = try ToolSchema.decode(name: "open_url", args: ["url": .string("file:///etc/passwd")])
        }

        #expect(throws: ToolDecodeError.invalidURLScheme(tool: "open_url", url: "javascript://alert(1)")) {
            _ = try ToolSchema.decode(name: "open_url", args: ["url": .string("javascript://alert(1)")])
        }

        #expect(throws: ToolDecodeError.invalidURLScheme(tool: "open_url", url: "https://")) {
            _ = try ToolSchema.decode(name: "open_url", args: ["url": .string("https://")])
        }

        #expect(throws: ToolDecodeError.emptyString(tool: "open_app", argument: "name")) {
            _ = try ToolSchema.decode(name: "open_app", args: ["name": .string("   \n\t ")])
        }

        #expect(throws: ToolDecodeError.emptyString(tool: "type_text", argument: "text")) {
            _ = try ToolSchema.decode(name: "type_text", args: ["text": .string("")])
        }

        do {
            _ = try ToolSchema.decode(name: "press_key", args: ["key": .string("return"), "modifiers": .array([.string("hyper")])])
            Issue.record("Expected unknown modifier error")
        } catch let error as ToolDecodeError {
            guard case .invalidKeyOrModifier(let tool, let reason) = error else {
                Issue.record("Unexpected error: \(error)")
                return
            }
            #expect(tool == "press_key")
            #expect(reason.contains("hyper"))
        } catch {
            Issue.record("Unexpected error type: \(error)")
        }

        do {
            _ = try ToolSchema.decode(name: "press_key", args: ["key": .string("notakey"), "modifiers": .array([.string("cmd")])])
            Issue.record("Expected unknown key error")
        } catch let error as ToolDecodeError {
            guard case .invalidKeyOrModifier(let tool, let reason) = error else {
                Issue.record("Unexpected error: \(error)")
                return
            }
            #expect(tool == "press_key")
            #expect(reason.contains("notakey"))
        } catch {
            Issue.record("Unexpected error type: \(error)")
        }
    }

    @Test("Supports decodeJSON with NSNumber bridging and decodeJSONData")
    func decodesFromJSONObjectAndData() throws {
        let action = try ToolSchema.decodeJSON(name: "click", jsonObject: ["x": NSNumber(value: 320), "y": NSNumber(value: 640)])
        #expect(action == .click(x: 320, y: 640))

        #expect(throws: ToolDecodeError.invalidType(tool: "click", argument: "x", expected: "integer")) {
            _ = try ToolSchema.decodeJSON(name: "click", jsonObject: ["x": NSNumber(value: true), "y": NSNumber(value: 640)])
        }

        let data = Data(#"{"id":"call-1","name":"open_app","args":{"name":"Safari"}}"#.utf8)
        let request = try ToolSchema.decodeJSONData(data)
        #expect(request == ToolCallRequest(id: "call-1", name: "open_app", args: ["name": .string("Safari")]))

        let badData = Data(#"{"id":123}"#.utf8)
        do {
            _ = try ToolSchema.decodeJSONData(badData)
            Issue.record("Expected malformedJSON error")
        } catch ToolDecodeError.malformedJSON {
            // Expected
        }
    }

    @Test("JSONValue round-trips through Codable and exposes typed accessors")
    func jsonValueCodableAndAccessors() throws {
        let value: JSONValue = .object([
            "str": .string("abc"),
            "num": .number(42),
            "frac": .number(1.5),
            "flag": .bool(true),
            "arr": .array([.null, .string("x")])
        ])
        let encoded = try JSONEncoder().encode(value)
        let decoded = try JSONDecoder().decode(JSONValue.self, from: encoded)
        #expect(decoded == value)

        let obj = try #require(decoded.objectValue)
        #expect(obj["str"]?.stringValue == "abc")
        #expect(obj["num"]?.intValue == 42)
        #expect(obj["frac"]?.intValue == nil)
        #expect(obj["frac"]?.numberValue == 1.5)
        #expect(obj["flag"]?.boolValue == true)
        #expect(obj["flag"]?.intValue == nil)
        #expect(obj["arr"]?.arrayValue?.first?.isNull == true)
    }
}
