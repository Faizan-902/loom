import CoreFoundation
import Foundation

/// Cardinal scroll directions accepted by the `scroll` tool.
public enum ScrollDirection: String, Sendable, Equatable, CaseIterable {
    case up
    case down
    case left
    case right
}

/// Validated, strongly typed desktop actions decoded from model tool calls.
public enum AgentAction: Sendable, Equatable {
    case click(x: Int, y: Int)
    case doubleClick(x: Int, y: Int)
    case rightClick(x: Int, y: Int)
    case drag(fromX: Int, fromY: Int, toX: Int, toY: Int)
    case scroll(x: Int, y: Int, direction: ScrollDirection, amount: Int)
    case typeText(text: String)
    case pressKey(key: String, modifiers: [String])
    case openApp(name: String)
    case openURL(url: URL)
    case wait(seconds: Double)
    case finish(summary: String)

    /// Concise, user-facing HUD status description for this action.
    public var statusDescription: String {
        switch self {
        case .click(let x, let y):
            return "Clicking (\(x), \(y))…"
        case .doubleClick(let x, let y):
            return "Double-clicking (\(x), \(y))…"
        case .rightClick(let x, let y):
            return "Right-clicking (\(x), \(y))…"
        case .drag(let fromX, let fromY, let toX, let toY):
            return "Dragging (\(fromX), \(fromY)) to (\(toX), \(toY))…"
        case .scroll(_, _, let direction, _):
            return "Scrolling \(direction.rawValue)…"
        case .typeText:
            return "Typing…"
        case .pressKey(let key, let modifiers):
            if modifiers.isEmpty {
                return "Pressing \(key)…"
            }
            return "Pressing \((modifiers + [key]).joined(separator: "+"))…"
        case .openApp(let name):
            return "Opening \(name)…"
        case .openURL(let url):
            let label = (url.host?.isEmpty == false) ? url.host! : url.absoluteString
            return "Opening \(label)…"
        case .wait(let seconds):
            let formatted: String
            if seconds.rounded() == seconds {
                formatted = "\(Int(seconds))"
            } else {
                formatted = String(format: "%.1f", locale: Locale(identifier: "en_US_POSIX"), seconds)
            }
            return "Waiting \(formatted)s…"
        case .finish(let summary):
            return summary.isEmpty ? "Finished" : "Finished: \(summary)"
        }
    }
}

/// Raw function call request received from the Gemini Live server.
public struct ToolCallRequest: Sendable, Equatable {
    public let id: String
    public let name: String
    public let args: [String: JSONValue]

    public init(id: String, name: String, args: [String: JSONValue]) {
        self.id = id
        self.name = name
        self.args = args
    }
}

/// Strict, `Sendable` JSON value representation with typed accessors.
public enum JSONValue: Sendable, Equatable, Codable {
    case string(String)
    case number(Double)
    case bool(Bool)
    case array([JSONValue])
    case object([String: JSONValue])
    case null

    public var stringValue: String? {
        guard case .string(let value) = self else { return nil }
        return value
    }

    public var numberValue: Double? {
        guard case .number(let value) = self, value.isFinite else { return nil }
        return value
    }

    public var intValue: Int? {
        guard case .number(let value) = self, value.isFinite else { return nil }
        return Int(exactly: value)
    }

    public var boolValue: Bool? {
        guard case .bool(let value) = self else { return nil }
        return value
    }

    public var arrayValue: [JSONValue]? {
        guard case .array(let value) = self else { return nil }
        return value
    }

    public var objectValue: [String: JSONValue]? {
        guard case .object(let value) = self else { return nil }
        return value
    }

