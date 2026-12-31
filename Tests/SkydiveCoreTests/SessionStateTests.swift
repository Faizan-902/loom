import Foundation
import Testing
@testable import SkydiveCore

@Suite("SessionStateMachine Tests")
struct SessionStateTests {
    @Test("Full happy lifecycle transitions cleanly from idle to idle")
    func happyLifecycle() {
        var sm = SessionStateMachine()
        #expect(sm.phase == .idle)
        #expect(sm.isActive == false)

        #expect(sm.transition(.startRequested) == .starting)
        #expect(sm.isActive == true)

        #expect(sm.transition(.setupCompleted) == .listening)
        #expect(sm.isActive == true)

        #expect(sm.transition(.actionStarted("Click Safari")) == .acting(actionDescription: "Click Safari"))
        #expect(sm.statusText == "Click Safari")
        #expect(sm.isActive == true)

        #expect(sm.transition(.actionFinished) == .listening)
        #expect(sm.transition(.taskFinished(summary: "Opened Safari")) == .listening)
        #expect(sm.lastSummary == "Opened Safari")

        #expect(sm.transition(.stopRequested) == .stopping)
        #expect(sm.isActive == true)

        #expect(sm.transition(.stopped) == .idle)
        #expect(sm.isActive == false)
    }

    @Test("Reconnect once succeeds, second connection drop transitions to error")
    func reconnectBudget() {
        var sm = SessionStateMachine()
        sm.transition(.startRequested)
        sm.transition(.setupCompleted)

        // First connection loss triggers reconnect attempt 1
        #expect(sm.transition(.connectionLost) == .reconnecting(attempt: 1))
        #expect(sm.reconnectAttempts == 1)

        #expect(sm.transition(.reconnectSucceeded) == .listening)
        #expect(sm.reconnectAttempts == 1)

        // Second connection loss exceeds reconnect budget (max 1) and enters error
        let secondDrop = sm.transition(.connectionLost)
        guard case .error(_, let category) = secondDrop else {
            Issue.record("Expected error phase on second connection drop, got \(secondDrop)")
            return
        }
        #expect(category == .network)
        #expect(sm.isActive == false)

        // Can start again cleanly from error, resetting reconnect attempts
        #expect(sm.transition(.startRequested) == .starting)
        #expect(sm.reconnectAttempts == 0)
    }

    @Test("Reconnect failure transitions to network error")
    func reconnectFailure() {
        var sm = SessionStateMachine()
        sm.transition(.startRequested)
        sm.transition(.setupCompleted)
        sm.transition(.connectionLost)

        #expect(sm.transition(.reconnectFailed("Socket closed")) == .error(message: "Socket closed", category: .network))
        #expect(sm.statusText == "Socket closed")
    }

    @Test("Idle and stopping phases ignore late action and failure events")
    func ignoresLateEventsInIdleAndStopping() {
        var sm = SessionStateMachine()

        // While idle
        #expect(sm.transition(.actionStarted("Late click")) == .idle)
        #expect(sm.transition(.actionFinished) == .idle)
        #expect(sm.transition(.connectionLost) == .idle)
        #expect(sm.transition(.failed(message: "Late error", category: .unknown)) == .idle)

        // Move to stopping
        sm.transition(.startRequested)
        sm.transition(.setupCompleted)
        sm.transition(.stopRequested)
        #expect(sm.phase == .stopping)

        // Late events must not resurrect or overwrite stopping
        #expect(sm.transition(.actionStarted("Late click")) == .stopping)
        #expect(sm.transition(.actionFinished) == .stopping)
        #expect(sm.transition(.connectionLost) == .stopping)
        #expect(sm.transition(.failed(message: "Late error", category: .network)) == .stopping)
        #expect(sm.transition(.startRequested) == .stopping)

        #expect(sm.transition(.stopped) == .idle)
    }

    @Test("Transcript bubbles update non-final entries of same role and cap at maxBubbles")
    func transcriptBubblesCapAndInterimUpdates() {
        var sm = SessionStateMachine(maxBubbles: 6)

        // Streaming non-final user bubble gets updated in place
        sm.appendOrUpdateTranscript(role: .user, text: "Open", isFinal: false)
        #expect(sm.bubbles.count == 1)
        #expect(sm.bubbles[0].text == "Open")
        #expect(sm.bubbles[0].isFinal == false)

        let originalID = sm.bubbles[0].id
        sm.appendOrUpdateTranscript(role: .user, text: "Open Safari", isFinal: true)
        #expect(sm.bubbles.count == 1)
        #expect(sm.bubbles[0].id == originalID)
        #expect(sm.bubbles[0].text == "Open Safari")
        #expect(sm.bubbles[0].isFinal == true)

        // Finalized bubble causes next same-role bubble to append instead of overwrite
        sm.appendOrUpdateTranscript(role: .user, text: "Search weather", isFinal: true)
        #expect(sm.bubbles.count == 2)

        // Add 6 more agent/system bubbles to exceed cap of 6
        for i in 1...6 {
            sm.appendOrUpdateTranscript(role: .agent, text: "Msg \(i)", isFinal: true)
        }
        #expect(sm.bubbles.count == 6)
        #expect(sm.bubbles.first?.text == "Msg 1")
        #expect(sm.bubbles.last?.text == "Msg 6")
    }
}
