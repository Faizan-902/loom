import Foundation
import SkydiveCore

/// Errors thrown by `GeminiLiveSession` operations and API key verification.
///
/// Descriptions never include API keys or authenticated WebSocket URLs.
enum GeminiLiveError: Error, Sendable, LocalizedError {
    case invalidAPIKey
    case notConnected
    case alreadyConnected
    case encodingFailed(String)
    case apiError(category: ErrorCategory, code: Int?, message: String)
    case timeout(String)

    var category: ErrorCategory {
        switch self {
        case .invalidAPIKey:
            return .apiKeyInvalid
        case .notConnected, .timeout:
            return .network
        case .alreadyConnected, .encodingFailed:
            return .unknown
        case .apiError(let category, _, _):
            return category
        }
    }

    var errorDescription: String? {
        switch self {
        case .invalidAPIKey:
            return "Gemini API key is missing or invalid."
        case .notConnected:
            return "Not connected to Gemini Live."
        case .alreadyConnected:
            return "Gemini Live session is already connected."
        case .encodingFailed(let detail):
            return "Failed to encode Gemini Live message: \(DebugLog.redact(detail))"
        case .apiError(_, _, let message):
            return DebugLog.redact(message)
        case .timeout(let message):
            return DebugLog.redact(message)
        }
    }
}

/// Gemini Live `BidiGenerateContent` implementation of `BrainSession` backed by `URLSessionWebSocketTask`.
///
/// Model audio bytes are intentionally dropped (muted playback) to avoid speaker echo into the microphone.
/// API keys and authenticated WebSocket URLs are never logged.
final class GeminiLiveSession: BrainSession, @unchecked Sendable {
    static let defaultConnectTimeoutSeconds: TimeInterval = 15
    static let keyTestTimeoutSeconds: TimeInterval = 8

    let events: AsyncStream<BrainEvent>
    private let continuation: AsyncStream<BrainEvent>.Continuation

    private struct MutableState {
        var session: URLSession?
        var webSocketTask: URLSessionWebSocketTask?
        var receiveTask: Task<Void, Never>?
        var isDisconnecting = false
        var hasTerminated = false
        var lastFatalErrorCategory: ErrorCategory?
        var lastHTTPStatus: Int?
        var lastCloseCode: URLSessionWebSocketTask.CloseCode?
        var lastCloseReason: String?
    }

    private let lock = NSLock()
    private var state = MutableState()

    init() {
        var capturedContinuation: AsyncStream<BrainEvent>.Continuation?
        self.events = AsyncStream<BrainEvent> { continuation in
            capturedContinuation = continuation
        }
        self.continuation = capturedContinuation!
    }

    deinit {
        let (activeTask, activeReceiveTask, activeSession) = lock.withLock {
            let task = state.webSocketTask
            let receive = state.receiveTask
            let session = state.session
            state.isDisconnecting = true
            state.hasTerminated = true
            state.webSocketTask = nil
            state.receiveTask = nil
            state.session = nil
            return (task, receive, session)
        }
        activeReceiveTask?.cancel()
        activeTask?.cancel(with: .normalClosure, reason: nil)
        activeSession?.invalidateAndCancel()
        continuation.finish()
    }

