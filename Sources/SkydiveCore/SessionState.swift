import Foundation

/// High-level lifecycle phases of a Skydive live voice-and-action session.
public enum SessionPhase: Sendable, Equatable {
    case idle
    case starting
    case listening
    case acting(actionDescription: String)
    case reconnecting(attempt: Int)
    case stopping
    case error(message: String, category: ErrorCategory)
}

/// Categorized failure reasons surfaced by the session state machine.
public enum ErrorCategory: Sendable, Equatable {
    case permissionMissing
    case apiKeyInvalid
    case quotaExceeded
    case modelUnavailable
    case network
    case unknown
}

/// Events driving `SessionStateMachine` transitions.
public enum SessionEvent: Sendable, Equatable {
    case startRequested
    case setupCompleted
    case actionStarted(String)
    case actionFinished
    case taskFinished(summary: String)
    case connectionLost
    case reconnectSucceeded
    case reconnectFailed(String)
    case stopRequested
    case stopped
    case failed(message: String, category: ErrorCategory)
}

/// A single transcript entry shown in the floating HUD.
public struct TranscriptBubble: Sendable, Equatable, Identifiable {
    public enum Role: Sendable, Equatable {
        case user
        case agent
        case system
    }

    public let id: UUID
    public let role: Role
    public var text: String
    public var timestamp: Date
    public var isFinal: Bool

    public init(
        id: UUID = UUID(),
        role: Role,
        text: String,
        timestamp: Date = Date(),
        isFinal: Bool = true
    ) {
        self.id = id
        self.role = role
        self.text = text
        self.timestamp = timestamp
        self.isFinal = isFinal
    }
}

/// Pure, `Sendable` state machine governing session phases, reconnect budget, and HUD transcript bubbles.
public struct SessionStateMachine: Sendable {
    public private(set) var phase: SessionPhase
    public private(set) var statusText: String
    public var isMuted: Bool
    public private(set) var lastSummary: String?
    public private(set) var bubbles: [TranscriptBubble]
    public private(set) var reconnectAttempts: Int

    public let maxBubbles: Int
    public let maxReconnectAttempts: Int

    /// True while a session is starting, running, reconnecting, or stopping.
    public var isActive: Bool {
        switch phase {
        case .idle, .error:
            return false
        case .starting, .listening, .acting, .reconnecting, .stopping:
            return true
        }
    }

    public init(
        phase: SessionPhase = .idle,
        statusText: String = "Idle",
        isMuted: Bool = false,
        lastSummary: String? = nil,
        bubbles: [TranscriptBubble] = [],
        reconnectAttempts: Int = 0,
        maxBubbles: Int = 6,
        maxReconnectAttempts: Int = 1
    ) {
        self.phase = phase
        self.statusText = statusText
        self.isMuted = isMuted
        self.lastSummary = lastSummary
        self.bubbles = bubbles
        self.reconnectAttempts = reconnectAttempts
        self.maxBubbles = max(1, maxBubbles)
        self.maxReconnectAttempts = max(0, maxReconnectAttempts)
    }

    /// Applies an event to the current state, ignoring invalid transitions without mutating state.
    @discardableResult
    public mutating func transition(_ event: SessionEvent) -> SessionPhase {
        switch (phase, event) {
        // Start from idle or error
        case (.idle, .startRequested), (.error, .startRequested):
            phase = .starting
            statusText = "Starting..."
            reconnectAttempts = 0
            lastSummary = nil

        // Setup completed
        case (.starting, .setupCompleted):
            phase = .listening
            statusText = "Listening"

        // Action execution
        case (.listening, .actionStarted(let description)),
             (.acting, .actionStarted(let description)):
            phase = .acting(actionDescription: description)
            statusText = description

        case (.acting, .actionFinished):
            phase = .listening
            statusText = "Listening"

        case (.listening, .taskFinished(let summary)),
             (.acting, .taskFinished(let summary)):
            lastSummary = summary
            phase = .listening
            statusText = "Listening"

        // Connection drops & single reconnect attempt
        case (.starting, .connectionLost),
             (.listening, .connectionLost),
             (.acting, .connectionLost):
            if reconnectAttempts < maxReconnectAttempts {
                reconnectAttempts += 1
                phase = .reconnecting(attempt: reconnectAttempts)
                statusText = "Reconnecting (attempt \(reconnectAttempts))..."
            } else {
                let message = "Connection lost after maximum reconnect attempts"
                phase = .error(message: message, category: .network)
                statusText = message
            }

        case (.reconnecting, .reconnectSucceeded):
            phase = .listening
            statusText = "Listening"

        case (.reconnecting, .reconnectFailed(let message)):
            phase = .error(message: message, category: .network)
            statusText = message

        // Stopping & stopped
        case (.starting, .stopRequested),
             (.listening, .stopRequested),
             (.acting, .stopRequested),
             (.reconnecting, .stopRequested):
            phase = .stopping
            statusText = "Stopping..."

        case (.stopping, .stopped),
             (.starting, .stopped),
             (.listening, .stopped),
             (.acting, .stopped),
             (.reconnecting, .stopped),
             (.error, .stopped):
            phase = .idle
            statusText = "Idle"
            reconnectAttempts = 0

        // Explicit failures (ignored when already idle or stopping)
        case (.starting, .failed(let message, let category)),
             (.listening, .failed(let message, let category)),
             (.acting, .failed(let message, let category)),
             (.reconnecting, .failed(let message, let category)):
            phase = .error(message: message, category: category)
            statusText = message

        default:
            // Invalid or stale transition; ignore safely.
            break
        }

        return phase
    }

    /// Appends a new transcript bubble or updates the trailing non-final bubble of the same role.
    /// Keeps at most `maxBubbles` most recent entries.
    public mutating func appendOrUpdateTranscript(
        role: TranscriptBubble.Role,
        text: String,
        isFinal: Bool,
        timestamp: Date = Date()
    ) {
        if let lastIndex = bubbles.indices.last,
           bubbles[lastIndex].role == role,
           !bubbles[lastIndex].isFinal {
            bubbles[lastIndex].text = text
            bubbles[lastIndex].isFinal = isFinal
            bubbles[lastIndex].timestamp = timestamp
            return
        }

        let bubble = TranscriptBubble(
            role: role,
            text: text,
            timestamp: timestamp,
            isFinal: isFinal
        )
        bubbles.append(bubble)
        if bubbles.count > maxBubbles {
            bubbles.removeFirst(bubbles.count - maxBubbles)
        }
    }

    /// Clears all stored transcript bubbles.
    public mutating func clearTranscript() {
        bubbles.removeAll()
    }
}
