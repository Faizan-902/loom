import Foundation
import SkydiveCore

/// Summary of an interactive or CLI dry-run execution.
struct DryRunReport: Sendable, Equatable {
    struct StepResult: Sendable, Equatable {
        let id: String
        let toolName: String
        let status: String
        let result: String
        let succeeded: Bool
    }

    let steps: [StepResult]
    let cancellationVerified: Bool?
    let failureMessage: String?

    var passed: Bool {
        failureMessage == nil
            && steps.allSatisfy(\.succeeded)
            && (cancellationVerified ?? true)
    }
}

/// Safe recorded tool-call script exercising `ToolSchema.decode` -> `ActionExecutor` (dry-run mode)
/// without an API key, network access, or destructive user-app mutations.
enum DryRunScript {
    /// Raw JSON tool-call payloads decoded via `ToolSchema.decodeJSONData` and `ToolSchema.decode`.
    static let recordedToolCallJSONs: [String] = [
        #"{"id":"dry-1","name":"click","args":{"x":500,"y":500}}"#,
        #"{"id":"dry-2","name":"wait","args":{"seconds":0.25}}"#,
        #"{"id":"dry-3","name":"scroll","args":{"x":500,"y":500,"direction":"down","amount":3}}"#,
        #"{"id":"dry-4","name":"type_text","args":{"text":"Skydive dry-run self-check"}}"#,
        #"{"id":"dry-5","name":"press_key","args":{"key":"return","modifiers":[]}}"#,
        #"{"id":"dry-6","name":"open_url","args":{"url":"https://example.com"}}"#,
        #"{"id":"dry-7","name":"finish","args":{"summary":"Dry-run self-check complete."}}"#
    ]

    /// Runs the safe recorded script through `executor` (must be in `dryRunMode`), reporting status and bubble text.
    static func runInteractive(
        executor: ActionExecutor,
        onStatus: @escaping @Sendable (String) -> Void,
        onBubble: @escaping @Sendable (String) -> Void
    ) async -> DryRunReport {
        guard executor.isDryRunMode else {
            let message = "Refused to run dry-run script with a non-dry-run ActionExecutor."
            onStatus(message)
            onBubble(message)
            return DryRunReport(steps: [], cancellationVerified: nil, failureMessage: message)
        }

        onBubble("Starting dry-run self-check (safe mode, no clicks or typing sent)…")
        var stepResults: [DryRunReport.StepResult] = []
        stepResults.reserveCapacity(recordedToolCallJSONs.count)

        for rawJSON in recordedToolCallJSONs {
            guard let data = rawJSON.data(using: .utf8) else {
                let msg = "Failed to encode recorded JSON payload as UTF-8."
                onStatus(msg)
                return DryRunReport(steps: stepResults, cancellationVerified: nil, failureMessage: msg)
            }

            let request: ToolCallRequest
            let action: AgentAction
            do {
                request = try ToolSchema.decodeJSONData(data)
                action = try ToolSchema.decode(name: request.name, args: request.args)
            } catch {
                let msg = "Decode error: \(error.localizedDescription)"
                onStatus(msg)
                onBubble(msg)
                return DryRunReport(steps: stepResults, cancellationVerified: nil, failureMessage: msg)
            }

            let statusText = action.statusDescription
            let result = await executor.execute(action, onStatus: onStatus)
            let cancelled = (result == "Cancelled")
            let isError = result.hasPrefix("Error:")
            let succeeded = !result.isEmpty && !cancelled && !isError

            stepResults.append(
                DryRunReport.StepResult(
                    id: request.id,
                    toolName: request.name,
                    status: statusText,
                    result: result,
                    succeeded: succeeded
                )
            )
            onBubble("\(request.name): \(result)")

            if cancelled {
                return DryRunReport(
                    steps: stepResults,
                    cancellationVerified: nil,
                    failureMessage: "Dry-run cancelled during step '\(request.id)'."
                )
            }
            if !succeeded {
                return DryRunReport(
                    steps: stepResults,
                    cancellationVerified: nil,
                    failureMessage: "Step '\(request.id)' failed: \(result)"
                )
            }
        }

        onStatus("Dry-run self-check passed (\(stepResults.count) steps).")
        return DryRunReport(steps: stepResults, cancellationVerified: nil, failureMessage: nil)
    }