    func connect(apiKey: String, modelID: String) async throws {
        guard let url = PromptBuilder.endpointURL(apiKey: apiKey) else {
            throw GeminiLiveError.invalidAPIKey
        }

        let setupData: Data
        do {
            setupData = try PromptBuilder.buildSetupJSON(modelID: modelID)
        } catch {
            throw GeminiLiveError.encodingFailed(error.localizedDescription)
        }
        guard let setupJSON = String(data: setupData, encoding: .utf8) else {
            throw GeminiLiveError.encodingFailed("Setup JSON is not valid UTF-8.")
        }

        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = Self.defaultConnectTimeoutSeconds
        config.waitsForConnectivity = false

        let delegate = WebSocketDelegateBridge(owner: self)
        let urlSession = URLSession(configuration: config, delegate: delegate, delegateQueue: nil)
        let task = urlSession.webSocketTask(with: url)

        enum ReserveResult {
            case ok
            case alreadyConnected
            case disconnecting
        }

        let reserveResult = lock.withLock { () -> ReserveResult in
            if state.isDisconnecting || state.hasTerminated {
                return .disconnecting
            }
            if state.webSocketTask != nil {
                return .alreadyConnected
            }
            state.session = urlSession
            state.webSocketTask = task
            return .ok
        }

        switch reserveResult {
        case .ok:
            break
        case .alreadyConnected:
            urlSession.invalidateAndCancel()
            throw GeminiLiveError.alreadyConnected
        case .disconnecting:
            urlSession.invalidateAndCancel()
            throw CancellationError()
        }

        DebugLog.shared.info("Connecting to Gemini Live (model=\(modelID)).", category: "gemini")
        task.resume()

        do {
            try await task.send(.string(setupJSON))
        } catch {
            let captured = lock.withLock { () -> (isDisconnecting: Bool, httpStatus: Int?, closeCode: URLSessionWebSocketTask.CloseCode?, closeReason: String?, session: URLSession?) in
                let httpStatus = (task.response as? HTTPURLResponse)?.statusCode ?? state.lastHTTPStatus
                let closeCode = Self.normalizedCloseCode(task.closeCode) ?? state.lastCloseCode
                let closeReason = Self.decodeCloseReason(task.closeReason) ?? state.lastCloseReason
                let disconnecting = state.isDisconnecting
                let activeSession = state.session
                state.hasTerminated = true
                state.webSocketTask = nil
                state.session = nil
                return (disconnecting, httpStatus, closeCode, closeReason, activeSession)
            }

            captured.session?.invalidateAndCancel()
            continuation.finish()

            if captured.isDisconnecting || error is CancellationError {
                throw CancellationError()
            }

            let classified = Self.classifyTransportError(
                error,
                httpStatus: captured.httpStatus,
                closeCode: captured.closeCode,
                closeReason: captured.closeReason
            )
            DebugLog.shared.error(
                "Gemini Live setup send failed (category=\(classified.category), code=\(classified.code.map(String.init) ?? "none")): \(classified.message)",
                category: "gemini"
            )
            throw GeminiLiveError.apiError(
                category: classified.category,
                code: classified.code,
                message: Self.friendlyMessage(for: classified.category, rawMessage: classified.message, modelID: modelID)
            )
        }

        DebugLog.shared.info("Gemini Live setup payload sent (model=\(modelID)).", category: "gemini")

        let receiveTask = Task<Void, Never> { [weak self] in
            guard let self else { return }
            await self.runReceiveLoop(task: task)
        }

        let shouldCancelReceive = lock.withLock { () -> Bool in
            if state.isDisconnecting || state.hasTerminated {
                return true
            }
            state.receiveTask = receiveTask
            return false
        }
        if shouldCancelReceive {
            receiveTask.cancel()
        }
    }

    func sendAudioChunk(_ pcmData: Data) async throws {
        let data: Data
        do {
            data = try PromptBuilder.buildAudioInputJSON(pcmData: pcmData)
        } catch {
            throw GeminiLiveError.encodingFailed(error.localizedDescription)
        }
        try await sendJSON(data)
    }

    func sendVideoFrame(_ jpegData: Data) async throws {
        let data: Data
        do {
            data = try PromptBuilder.buildVideoInputJSON(jpegData: jpegData)
        } catch {
            throw GeminiLiveError.encodingFailed(error.localizedDescription)
        }
        try await sendJSON(data)
    }

    func sendText(_ text: String) async throws {
        let data: Data
        do {
            data = try PromptBuilder.buildTextInputJSON(text: text)
        } catch {
            throw GeminiLiveError.encodingFailed(error.localizedDescription)
        }
        try await sendJSON(data)
    }

    func sendToolResponse(callID: String, name: String, output: String) async throws {
        let data: Data
        do {
            data = try PromptBuilder.buildToolResponseJSON(callID: callID, name: name, output: output)
        } catch {
            throw GeminiLiveError.encodingFailed(error.localizedDescription)
        }
        try await sendJSON(data)
    }

