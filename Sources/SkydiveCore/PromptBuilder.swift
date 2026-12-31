import Foundation

/// Parsed messages delivered by the Gemini Live WebSocket server.
public enum ServerMessage: Sendable, Equatable {
    case setupComplete
    case inputTranscription(text: String)
    case outputTranscription(text: String)
    case modelAudioReceived(byteCount: Int)
    case interrupted
    case turnComplete
    case toolCall([ToolCallRequest])
    case toolCallCancellation(ids: [String])
    case error(code: Int?, message: String)
    case unknown
}

/// Wire protocol builder and parser for Gemini Live `BidiGenerateContent` WebSocket sessions.
public enum PromptBuilder {
    public static let defaultModelID = "gemini-4-live"
    public static let fallbackModelIDs = [
        "gemini-4-live",
        "gemini-3.8-live",
        "gemini-2.5-flash-native-audio-preview-12-2025"
    ]

    private static let apiKeyAllowedCharacters = CharacterSet(
        charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~"
    )

    /// System instruction sent inside the Live API `setup` handshake.
    public static let systemPrompt = """
    You are Skydive, a voice-controlled assistant operating the user's Mac.
    You receive live screen frames at up to 1 FPS together with the user's voice audio.
    All pointer coordinates use a normalized 0-1000 coordinate system where (0, 0) is the top-left corner and (1000, 1000) is the bottom-right corner of the active display.

    Rules:
    - Before each tool call, announce your next action in one short sentence.
    - Execute one step at a time, then verify the result using the next screen frame before deciding the next step.
    - Ask the user for explicit confirmation before any destructive or irreversible action (such as delete, send, purchase, or overwrite).
    - Never enter passwords, passcodes, API keys, or other credentials; when a login or credential prompt appears, pause and ask the user to take over.
    - Keep spoken updates concise and direct.
    - When the user's task is complete, call the finish tool with a brief summary.
    """

    /// Builds the authenticated Gemini Live WebSocket URL. Never log this URL because it contains the API key.
    public static func endpointURL(apiKey: String) -> URL? {
        let trimmed = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              let escapedKey = trimmed.addingPercentEncoding(withAllowedCharacters: apiKeyAllowedCharacters) else {
            return nil
        }

        var components = URLComponents()
        components.scheme = "wss"
        components.host = "generativelanguage.googleapis.com"
        components.path = "/ws/google.ai.generativelanguage.v1beta.GenerativeService.BidiGenerateContent"
        components.percentEncodedQuery = "key=\(escapedKey)"
        return components.url
    }

