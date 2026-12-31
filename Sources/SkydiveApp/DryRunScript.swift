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

            let statusCapture = StringCapture()
            let result = await executor.execute(action) { delivered in
                statusCapture.append(delivered)
                onStatus(delivered)
            }
            let deliveredStatuses = statusCapture.snapshot()
            let deliveredStatus = deliveredStatuses.last ?? ""
            let expectedStatus = action.statusDescription

            let cancelled = (result == "Cancelled")
            let isError = result.hasPrefix("Error:")
            let statusValid = !deliveredStatuses.isEmpty
                && !deliveredStatus.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                && deliveredStatus == expectedStatus
            let resultCheck = Self.validateDryRunResult(action: action, result: result)
            let succeeded = !cancelled && !isError && statusValid && resultCheck.ok

            stepResults.append(
                DryRunReport.StepResult(
                    id: request.id,
                    toolName: request.name,
                    status: deliveredStatus,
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
            if !statusValid {
                return DryRunReport(
                    steps: stepResults,
                    cancellationVerified: nil,
                    failureMessage: "Step '\(request.id)' status mismatch: expected '\(expectedStatus)', got \(deliveredStatuses)."
                )
            }
            if !resultCheck.ok {
                return DryRunReport(
                    steps: stepResults,
                    cancellationVerified: nil,
                    failureMessage: "Step '\(request.id)' result check failed: \(resultCheck.reason ?? result)"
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

        // 1. Decode and run the recorded safe tool-call script, capturing all delivered statuses.
        let executor = ActionExecutor(dryRunMode: true, dryRunMovesCursor: false)
        let deliveredStatuses = StringCapture()
        let report = await runInteractive(
            executor: executor,
            onStatus: { status in
                deliveredStatuses.append(status)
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
        guard report.steps.count == recordedToolCallJSONs.count else {
            print("FAIL: Expected \(recordedToolCallJSONs.count) steps, got \(report.steps.count).")
            return false
        }
        let expectedCompletionStatus = "Dry-run self-check passed (\(recordedToolCallJSONs.count) steps)."
        let allStatuses = deliveredStatuses.snapshot()
        guard allStatuses.count == recordedToolCallJSONs.count + 1,
              allStatuses.allSatisfy({ !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }),
              allStatuses.last == expectedCompletionStatus else {
            print("FAIL: Unexpected delivered status sequence: \(allStatuses).")
            return false
        }
        guard let waitStep = report.steps.first(where: { $0.toolName == "wait" }),
              waitStep.result == "Waited 0.25s" else {
            print("FAIL: Expected wait step result 'Waited 0.25s'.")
            return false
        }
        guard let finishStep = report.steps.first(where: { $0.toolName == "finish" }),
              finishStep.result == "Dry-run self-check complete." else {
            print("FAIL: Expected finish step result 'Dry-run self-check complete.'.")
            return false
        }
        print("PASS: Recorded script verified (\(report.steps.count) steps, \(allStatuses.count) delivered statuses).")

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

    private static func validateDryRunResult(action: AgentAction, result: String) -> (ok: Bool, reason: String?) {
        guard !result.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return (false, "empty result")
        }
        guard !result.hasPrefix("Error:") else {
            return (false, result)
        }

        let expected: String
        switch action {
        case .click(let x, let y):
            expected = "[Dry-Run] Clicked (\(CoordinateMapper.clamp(x)), \(CoordinateMapper.clamp(y)))"
        case .doubleClick(let x, let y):
            expected = "[Dry-Run] Double-clicked (\(CoordinateMapper.clamp(x)), \(CoordinateMapper.clamp(y)))"
        case .rightClick(let x, let y):
            expected = "[Dry-Run] Right-clicked (\(CoordinateMapper.clamp(x)), \(CoordinateMapper.clamp(y)))"
        case .drag(let fromX, let fromY, let toX, let toY):
            expected = "[Dry-Run] Dragged (\(CoordinateMapper.clamp(fromX)), \(CoordinateMapper.clamp(fromY))) to (\(CoordinateMapper.clamp(toX)), \(CoordinateMapper.clamp(toY)))"
        case .scroll(_, _, let direction, let amount):
            expected = "[Dry-Run] Scrolled \(direction.rawValue) by \(ActionExecutor.clampedScrollAmount(amount))"
        case .typeText(let text):
            expected = "[Dry-Run] Typed \(text.count) characters"
        case .pressKey(let key, let modifiers):
            let label = modifiers.isEmpty ? key : (modifiers + [key]).joined(separator: "+")
            expected = "[Dry-Run] Pressed \(label)"
        case .openApp:
            guard result.hasPrefix("[Dry-Run] Would open ") else {
                return (false, "expected prefix '[Dry-Run] Would open ', got '\(result)'")
            }
            return (true, nil)
        case .openURL(let url):
            let host = url.host?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            expected = "[Dry-Run] Would open \(host)"
        case .wait(let seconds):
            let clamped = ActionExecutor.clampedWaitSeconds(seconds)
            let formatted = (clamped.rounded() == clamped)
                ? "\(Int(clamped))"
                : String(format: "%.2f", locale: Locale(identifier: "en_US_POSIX"), clamped)
            expected = "Waited \(formatted)s"
        case .finish(let summary):
            expected = summary.isEmpty ? "Finished" : summary
        }

        if result == expected {
            return (true, nil)
        }
        return (false, "expected '\(expected)', got '\(result)'")
    }
}

private final class StringCapture: @unchecked Sendable {
    private let lock = NSLock()
    private var values: [String] = []

    func append(_ value: String) {
        lock.withLock {
            values.append(value)
        }
    }

    func snapshot() -> [String] {
        lock.withLock { values }
    }
}