    func disconnect() async {
        let (activeTask, activeReceiveTask, activeSession, wasOpen) = lock.withLock {
            let task = state.webSocketTask
            let receive = state.receiveTask
            let session = state.session
            let open = (task != nil || session != nil) && !state.hasTerminated
            state.isDisconnecting = true
            state.hasTerminated = true
            state.webSocketTask = nil
            state.receiveTask = nil
            state.session = nil
            return (task, receive, session, open)
        }

        activeReceiveTask?.cancel()
        activeTask?.cancel(with: .normalClosure, reason: nil)
        activeSession?.invalidateAndCancel()
        continuation.finish()

        if wasOpen {
            DebugLog.shared.info("Gemini Live session disconnected.", category: "gemini")
        }
    }

    /// Opens a minimal WebSocket connection, sends `setup`, waits up to 8 seconds for `setupComplete`,
    /// and immediately closes. Validates both API key access and Live model availability.
    static func testAPIKey(_ apiKey: String, modelID: String) async -> Result<String, Error> {
        let trimmedKey = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedKey.isEmpty, PromptBuilder.endpointURL(apiKey: trimmedKey) != nil else {
            return .failure(
                GeminiLiveError.apiError(
                    category: .apiKeyInvalid,
                    code: nil,
                    message: "Please enter a valid Gemini API key."
                )
            )
        }

        let trimmedModel = modelID.trimmingCharacters(in: .whitespacesAndNewlines)
        let effectiveModel = trimmedModel.isEmpty ? PromptBuilder.defaultModelID : trimmedModel
        let liveSession = GeminiLiveSession()
        let timeoutFlag = TimeoutFlag()

        let result: Result<String, Error> = await withTaskGroup(of: Result<String, Error>?.self) { group in
            group.addTask {
                do {
                    try await liveSession.connect(apiKey: trimmedKey, modelID: effectiveModel)
                } catch is CancellationError {
                    return nil
                } catch {
                    if timeoutFlag.didTimeOut || Task.isCancelled {
                        return nil
                    }
                    return .failure(error)
                }

                for await event in liveSession.events {
                    switch event {
                    case .setupComplete:
                        return .success("API key verified and model '\(effectiveModel)' is available.")
                    case .error(let code, let message, let category):
                        let friendly = Self.friendlyMessage(for: category, rawMessage: message, modelID: effectiveModel)
                        return .failure(GeminiLiveError.apiError(category: category, code: code, message: friendly))
                    case .disconnected(let reason):
                        if timeoutFlag.didTimeOut || Task.isCancelled {
                            return nil
                        }
                        let safe = DebugLog.redact(reason)
                        return .failure(
                            GeminiLiveError.apiError(
                                category: .network,
                                code: nil,
                                message: "Connection closed before setup completed: \(safe)"
                            )
                        )
                    case .inputTranscription, .outputTranscription, .interrupted, .turnComplete, .toolCalls, .toolCallCancellation:
                        continue
                    }
                }

                if timeoutFlag.didTimeOut || Task.isCancelled {
                    return nil
                }
                return .failure(
                    GeminiLiveError.apiError(
                        category: .network,
                        code: nil,
                        message: "Connection closed before setup completed."
                    )
                )
            }

            group.addTask {
                do {
                    try await Task.sleep(for: .seconds(Self.keyTestTimeoutSeconds))
                } catch {
                    return nil
                }
                timeoutFlag.markTimedOut()
                await liveSession.disconnect()
                return .failure(
                    GeminiLiveError.timeout(
                        "Timed out waiting for Gemini Live setup (8s). Check your network and model ID."
                    )
                )
            }

            var firstResult: Result<String, Error>?
            for await candidate in group {
                if let candidate {
                    firstResult = candidate
                    group.cancelAll()
                    break
                }
            }
            return firstResult ?? .failure(
                GeminiLiveError.timeout("API key test did not complete.")
            )
        }

        await liveSession.disconnect()
        return result
    }

    // MARK: - Classification