    /// Serializes the initial `setup` payload for the Gemini Live API.
    public static func buildSetupJSON(
        modelID: String = defaultModelID,
        systemPrompt: String = PromptBuilder.systemPrompt
    ) throws -> Data {
        let normalizedModel = normalizeModelID(modelID)
        let payload: [String: Any] = [
            "setup": [
                "model": normalizedModel,
                "generationConfig": [
                    "responseModalities": ["AUDIO"]
                ],
                "systemInstruction": [
                    "parts": [
                        ["text": systemPrompt]
                    ]
                ],
                "inputAudioTranscription": [String: Any](),
                "outputAudioTranscription": [String: Any](),
                "tools": [
                    [
                        "functionDeclarations": ToolSchema.allDeclarations
                    ]
                ]
            ]
        ]
        return try JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys])
    }

    /// Serializes a realtime 16-bit PCM audio chunk.
    public static func buildAudioInputJSON(pcmData: Data, sampleRate: Int = 16000) throws -> Data {
        let payload: [String: Any] = [
            "realtimeInput": [
                "audio": [
                    "mimeType": "audio/pcm;rate=\(sampleRate)",
                    "data": pcmData.base64EncodedString()
                ]
            ]
        ]
        return try JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys])
    }

    /// Serializes a realtime JPEG screen frame.
    public static func buildVideoInputJSON(jpegData: Data) throws -> Data {
        let payload: [String: Any] = [
            "realtimeInput": [
                "video": [
                    "mimeType": "image/jpeg",
                    "data": jpegData.base64EncodedString()
                ]
            ]
        ]
        return try JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys])
    }

    /// Serializes a realtime plain-text prompt turn.
    public static func buildTextInputJSON(text: String) throws -> Data {
        let payload: [String: Any] = [
            "realtimeInput": [
                "text": text
            ]
        ]
        return try JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys])
    }

    /// Serializes a blocking function response back to the Gemini Live API.
    public static func buildToolResponseJSON(
        callID: String,
        name: String,
        output: String
    ) throws -> Data {
        let payload: [String: Any] = [
            "toolResponse": [
                "functionResponses": [
                    [
                        "id": callID,
                        "name": name,
                        "response": [
                            "output": output
                        ]
                    ]
                ]
            ]
        ]
        return try JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys])
    }

    /// Parses one server WebSocket JSON frame into zero or more semantic `ServerMessage` events.
    public static func parseServerMessages(from data: Data) -> [ServerMessage] {
        guard let root = try? JSONDecoder().decode([String: JSONValue].self, from: data) else {
            return [.unknown]
        }

        var messages: [ServerMessage] = []

        if let errorObj = root["error"]?.objectValue {
            let code = errorObj["code"]?.intValue
            let message = errorObj["message"]?.stringValue ?? "Unknown server error"
            messages.append(.error(code: code, message: message))
        }

        if root["setupComplete"] != nil {
            messages.append(.setupComplete)
        }

        if let serverContent = root["serverContent"]?.objectValue {
            if let inputText = serverContent["inputTranscription"]?.objectValue?["text"]?.stringValue {
                messages.append(.inputTranscription(text: inputText))
            }

            if let outputText = serverContent["outputTranscription"]?.objectValue?["text"]?.stringValue {
                messages.append(.outputTranscription(text: outputText))
            }

            let audioBytes = countModelAudioBytes(in: serverContent)
            if audioBytes > 0 {
                messages.append(.modelAudioReceived(byteCount: audioBytes))
            }

            if serverContent["interrupted"]?.boolValue == true {
                messages.append(.interrupted)
            }

            if serverContent["turnComplete"]?.boolValue == true {
                messages.append(.turnComplete)
            }
        }

        if let functionCalls = root["toolCall"]?.objectValue?["functionCalls"]?.arrayValue {
            var requests: [ToolCallRequest] = []
            requests.reserveCapacity(functionCalls.count)
            for item in functionCalls {
                guard let call = item.objectValue,
                      let name = call["name"]?.stringValue else {
                    continue
                }
                let id = call["id"]?.stringValue ?? ""
                let args = call["args"]?.objectValue ?? [:]
                requests.append(ToolCallRequest(id: id, name: name, args: args))
            }
            if !requests.isEmpty {
                messages.append(.toolCall(requests))
            }
        }

        if let cancelledIDs = root["toolCallCancellation"]?.objectValue?["ids"]?.arrayValue {
            let ids = cancelledIDs.compactMap(\.stringValue)
            messages.append(.toolCallCancellation(ids: ids))
        }

        return messages.isEmpty ? [.unknown] : messages
    }

    private static func normalizeModelID(_ modelID: String) -> String {
        let trimmed = modelID.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.hasPrefix("models/") {
            return trimmed
        }
        return "models/\(trimmed)"
    }

    private static func countModelAudioBytes(in serverContent: [String: JSONValue]) -> Int {
        guard let parts = serverContent["modelTurn"]?.objectValue?["parts"]?.arrayValue else {
            return 0
        }

        var totalBytes = 0
        for part in parts {
            guard let inlineData = part.objectValue?["inlineData"]?.objectValue,
                  let mimeType = inlineData["mimeType"]?.stringValue?.lowercased(),
                  mimeType.hasPrefix("audio/"),
                  let base64 = inlineData["data"]?.stringValue,
                  let decoded = Data(base64Encoded: base64) else {
                continue
            }
            totalBytes += decoded.count
        }
        return totalBytes
    }
}