    /// CLI `--dry-run` self-check: verifies schema decoding, safe action execution, invalid-input rejection,
    /// and that `cancelAllPending()` stops queued actions with zero post-cancel executions.
    static func runCLISelfCheck() async -> Bool {
        print("Skydive dry-run self-check starting...")

        // 1. Decode and run the recorded safe tool-call script.
        let executor = ActionExecutor(dryRunMode: true, dryRunMovesCursor: false)
        let report = await runInteractive(
            executor: executor,
            onStatus: { status in
                print("  [status] \(status)")
            },
            onBubble: { bubble in
                print("  [bubble] \(bubble)")
            }
        )

        guard report.passed else {
            print("FAIL: Dry-run script failed: \(report.failureMessage ?? "unknown error")")
            return false
        }
        print("PASS: Recorded script verified (\(report.steps.count) steps).")

        // 2. Verify ToolSchema rejects unsafe or out-of-range inputs.
        do {
            _ = try ToolSchema.decode(name: "open_url", args: ["url": .string("file:///etc/passwd")])
            print("FAIL: ToolSchema accepted a non-http(s) URL.")
            return false
        } catch {
            print("PASS: Rejected unsafe URL scheme (\(error.localizedDescription)).")
        }

        do {
            _ = try ToolSchema.decode(name: "wait", args: ["seconds": .number(99.0)])
            print("FAIL: ToolSchema accepted out-of-range wait duration.")
            return false
        } catch {
            print("PASS: Rejected out-of-range wait duration (\(error.localizedDescription)).")
        }

        // 3. Verify kill-switch cancellation stops queued actions with zero post-cancel executions.
        let cancelOK = await verifyCancellationBehavior()
        guard cancelOK else {
            print("FAIL: Cancellation verification failed.")
            return false
        }
        print("PASS: cancelAllPending() stopped queued actions with zero post-cancel executions.")
        print("Skydive dry-run self-check PASSED.")
        return true
    }

    private static func verifyCancellationBehavior() async -> Bool {
        final class Tracker: @unchecked Sendable {
            private let lock = NSLock()
            private var started: [(action: AgentAction, token: UInt64)] = []
            private let firstStartedSemaphore = DispatchSemaphore(value: 0)

            func recordStart(action: AgentAction, token: UInt64) {
                let shouldSignal: Bool = lock.withLock {
                    started.append((action: action, token: token))
                    return started.count == 1
                }
                if shouldSignal {
                    firstStartedSemaphore.signal()
                }
            }

            func waitForFirstStart(timeoutSeconds: TimeInterval) -> Bool {
                firstStartedSemaphore.wait(timeout: .now() + timeoutSeconds) == .success
            }

            func snapshot() -> [(action: AgentAction, token: UInt64)] {
                lock.withLock { started }
            }
        }

        let tracker = Tracker()
        let executor = ActionExecutor(
            dryRunMode: true,
            dryRunMovesCursor: false,
            onWillExecute: { action, token in
                tracker.recordStart(action: action, token: token)
            }
        )

        let preCancelToken = executor.currentGeneration
        let startTime = Date()

        let task1 = Task { await executor.execute(.wait(seconds: 2.0)) }
        guard tracker.waitForFirstStart(timeoutSeconds: 2.0) else {
            print("  [cancel-check] Timed out waiting for first action to start.")
            executor.cancelAllPending()
            _ = await task1.value
            return false
        }

        // Queue two actions behind the active 2-second wait.
        let task2 = Task { await executor.execute(.click(x: 100, y: 100)) }
        let task3 = Task { await executor.execute(.typeText(text: "must-not-execute")) }

        // Allow both follow-up tasks to enqueue onto the serial queue before cancelling.
        try? await Task.sleep(for: .milliseconds(50))

        let postCancelToken = executor.cancelAllPending()

        let r1 = await task1.value
        let r2 = await task2.value
        let r3 = await task3.value
        let elapsed = Date().timeIntervalSince(startTime)

        let startedEntries = tracker.snapshot()
        let executedPreCancelCount = startedEntries.filter { $0.token == preCancelToken }.count
        let postCancelOldTokenCount = startedEntries.filter { $0.token == preCancelToken }.count - 1

        print("  [cancel-check] results=[\(r1), \(r2), \(r3)] elapsed=\(String(format: "%.3f", elapsed))s startedPreCancel=\(executedPreCancelCount) postCancelToken=\(postCancelToken)")

        guard r1 == "Cancelled", r2 == "Cancelled", r3 == "Cancelled" else {
            print("  [cancel-check] Expected all three actions to return 'Cancelled'.")
            return false
        }
        guard executedPreCancelCount == 1, postCancelOldTokenCount == 0 else {
            print("  [cancel-check] Expected exactly 1 started action (the interrupted wait), got \(executedPreCancelCount).")
            return false
        }
        guard elapsed < 1.0 else {
            print("  [cancel-check] Cancellation took too long (\(elapsed)s); expected < 1.0s.")
            return false
        }

        // Confirm executor accepts new actions normally after cancellation.
        let recoveryResult = await executor.execute(.finish(summary: "Recovered"))
        guard recoveryResult == "Recovered" else {
            print("  [cancel-check] Post-cancel recovery failed: \(recoveryResult)")
            return false
        }
        return true
    }
}