    /// Classifies a server JSON error payload into an `ErrorCategory`.
    static func classifyServerError(code: Int?, message: String) -> ErrorCategory {
        let lower = message.lowercased()

        if code == 401 || code == 403
            || lower.contains("api_key_invalid")
            || lower.contains("api key not valid")
            || lower.contains("invalid api key")
            || lower.contains("permission_denied")
            || lower.contains("permission denied")
            || lower.contains("unauthenticated")
            || lower.contains("unauthorized")
            || lower.contains("forbidden") {
            return .apiKeyInvalid
        }

        if code == 429
            || lower.contains("resource_exhausted")
            || lower.contains("quota")
            || lower.contains("rate limit")
            || lower.contains("too many requests") {
            return .quotaExceeded
        }

        if code == 404
            || lower.contains("not found")
            || lower.contains("not_found")
            || lower.contains("unsupported model")
            || lower.contains("unknown model")
            || lower.contains("is not supported for bidigeneratecontent") {
            return .modelUnavailable
        }

        return .unknown
    }

    /// Classifies a WebSocket or HTTP handshake failure into an `ErrorCategory`, code, and redacted message.
    static func classifyTransportError(
        _ error: Error?,
        httpStatus: Int?,
        closeCode: URLSessionWebSocketTask.CloseCode?,
        closeReason: String?
    ) -> (category: ErrorCategory, code: Int?, message: String) {
        let rawCloseReason = closeReason?.trimmingCharacters(in: .whitespacesAndNewlines)
        let rawErrorDescription = (error as? LocalizedError)?.errorDescription ?? error?.localizedDescription
        let combined = [rawCloseReason, rawErrorDescription]
            .compactMap { value -> String? in
                guard let value, !value.isEmpty else { return nil }
                return value
            }
            .joined(separator: " ")

        let code = httpStatus ?? closeCode.map(\.rawValue)
        let serverCategory = classifyServerError(code: httpStatus, message: combined)
        if serverCategory != .unknown {
            let safeMessage = DebugLog.redact(combined.isEmpty ? "Server rejected the session." : combined)
            return (serverCategory, code, safeMessage)
        }

        if let httpStatus {
            let message = DebugLog.redact(
                combined.isEmpty ? "HTTP \(httpStatus) from Gemini Live." : "HTTP \(httpStatus): \(combined)"
            )
            return (.network, httpStatus, message)
        }

        if let closeCode {
            if let rawCloseReason, !rawCloseReason.isEmpty {
                return (.network, closeCode.rawValue, DebugLog.redact("Connection closed (code \(closeCode.rawValue)): \(rawCloseReason)"))
            }
            return (.network, closeCode.rawValue, "Connection closed (code \(closeCode.rawValue)).")
        }

        if let rawErrorDescription, !rawErrorDescription.isEmpty {
            return (.network, nil, DebugLog.redact(rawErrorDescription))
        }

        return (.network, nil, "Connection lost.")
    }

    static func friendlyMessage(for category: ErrorCategory, rawMessage: String, modelID: String) -> String {
        let redacted = DebugLog.redact(rawMessage)
        switch category {
        case .apiKeyInvalid:
            return "API key invalid or access denied. Check your Gemini API key in Settings. (\(redacted))"
        case .quotaExceeded:
            return "Gemini API quota exceeded. Check billing or try again later. (\(redacted))"
        case .modelUnavailable:
            return "Model '\(modelID)' is unavailable or unsupported for Gemini Live. Choose another model in Settings. (\(redacted))"
        case .permissionMissing:
            return redacted
        case .network, .unknown:
            return redacted
        }
    }

    // MARK: - Private

    private func sendJSON(_ data: Data) async throws {
        guard let jsonString = String(data: data, encoding: .utf8) else {
            throw GeminiLiveError.encodingFailed("Payload is not valid UTF-8.")
        }

        let task: URLSessionWebSocketTask? = lock.withLock {
            guard !state.isDisconnecting, !state.hasTerminated else { return nil }
            return state.webSocketTask
        }
        guard let task else {
            throw GeminiLiveError.notConnected
        }

        do {
            try await task.send(.string(jsonString))
        } catch {
            let redacted = DebugLog.redact(error.localizedDescription)
            throw GeminiLiveError.apiError(category: .network, code: nil, message: redacted)
        }
    }