    public var isNull: Bool {
        if case .null = self { return true }
        return false
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if container.decodeNil() {
            self = .null
        } else if let boolVal = try? container.decode(Bool.self) {
            self = .bool(boolVal)
        } else if let doubleVal = try? container.decode(Double.self) {
            guard doubleVal.isFinite else {
                throw DecodingError.dataCorruptedError(
                    in: container,
                    debugDescription: "Non-finite JSON number is not supported."
                )
            }
            self = .number(doubleVal)
        } else if let stringVal = try? container.decode(String.self) {
            self = .string(stringVal)
        } else if let arrayVal = try? container.decode([JSONValue].self) {
            self = .array(arrayVal)
        } else if let objectVal = try? container.decode([String: JSONValue].self) {
            self = .object(objectVal)
        } else {
            throw DecodingError.dataCorruptedError(
                in: container,
                debugDescription: "Unsupported JSON value."
            )
        }
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .string(let value):
            try container.encode(value)
        case .number(let value):
            guard value.isFinite else {
                throw EncodingError.invalidValue(
                    value,
                    EncodingError.Context(
                        codingPath: encoder.codingPath,
                        debugDescription: "Cannot encode non-finite JSON number."
                    )
                )
            }
            try container.encode(value)
        case .bool(let value):
            try container.encode(value)
        case .array(let value):
            try container.encode(value)
        case .object(let value):
            try container.encode(value)
        case .null:
            try container.encodeNil()
        }
    }

    /// Converts an untyped `JSONSerialization` value into a `JSONValue`, distinguishing `Bool` from numeric `NSNumber`.
    public static func from(any value: Any) throws -> JSONValue {
        if value is NSNull {
            return .null
        }
        if let stringVal = value as? String {
            return .string(stringVal)
        }
        if let number = value as? NSNumber {
            if CFGetTypeID(number) == CFBooleanGetTypeID() {
                return .bool(number.boolValue)
            }
            let doubleVal = number.doubleValue
            guard doubleVal.isFinite else {
                throw ConversionError.unsupportedValue("Non-finite number")
            }
            return .number(doubleVal)
        }
        if let boolVal = value as? Bool {
            return .bool(boolVal)
        }
        if let intVal = value as? Int {
            return .number(Double(intVal))
        }
        if let doubleVal = value as? Double {
            guard doubleVal.isFinite else {
                throw ConversionError.unsupportedValue("Non-finite number")
            }
            return .number(doubleVal)
        }
        if let arrayVal = value as? [Any] {
            return .array(try arrayVal.map { try JSONValue.from(any: $0) })
        }
        if let dictVal = value as? [String: Any] {
            var mapped: [String: JSONValue] = [:]
            mapped.reserveCapacity(dictVal.count)
            for (key, elem) in dictVal {
                mapped[key] = try JSONValue.from(any: elem)
            }
            return .object(mapped)
        }
        throw ConversionError.unsupportedValue(String(describing: type(of: value)))
    }

    private enum ConversionError: Error {
        case unsupportedValue(String)
    }
}

/// Errors produced when decoding or validating model tool calls.
public enum ToolDecodeError: Error, Sendable, Equatable, LocalizedError {
    case unknownTool(String)
    case missingArgument(tool: String, argument: String)
    case invalidType(tool: String, argument: String, expected: String)
    case outOfRange(tool: String, argument: String, value: String, allowed: String)
    case invalidURLScheme(tool: String, url: String)
    case invalidKeyOrModifier(tool: String, reason: String)
    case emptyString(tool: String, argument: String)
    case malformedJSON(String)

    public var errorDescription: String? {
        switch self {
        case .unknownTool(let name):
            return "Unknown tool: '\(name)'"
        case .missingArgument(let tool, let argument):
            return "Tool '\(tool)' is missing required argument '\(argument)'"
        case .invalidType(let tool, let argument, let expected):
            return "Tool '\(tool)' argument '\(argument)' must be \(expected)"
        case .outOfRange(let tool, let argument, let value, let allowed):
            return "Tool '\(tool)' argument '\(argument)' value '\(value)' is outside allowed range \(allowed)"
        case .invalidURLScheme(let tool, let url):
            return "Tool '\(tool)' requires an http or https URL with a non-empty host; got '\(url)'"
        case .invalidKeyOrModifier(let tool, let reason):
            return "Tool '\(tool)' has invalid key or modifier: \(reason)"
        case .emptyString(let tool, let argument):
            return "Tool '\(tool)' argument '\(argument)' must not be empty"
        case .malformedJSON(let detail):
            return "Malformed tool call JSON: \(detail)"
        }
    }
}

/// Gemini Live API function declarations and strict action decoder/validator.
public enum ToolSchema {
    private static let coordinateRange = 0...1000
    private static let scrollAmountRange = 1...50
    private static let waitSecondsRange = 0.2...5.0

