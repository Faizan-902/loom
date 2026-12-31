import Foundation
import Testing
@testable import SkydiveCore

@Suite("PromptBuilder")
struct PromptBuilderTests {
    @Test("Builds escaped Gemini Live WebSocket URL and rejects empty keys")
    func buildsEndpointURL() throws {
        #expect(PromptBuilder.endpointURL(apiKey: "   ") == nil)

        let url = try #require(PromptBuilder.endpointURL(apiKey: "abc+123&x=y"))
        #expect(url.scheme == "wss")
        #expect(url.host == "generativelanguage.googleapis.com")
        #expect(url.path == "/ws/google.ai.generativelanguage.v1beta.GenerativeService.BidiGenerateContent")
        #expect(url.absoluteString == "wss://generativelanguage.googleapis.com/ws/google.ai.generativelanguage.v1beta.GenerativeService.BidiGenerateContent?key=abc%2B123%26x%3Dy")
    }

    @Test("Setup JSON includes normalized model prefix, AUDIO modality, transcriptions, 11 blocking tools, and safety prompt")
    func buildsSetupJSON() throws {
        #expect(PromptBuilder.defaultModelID == "gemini-4-live")
        #expect(PromptBuilder.fallbackModelIDs == [
            "gemini-4-live",
            "gemini-3.8-live",
            "gemini-2.5-flash-native-audio-preview-12-2025"
        ])

        for inputModel in ["gemini-4-live", "models/gemini-4-live"] {
            let data = try PromptBuilder.buildSetupJSON(modelID: inputModel)
            let root = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
            let setup = try #require(root["setup"] as? [String: Any])

            #expect(setup["model"] as? String == "models/gemini-4-live")

            let genConfig = try #require(setup["generationConfig"] as? [String: Any])
            #expect(genConfig["responseModalities"] as? [String] == ["AUDIO"])

            #expect(setup["inputAudioTranscription"] as? [String: Any] != nil)
            #expect(setup["outputAudioTranscription"] as? [String: Any] != nil)

            let sys = try #require(setup["systemInstruction"] as? [String: Any])
            let parts = try #require(sys["parts"] as? [[String: Any]])
            let promptText = try #require(parts.first?["text"] as? String)
            #expect(promptText.contains("1 FPS"))
            #expect(promptText.contains("0-1000"))
            #expect(promptText.contains("one short sentence"))
            #expect(promptText.contains("verify"))
            #expect(promptText.contains("delete"))
            #expect(promptText.contains("send"))
            #expect(promptText.contains("purchase"))
            #expect(promptText.contains("overwrite"))
            #expect(promptText.contains("password"))
            #expect(promptText.contains("take over"))
            #expect(promptText.contains("finish"))

            let tools = try #require(setup["tools"] as? [[String: Any]])
            let declarations = try #require(tools.first?["functionDeclarations"] as? [[String: Any]])
            #expect(declarations.count == 11)
            for decl in declarations {
                #expect(decl["behavior"] as? String == "BLOCKING")
            }
        }
    }

    @Test("Builds realtime audio, video, text, and tool response wire payloads")
    func buildsRealtimeAndToolResponsePayloads() throws {
        let pcm = Data([0x01, 0x02, 0x03, 0x04])
        let audioData = try PromptBuilder.buildAudioInputJSON(pcmData: pcm)
        let audioRoot = try #require(try JSONSerialization.jsonObject(with: audioData) as? [String: Any])
        let audioRealtime = try #require(audioRoot["realtimeInput"] as? [String: Any])
        let audio = try #require(audioRealtime["audio"] as? [String: String])
        #expect(audio["mimeType"] == "audio/pcm;rate=16000")
        #expect(audio["data"] == pcm.base64EncodedString())

        let jpeg = Data([0xFF, 0xD8, 0xFF, 0xD9])
        let videoData = try PromptBuilder.buildVideoInputJSON(jpegData: jpeg)
        let videoRoot = try #require(try JSONSerialization.jsonObject(with: videoData) as? [String: Any])
        let videoRealtime = try #require(videoRoot["realtimeInput"] as? [String: Any])
        let video = try #require(videoRealtime["video"] as? [String: String])
        #expect(video["mimeType"] == "image/jpeg")
        #expect(video["data"] == jpeg.base64EncodedString())

        let textData = try PromptBuilder.buildTextInputJSON(text: "Open Notes")
        let textRoot = try #require(try JSONSerialization.jsonObject(with: textData) as? [String: Any])
        let textRealtime = try #require(textRoot["realtimeInput"] as? [String: Any])
        #expect(textRealtime["text"] as? String == "Open Notes")

        let respData = try PromptBuilder.buildToolResponseJSON(callID: "id-99", name: "click", output: "Clicked (10, 20)")
        let respRoot = try #require(try JSONSerialization.jsonObject(with: respData) as? [String: Any])
        let toolResp = try #require(respRoot["toolResponse"] as? [String: Any])
        let responses = try #require(toolResp["functionResponses"] as? [[String: Any]])
        #expect(responses.count == 1)
        #expect(responses[0]["id"] as? String == "id-99")
        #expect(responses[0]["name"] as? String == "click")
        let inner = try #require(responses[0]["response"] as? [String: String])
        #expect(inner["output"] == "Clicked (10, 20)")
    }

    @Test("Parses every server message type including combined serverContent")
    func parsesAllServerMessageTypes() throws {
        #expect(PromptBuilder.parseServerMessages(from: Data(#"{"setupComplete":{}}"#.utf8)) == [.setupComplete])

        let audioBytes = Data([0, 1, 2, 3, 4, 5])
        let combinedJSON = """
        {
          "serverContent": {
            "inputTranscription": { "text": "click send" },
            "outputTranscription": { "text": "Clicking send now." },
            "modelTurn": {
              "parts": [
                { "inlineData": { "mimeType": "audio/pcm;rate=24000", "data": "\(audioBytes.base64EncodedString())" } }
              ]
            },
            "interrupted": true,
            "turnComplete": true
          }
        }
        """
        let combined = PromptBuilder.parseServerMessages(from: Data(combinedJSON.utf8))
        #expect(combined == [
            .inputTranscription(text: "click send"),
            .outputTranscription(text: "Clicking send now."),
            .modelAudioReceived(byteCount: 6),
            .interrupted,
            .turnComplete
        ])

        let toolCallJSON = """
        {
          "toolCall": {
            "functionCalls": [
              { "id": "c1", "name": "click", "args": { "x": 120, "y": 340 } }
            ]
          }
        }
        """
        let toolCallMessages = PromptBuilder.parseServerMessages(from: Data(toolCallJSON.utf8))
        #expect(toolCallMessages == [
            .toolCall([ToolCallRequest(id: "c1", name: "click", args: ["x": .number(120), "y": .number(340)])])
        ])

        let cancelJSON = #"{"toolCallCancellation":{"ids":["c1","c2"]}}"#
        #expect(PromptBuilder.parseServerMessages(from: Data(cancelJSON.utf8)) == [.toolCallCancellation(ids: ["c1", "c2"])])

        let errorJSON = #"{"error":{"code":429,"message":"Quota exceeded"}}"#
        #expect(PromptBuilder.parseServerMessages(from: Data(errorJSON.utf8)) == [.error(code: 429, message: "Quota exceeded")])

        #expect(PromptBuilder.parseServerMessages(from: Data(#"{"usageMetadata":{}}"#.utf8)) == [.unknown])
        #expect(PromptBuilder.parseServerMessages(from: Data("not-json".utf8)) == [.unknown])
    }
}