    private func runReceiveLoop(task: URLSessionWebSocketTask) async {
        while !Task.isCancelled {
            do {
                let message = try await task.receive()
                guard !shouldIgnoreIncoming() else { return }

                let data: Data
                switch message {
                case .string(let text):
                    data = Data(text.utf8)
                case .data(let rawData):
                    data = rawData
                @unknown default:
                    continue
                }

                let serverMessages = PromptBuilder.parseServerMessages(from: data)
                for serverMessage in serverMessages {
                    handleServerMessage(serverMessage)
                }
            } catch {
                let httpStatus = (task.response as? HTTPURLResponse)?.statusCode
                let closeCode = Self.normalizedCloseCode(task.closeCode)
                let closeReason = Self.decodeCloseReason(task.closeReason)
                handleConnectionFailure(
                    error: error,
                    httpStatus: httpStatus,
                    closeCode: closeCode,
                    closeReason: closeReason
                )
                return
            }
        }
    }

    private func handleServerMessage(_ message: ServerMessage) {
        switch message {
        case .setupComplete:
            DebugLog.shared.info("Gemini Live setupComplete received.", category: "gemini")
            continuation.yield(.setupComplete)
        case .inputTranscription(let text):
            continuation.yield(.inputTranscription(text: text))
        case .outputTranscription(let text):
            continuation.yield(.outputTranscription(text: text))
        case .modelAudioReceived:
            // Intentionally dropped: muted playback prevents speaker echo into the microphone.
            break
        case .interrupted:
            continuation.yield(.interrupted)
        case .turnComplete:
            continuation.yield(.turnComplete)
        case .toolCall(let requests):
            let names = requests.map(\.name).joined(separator: ",")
            DebugLog.shared.info("Received tool call batch (count=\(requests.count), names=[\(names)]).", category: "gemini")
            continuation.yield(.toolCalls(requests))
        case .toolCallCancellation(let ids):
            DebugLog.shared.info("Received tool call cancellation (count=\(ids.count)).", category: "gemini")
            continuation.yield(.toolCallCancellation(ids: ids))
        case .error(let code, let rawMessage):
            let safeMessage = DebugLog.redact(rawMessage)
            let category = Self.classifyServerError(code: code, message: rawMessage)
            if Self.isFatalCategory(category) {
                lock.withLock {
                    state.lastFatalErrorCategory = category
                }
            }
            DebugLog.shared.error(
                "Gemini Live server error (category=\(category), code=\(code.map(String.init) ?? "none")): \(safeMessage)",
                category: "gemini"
            )
            continuation.yield(.error(code: code, message: safeMessage, category: category))
        case .unknown:
            break
        }
    }

    private func shouldIgnoreIncoming() -> Bool {
        lock.withLock { state.isDisconnecting || state.hasTerminated }
    }

    fileprivate func handleDidOpen(protocolName: String?) {
        DebugLog.shared.debug("Gemini Live WebSocket opened (protocol=\(protocolName ?? "none")).", category: "gemini")
    }

    fileprivate func handleDidClose(closeCode: URLSessionWebSocketTask.CloseCode, reasonData: Data?) {
        let normalizedCode = Self.normalizedCloseCode(closeCode)
        let reasonText = Self.decodeCloseReason(reasonData)
        handleConnectionFailure(
            error: nil,
            httpStatus: nil,
            closeCode: normalizedCode,
            closeReason: reasonText
        )
    }

    fileprivate func handleDidComplete(httpStatus: Int?, error: Error?) {
        if let httpStatus {
            lock.withLock {
                state.lastHTTPStatus = httpStatus
            }
        }
        guard let error else { return }
        handleConnectionFailure(
            error: error,
            httpStatus: httpStatus,
            closeCode: nil,
            closeReason: nil
        )
    }