    /// All 11 blocking Gemini `functionDeclarations` dictionaries using uppercase schema types.
    public static var allDeclarations: [[String: Any]] {
        [
            [
                "name": "click",
                "description": "Click once at normalized 0-1000 screen coordinates (top-left is 0, 0; bottom-right is 1000, 1000).",
                "behavior": "BLOCKING",
                "parameters": [
                    "type": "OBJECT",
                    "properties": [
                        "x": ["type": "INTEGER", "description": "Horizontal coordinate in normalized 0-1000 space."],
                        "y": ["type": "INTEGER", "description": "Vertical coordinate in normalized 0-1000 space."]
                    ],
                    "required": ["x", "y"]
                ]
            ],
            [
                "name": "double_click",
                "description": "Double-click at normalized 0-1000 screen coordinates (top-left is 0, 0; bottom-right is 1000, 1000).",
                "behavior": "BLOCKING",
                "parameters": [
                    "type": "OBJECT",
                    "properties": [
                        "x": ["type": "INTEGER", "description": "Horizontal coordinate in normalized 0-1000 space."],
                        "y": ["type": "INTEGER", "description": "Vertical coordinate in normalized 0-1000 space."]
                    ],
                    "required": ["x", "y"]
                ]
            ],
            [
                "name": "right_click",
                "description": "Right-click (context click) at normalized 0-1000 screen coordinates (top-left is 0, 0; bottom-right is 1000, 1000).",
                "behavior": "BLOCKING",
                "parameters": [
                    "type": "OBJECT",
                    "properties": [
                        "x": ["type": "INTEGER", "description": "Horizontal coordinate in normalized 0-1000 space."],
                        "y": ["type": "INTEGER", "description": "Vertical coordinate in normalized 0-1000 space."]
                    ],
                    "required": ["x", "y"]
                ]
            ],
            [
                "name": "drag",
                "description": "Click and drag from one normalized 0-1000 screen coordinate to another.",
                "behavior": "BLOCKING",
                "parameters": [
                    "type": "OBJECT",
                    "properties": [
                        "from_x": ["type": "INTEGER", "description": "Start horizontal coordinate in normalized 0-1000 space."],
                        "from_y": ["type": "INTEGER", "description": "Start vertical coordinate in normalized 0-1000 space."],
                        "to_x": ["type": "INTEGER", "description": "End horizontal coordinate in normalized 0-1000 space."],
                        "to_y": ["type": "INTEGER", "description": "End vertical coordinate in normalized 0-1000 space."]
                    ],
                    "required": ["from_x", "from_y", "to_x", "to_y"]
                ]
            ],
            [
                "name": "scroll",
                "description": "Scroll at normalized 0-1000 screen coordinates in the given direction.",
                "behavior": "BLOCKING",
                "parameters": [
                    "type": "OBJECT",
                    "properties": [
                        "x": ["type": "INTEGER", "description": "Horizontal coordinate in normalized 0-1000 space."],
                        "y": ["type": "INTEGER", "description": "Vertical coordinate in normalized 0-1000 space."],
                        "direction": [
                            "type": "STRING",
                            "enum": ScrollDirection.allCases.map(\.rawValue),
                            "description": "Scroll direction."
                        ],
                        "amount": [
                            "type": "INTEGER",
                            "description": "Scroll notch count between 1 and 50."
                        ]
                    ],
                    "required": ["x", "y", "direction", "amount"]
                ]
            ],
            [
                "name": "type_text",
                "description": "Type literal text into the currently focused field. Never enter passwords or credentials.",
                "behavior": "BLOCKING",
                "parameters": [
                    "type": "OBJECT",
                    "properties": [
                        "text": ["type": "STRING", "description": "Non-empty text to type."]
                    ],
                    "required": ["text"]
                ]
            ],
            [
                "name": "press_key",
                "description": "Press a key with optional modifier keys (for example cmd, shift, option, control).",
                "behavior": "BLOCKING",
                "parameters": [
                    "type": "OBJECT",
                    "properties": [
                        "key": ["type": "STRING", "description": "Key name such as return, tab, escape, space, a-z, or f1-f12."],
                        "modifiers": [
                            "type": "ARRAY",
                            "items": ["type": "STRING"],
                            "description": "Optional modifier key names (cmd, command, opt, option, alt, ctrl, control, shift)."
                        ]
                    ],
                    "required": ["key"]
                ]
            ],
            [
                "name": "open_app",
                "description": "Launch or activate a macOS application by name.",
                "behavior": "BLOCKING",
                "parameters": [
                    "type": "OBJECT",
                    "properties": [
                        "name": ["type": "STRING", "description": "Non-empty application name, e.g. Notes or Safari."]
                    ],
                    "required": ["name"]
                ]
            ],
            [
                "name": "open_url",
                "description": "Open an http or https URL in the default browser.",
                "behavior": "BLOCKING",
                "parameters": [
                    "type": "OBJECT",
                    "properties": [
                        "url": ["type": "STRING", "description": "Valid http or https URL with a non-empty host."]
                    ],
                    "required": ["url"]
                ]
            ],
            [
                "name": "wait",
                "description": "Pause briefly between 0.2 and 5.0 seconds for UI updates to settle.",
                "behavior": "BLOCKING",
                "parameters": [
                    "type": "OBJECT",
                    "properties": [
                        "seconds": ["type": "NUMBER", "description": "Duration in seconds between 0.2 and 5.0."]
                    ],
                    "required": ["seconds"]
                ]
            ],
            [
                "name": "finish",
                "description": "Mark the current user request complete with a brief summary.",
                "behavior": "BLOCKING",
                "parameters": [
                    "type": "OBJECT",
                    "properties": [
                        "summary": ["type": "STRING", "description": "Concise summary of what was accomplished."]
                    ],
                    "required": ["summary"]
                ]
            ]
        ]
    }

