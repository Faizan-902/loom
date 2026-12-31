import Foundation
import SkydiveCore

/// High-level semantic events emitted by a `BrainSession` during a live session.
public enum BrainEvent: Sendable, Equatable {
    case setupComplete
    case inputTranscription(text: String)
    case outputTranscription(text: String)
    case interrupted
    case turnComplete
    case toolCalls([ToolCallRequest])
    case toolCallCancellation(ids: [String])
    case error(code: Int?, message: String, category: ErrorCategory)
    case disconnected(reason: String)
}

/// Swappable streaming brain protocol used by `SessionController`.
public protocol BrainSession: AnyObject, Sendable {
    func connect(apiKey: String, modelID: String) async throws
    func sendAudioChunk(_ pcmData: Data) async throws
    func sendVideoFrame(_ jpegData: Data) async throws
    func sendText(_ text: String) async throws
    func sendToolResponse(callID: String, name: String, output: String) async throws
    func disconnect() async
    var events: AsyncStream<BrainEvent> { get }
}