    private func handleConnectionFailure(
        error: Error?,
        httpStatus: Int?,
        closeCode: URLSessionWebSocketTask.CloseCode?,
        closeReason: String?
    ) {
        enum Resolution {
            case ignore
            case finishSilently(URLSession?, Task<Void, Never>?)
            case emit((category: ErrorCategory, code: Int?, message: String), URLSession?, Task<Void, Never>?)
        }

        let resolution = lock.withLock { () -> Resolution in
            if let httpStatus { state.lastHTTPStatus = httpStatus }
            if let closeCode { state.lastCloseCode = closeCode }
            if let closeReason, !closeReason.isEmpty { state.lastCloseReason = closeReason }

            guard !state.isDisconnecting, !state.hasTerminated else {
                return .ignore
            }

            state.hasTerminated = true
            let activeSession = state.session
            let activeReceive = state.receiveTask
            state.session = nil
            state.webSocketTask = nil
            state.receiveTask = nil

            if state.lastFatalErrorCategory != nil {
                return .finishSilently(activeSession, activeReceive)
            }

            let classified = Self.classifyTransportError(
                error,
                httpStatus: state.lastHTTPStatus,
                closeCode: state.lastCloseCode,
                closeReason: state.lastCloseReason
            )
            return .emit(classified, activeSession, activeReceive)
        }

        switch resolution {
        case .ignore:
            return
        case .finishSilently(let activeSession, let activeReceive):
            activeReceive?.cancel()
            activeSession?.invalidateAndCancel()
            continuation.finish()
        case .emit(let classified, let activeSession, let activeReceive):
            activeReceive?.cancel()
            activeSession?.invalidateAndCancel()
            if Self.isFatalCategory(classified.category) {
                DebugLog.shared.error(
                    "Gemini Live transport error (category=\(classified.category), code=\(classified.code.map(String.init) ?? "none")): \(classified.message)",
                    category: "gemini"
                )
                continuation.yield(.error(code: classified.code, message: classified.message, category: classified.category))
            } else {
                DebugLog.shared.warning(
                    "Gemini Live disconnected (code=\(classified.code.map(String.init) ?? "none")): \(classified.message)",
                    category: "gemini"
                )
                continuation.yield(.disconnected(reason: classified.message))
            }
            continuation.finish()
        }
    }

    private static func isFatalCategory(_ category: ErrorCategory) -> Bool {
        switch category {
        case .apiKeyInvalid, .quotaExceeded, .modelUnavailable:
            return true
        case .permissionMissing, .network, .unknown:
            return false
        }
    }

    private static func normalizedCloseCode(_ code: URLSessionWebSocketTask.CloseCode) -> URLSessionWebSocketTask.CloseCode? {
        code == .invalid ? nil : code
    }

    private static func decodeCloseReason(_ data: Data?) -> String? {
        guard let data, !data.isEmpty,
              let text = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines),
              !text.isEmpty else {
            return nil
        }
        return text
    }
}

private final class TimeoutFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var timedOut = false

    func markTimedOut() {
        lock.withLock {
            timedOut = true
        }
    }

    var didTimeOut: Bool {
        lock.withLock {
            timedOut
        }
    }
}

private final class WebSocketDelegateBridge: NSObject, URLSessionWebSocketDelegate, @unchecked Sendable {
    private weak var owner: GeminiLiveSession?

    init(owner: GeminiLiveSession) {
        self.owner = owner
    }

    func urlSession(
        _ session: URLSession,
        webSocketTask: URLSessionWebSocketTask,
        didOpenWithProtocol protocol: String?
    ) {
        owner?.handleDidOpen(protocolName: `protocol`)
    }

    func urlSession(
        _ session: URLSession,
        webSocketTask: URLSessionWebSocketTask,
        didCloseWith closeCode: URLSessionWebSocketTask.CloseCode,
        reason: Data?
    ) {
        owner?.handleDidClose(closeCode: closeCode, reasonData: reason)
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        didCompleteWithError error: Error?
    ) {
        let httpStatus = (task.response as? HTTPURLResponse)?.statusCode
        owner?.handleDidComplete(httpStatus: httpStatus, error: error)
    }
}