    /// Decodes and strictly validates a tool call name and typed JSON arguments into an `AgentAction`.
    public static func decode(name: String, args: [String: JSONValue]) throws -> AgentAction {
        switch name {
        case "click":
            let x = try requireInt(tool: name, argument: "x", in: coordinateRange, args: args)
            let y = try requireInt(tool: name, argument: "y", in: coordinateRange, args: args)
            return .click(x: x, y: y)

        case "double_click":
            let x = try requireInt(tool: name, argument: "x", in: coordinateRange, args: args)
            let y = try requireInt(tool: name, argument: "y", in: coordinateRange, args: args)
            return .doubleClick(x: x, y: y)

        case "right_click":
            let x = try requireInt(tool: name, argument: "x", in: coordinateRange, args: args)
            let y = try requireInt(tool: name, argument: "y", in: coordinateRange, args: args)
            return .rightClick(x: x, y: y)

        case "drag":
            let fromX = try requireInt(tool: name, argument: "from_x", in: coordinateRange, args: args)
            let fromY = try requireInt(tool: name, argument: "from_y", in: coordinateRange, args: args)
            let toX = try requireInt(tool: name, argument: "to_x", in: coordinateRange, args: args)
            let toY = try requireInt(tool: name, argument: "to_y", in: coordinateRange, args: args)
            return .drag(fromX: fromX, fromY: fromY, toX: toX, toY: toY)

        case "scroll":
            let x = try requireInt(tool: name, argument: "x", in: coordinateRange, args: args)
            let y = try requireInt(tool: name, argument: "y", in: coordinateRange, args: args)
            let rawDirection = try requireString(tool: name, argument: "direction", args: args)
            let normalizedDirection = rawDirection.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            guard let direction = ScrollDirection(rawValue: normalizedDirection) else {
                throw ToolDecodeError.outOfRange(
                    tool: name,
                    argument: "direction",
                    value: rawDirection,
                    allowed: ScrollDirection.allCases.map(\.rawValue).joined(separator: ", ")
                )
            }
            let amount = try requireInt(tool: name, argument: "amount", in: scrollAmountRange, args: args)
            return .scroll(x: x, y: y, direction: direction, amount: amount)

        case "type_text":
            let text = try requireString(tool: name, argument: "text", args: args)
            guard !text.isEmpty else {
                throw ToolDecodeError.emptyString(tool: name, argument: "text")
            }
            return .typeText(text: text)

        case "press_key":
            let rawKey = try requireString(tool: name, argument: "key", args: args)
            let trimmedKey = rawKey.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmedKey.isEmpty else {
                throw ToolDecodeError.emptyString(tool: name, argument: "key")
            }
            let modifiers = try optionalStringArray(tool: name, argument: "modifiers", args: args)
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            do {
                _ = try KeyTables.resolveCombo(key: trimmedKey, modifiers: modifiers)
            } catch {
                throw ToolDecodeError.invalidKeyOrModifier(tool: name, reason: error.localizedDescription)
            }
            return .pressKey(key: trimmedKey, modifiers: modifiers)

        case "open_app":
            let rawName = try requireString(tool: name, argument: "name", args: args)
            let trimmedName = rawName.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmedName.isEmpty else {
                throw ToolDecodeError.emptyString(tool: name, argument: "name")
            }
            return .openApp(name: trimmedName)

        case "open_url":
            let rawURL = try requireString(tool: name, argument: "url", args: args)
            let trimmedURL = rawURL.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmedURL.isEmpty else {
                throw ToolDecodeError.emptyString(tool: name, argument: "url")
            }
            guard let components = URLComponents(string: trimmedURL),
                  let scheme = components.scheme?.lowercased(),
                  scheme == "http" || scheme == "https",
                  let host = components.host?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !host.isEmpty,
                  let url = URL(string: trimmedURL) else {
                throw ToolDecodeError.invalidURLScheme(tool: name, url: rawURL)
            }
            return .openURL(url: url)

        case "wait":
            let seconds = try requireDouble(tool: name, argument: "seconds", args: args)
            guard waitSecondsRange.contains(seconds) else {
                throw ToolDecodeError.outOfRange(
                    tool: name,
                    argument: "seconds",
                    value: String(seconds),
                    allowed: "\(waitSecondsRange.lowerBound)...\(waitSecondsRange.upperBound)"
                )
            }
            return .wait(seconds: seconds)

        case "finish":
            let summary = try requireString(tool: name, argument: "summary", args: args)
            return .finish(summary: summary)

        default:
            throw ToolDecodeError.unknownTool(name)
        }
    }

    /// Converts an untyped `[String: Any]` dictionary (e.g. from `JSONSerialization`) and decodes it.
    public static func decodeJSON(name: String, jsonObject: [String: Any]) throws -> AgentAction {
        var typedArgs: [String: JSONValue] = [:]
        typedArgs.reserveCapacity(jsonObject.count)
        for (key, value) in jsonObject {
            do {
                typedArgs[key] = try JSONValue.from(any: value)
            } catch {
                throw ToolDecodeError.invalidType(tool: name, argument: key, expected: "valid JSON value")
            }
        }
        return try decode(name: name, args: typedArgs)
    }

    /// Decodes raw JSON data containing `{ "id": String, "name": String, "args": { ... } }` into a `ToolCallRequest`.
    public static func decodeJSONData(_ data: Data) throws -> ToolCallRequest {
        do {
            let raw = try JSONDecoder().decode(RawToolCallRequest.self, from: data)
            return ToolCallRequest(id: raw.id, name: raw.name, args: raw.args ?? [:])
        } catch {
            throw ToolDecodeError.malformedJSON(error.localizedDescription)
        }
    }

    private struct RawToolCallRequest: Decodable {
        let id: String
        let name: String
        let args: [String: JSONValue]?
    }

    private static func requireValue(
        tool: String,
        argument: String,
        args: [String: JSONValue]
    ) throws -> JSONValue {
        guard let value = args[argument] else {
            throw ToolDecodeError.missingArgument(tool: tool, argument: argument)
        }
        return value
    }

    private static func requireInt(
        tool: String,
        argument: String,
        in range: ClosedRange<Int>,
        args: [String: JSONValue]
    ) throws -> Int {
        let value = try requireValue(tool: tool, argument: argument, args: args)
        guard let intValue = value.intValue else {
            throw ToolDecodeError.invalidType(tool: tool, argument: argument, expected: "integer")
        }
        guard range.contains(intValue) else {
            throw ToolDecodeError.outOfRange(
                tool: tool,
                argument: argument,
                value: String(intValue),
                allowed: "\(range.lowerBound)...\(range.upperBound)"
            )
        }
        return intValue
    }

    private static func requireDouble(
        tool: String,
        argument: String,
        args: [String: JSONValue]
    ) throws -> Double {
        let value = try requireValue(tool: tool, argument: argument, args: args)
        guard let numberValue = value.numberValue else {
            throw ToolDecodeError.invalidType(tool: tool, argument: argument, expected: "finite number")
        }
        return numberValue
    }

    private static func requireString(
        tool: String,
        argument: String,
        args: [String: JSONValue]
    ) throws -> String {
        let value = try requireValue(tool: tool, argument: argument, args: args)
        guard let stringValue = value.stringValue else {
            throw ToolDecodeError.invalidType(tool: tool, argument: argument, expected: "string")
        }
        return stringValue
    }

    private static func optionalStringArray(
        tool: String,
        argument: String,
        args: [String: JSONValue]
    ) throws -> [String] {
        guard let value = args[argument], !value.isNull else {
            return []
        }
        guard let items = value.arrayValue else {
            throw ToolDecodeError.invalidType(tool: tool, argument: argument, expected: "array of strings")
        }
        var strings: [String] = []
        strings.reserveCapacity(items.count)
        for item in items {
            guard let stringItem = item.stringValue else {
                throw ToolDecodeError.invalidType(tool: tool, argument: argument, expected: "array of strings")
            }
            strings.append(stringItem)
        }
        return strings
    }
}
