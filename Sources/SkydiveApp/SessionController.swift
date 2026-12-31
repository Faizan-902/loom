import Combine
import Foundation
import SkydiveCore

/// Coordinates permissions, API key lookup, capture services, `BrainSession`, `ActionExecutor`,
/// `KillSwitch`, auto-reconnect, dry-run self-check, and published UI state for the overlay and menu bar.
@MainActor
final class SessionController: ObservableObject {
    @Published private(set) var phase: SessionPhase = .idle
    @Published private(set) var statusText: String = "Idle"
    @Published private(set) var bubbles: [TranscriptBubble] = []
    @Published private(set) var isMuted: Bool = false
    @Published private(set) var isOverlayVisible: Bool = false
    @Published private(set) var lastError: String?
    @Published private(set) var lastErrorCategory: ErrorCategory?
    @Published private(set) var isActive: Bool = false

    var onRequestOnboarding: (@MainActor () -> Void)?
    var onRequestSettings: (@MainActor () -> Void)?

    private(set) var config: AppConfig
    let keychainStore: KeychainStore
    let permissionChecker: PermissionChecker
    let screenCapture: ScreenCaptureService
    let audioCapture: AudioCaptureService
    let actionExecutor: ActionExecutor
    let killSwitch: KillSwitch

    private let brainFactory: @Sendable () -> any BrainSession
    private var stateMachine = SessionStateMachine()
    private let outboundSender = OutboundSender()

    private var brain: (any BrainSession)?
    private var activeAPIKey: String?
    private var sessionGeneration: UInt64 = 0
    private var brainGeneration: UInt64 = 0
    private var hasStartedCapture = false
    private var isReconnecting = false
    private var isDryRunActive = false

    private var eventConsumerTask: Task<Void, Never>?
    private var connectTask: Task<Void, Never>?
    private var toolExecutionTask: Task<Void, Never>?
    private var dryRunTask: Task<Void, Never>?
    private var pendingScreenStartTask: Task<Void, Never>?
    private var pendingScreenStopTask: Task<Void, Never>?
    private var screenStartGeneration: UInt64 = 0
    private var dryRunExecutor: ActionExecutor?

    private var pendingToolCalls: [ToolCallRequest] = []
    private var cancelledCallIDs: Set<String> = []
    private var toolTurnGeneration: UInt64 = 0
    private var activeToolCallID: String?
    private var pendingInputTranscript = ""
    private var pendingOutputTranscript = ""

    init(
        config: AppConfig = AppConfig.load(),
        keychainStore: KeychainStore = KeychainStore(),
        permissionChecker: PermissionChecker = PermissionChecker(),
        screenCapture: ScreenCaptureService? = nil,
        audioCapture: AudioCaptureService = AudioCaptureService(),
        actionExecutor: ActionExecutor? = nil,
        killSwitch: KillSwitch = KillSwitch(),
        brainFactory: @escaping @Sendable () -> any BrainSession = { GeminiLiveSession() }
    ) {
        let clamped = config.clamped()
        let resolvedScreenCapture = screenCapture ?? ScreenCaptureService(config: clamped)
        let resolvedExecutor = actionExecutor ?? ActionExecutor(
            actionSpeed: clamped.actionSpeed,
            dryRunMode: false,
            geometryProvider: { resolvedScreenCapture.currentGeometry }
        )

        self.config = clamped
        self.keychainStore = keychainStore
        self.permissionChecker = permissionChecker
        self.screenCapture = resolvedScreenCapture
        self.audioCapture = audioCapture
        self.actionExecutor = resolvedExecutor
        self.killSwitch = killSwitch
        self.brainFactory = brainFactory

        self.killSwitch.onTrigger = { [weak self] in
            self?.stopSession(reason: "Kill switch (double-Escape)")
        }
    }

    // MARK: - Public Controls

    func startSession() {
        guard !isActive, !isDryRunActive else { return }

        let permissions = permissionChecker.checkAll()
        guard permissions.allGranted else {
            let missing = permissions.missingPermissions.map(\.displayName).joined(separator: ", ")
            let message = "Missing required permissions: \(missing)."
            DebugLog.shared.warning("Cannot start session: \(message)", category: "session")
            lastError = message
            lastErrorCategory = .permissionMissing
            onRequestOnboarding?()
            return
        }

        guard let rawKey = keychainStore.load()?.trimmingCharacters(in: .whitespacesAndNewlines),
              !rawKey.isEmpty else {
            let message = "Gemini API key is missing. Add it in Settings."
            DebugLog.shared.warning("Cannot start session: API key missing.", category: "session")
            lastError = message
            lastErrorCategory = .apiKeyInvalid
            onRequestSettings?()
            return
        }

        sessionGeneration &+= 1
        brainGeneration &+= 1
        let sessionGen = sessionGeneration
        let brainGen = brainGeneration

        lastError = nil
        lastErrorCategory = nil
        hasStartedCapture = false
        isReconnecting = false
        isDryRunActive = false
        pendingToolCalls.removeAll()
        cancelledCallIDs.removeAll()
        toolTurnGeneration &+= 1
        activeToolCallID = nil
        resetPendingTranscripts()
        stateMachine.clearTranscript()
        activeAPIKey = rawKey
        outboundSender.clear()

        stateMachine.transition(.startRequested)
        isOverlayVisible = true
        syncFromStateMachine()

        if !killSwitch.start() {
            DebugLog.shared.warning("KillSwitch did not activate for session.", category: "session")
        }

        let newBrain = brainFactory()
        brain = newBrain
        DebugLog.shared.info("Starting session (model=\(config.modelID)).", category: "session")

        startEventConsumer(for: newBrain, sessionGen: sessionGen, brainGen: brainGen)
        startConnect(for: newBrain, apiKey: rawKey, sessionGen: sessionGen, brainGen: brainGen, isReconnect: false)
    }

    func stopSession(reason: String = "User requested stop") {
        let hasWork = isActive
            || isDryRunActive
            || brain != nil
            || isOverlayVisible
            || killSwitch.isRunning
            || lastError != nil
        guard hasWork else { return }

        DebugLog.shared.info("Stopping session: \(DebugLog.redact(reason))", category: "session")

        sessionGeneration &+= 1
        brainGeneration &+= 1
        let stopGen = sessionGeneration

        isReconnecting = false
        isDryRunActive = false
        hasStartedCapture = false
        activeAPIKey = nil
        pendingToolCalls.removeAll()
        cancelledCallIDs.removeAll()
        toolTurnGeneration &+= 1
        activeToolCallID = nil
        resetPendingTranscripts()
        outboundSender.clear()

        stateMachine.transition(.stopRequested)
        syncFromStateMachine()

        actionExecutor.cancelAllPending()
        dryRunExecutor?.cancelAllPending()
        dryRunExecutor = nil

        let previousStart = pendingScreenStartTask
        cancelTasks()
        killSwitch.stop()
        audioCapture.stop()

        let oldBrain = brain
        brain = nil

        lastError = nil
        lastErrorCategory = nil
        isOverlayVisible = false

        stateMachine.transition(.stopped)
        syncFromStateMachine()

        let previousStop = pendingScreenStopTask
        pendingScreenStopTask = Task { [screenCapture, oldBrain] in
            await previousStart?.value
            await previousStop?.value
            await screenCapture.stop()
            if let oldBrain {
                await oldBrain.disconnect()
            }
            await MainActor.run { [weak self] in
                guard let self, self.sessionGeneration == stopGen else { return }
                self.outboundSender.clear()
            }
        }
    }

    func toggleSession() {
        if isActive || isDryRunActive {
            stopSession(reason: "Toggle hotkey")
        } else {
            startSession()
        }
    }

    func toggleMute() {
        let nextMuted = !stateMachine.isMuted
        stateMachine.isMuted = nextMuted
        audioCapture.isMuted = nextMuted
        syncFromStateMachine()
    }

    func sendTypedText(_ text: String) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        guard !isDryRunActive, !isReconnecting else { return }
        switch phase {
        case .listening, .acting:
            break
        case .idle, .starting, .reconnecting, .stopping, .error:
            DebugLog.shared.debug("Ignored typed command while session phase is not ready.", category: "session")
            return
        }

        let sessionGen = sessionGeneration
        guard outboundSender.sendText(trimmed, expectedGeneration: sessionGen) else {
            DebugLog.shared.debug("Ignored typed command because outbound sender is not ready.", category: "session")
            return
        }

        finalizePendingTranscripts()
        stateMachine.appendOrUpdateTranscript(role: .user, text: trimmed, isFinal: true)
        syncFromStateMachine()
    }

    func updateConfig(_ newConfig: AppConfig) {
        let clamped = newConfig.clamped()
        config = clamped
        screenCapture.updateConfig(clamped)
        actionExecutor.setActionSpeed(clamped.actionSpeed)
        dryRunExecutor?.setActionSpeed(clamped.actionSpeed)
    }

    func dismissError() {
        lastError = nil
        lastErrorCategory = nil
        guard !isActive, !isDryRunActive else { return }
        if case .error = phase {
            stateMachine.transition(.stopped)
        }
        isOverlayVisible = false
        syncFromStateMachine()
    }

    func runDryRunSelfCheck() {
        guard !isActive, !isDryRunActive else { return }

        sessionGeneration &+= 1
        brainGeneration &+= 1
        let sessionGen = sessionGeneration

        lastError = nil
        lastErrorCategory = nil
        isReconnecting = false
        isDryRunActive = true
        pendingToolCalls.removeAll()
        cancelledCallIDs.removeAll()
        toolTurnGeneration &+= 1
        activeToolCallID = nil
        resetPendingTranscripts()
        stateMachine.clearTranscript()
        outboundSender.clear()

        stateMachine.transition(.startRequested)
        stateMachine.transition(.setupCompleted)
        isOverlayVisible = true
        syncFromStateMachine()
        statusText = "Dry-run self-check starting…"

        if !killSwitch.start() {
            DebugLog.shared.debug("KillSwitch inactive during dry-run (Accessibility may not be granted yet).", category: "session")
        }

        let executor = ActionExecutor(actionSpeed: config.actionSpeed, dryRunMode: true, dryRunMovesCursor: false)
        dryRunExecutor = executor

        dryRunTask = Task { [weak self] in
            let report = await DryRunScript.runInteractive(
                executor: executor,
                onStatus: { [weak self] status in
                    Task { @MainActor [weak self] in
                        guard let self,
                              self.sessionGeneration == sessionGen,
                              self.isDryRunActive else { return }
                        self.statusText = status
                    }
                },
                onBubble: { [weak self] bubble in
                    Task { @MainActor [weak self] in
                        guard let self,
                              self.sessionGeneration == sessionGen,
                              self.isDryRunActive else { return }
                        self.stateMachine.appendOrUpdateTranscript(role: .system, text: bubble, isFinal: true)
                        self.bubbles = self.stateMachine.bubbles
                    }
                }
            )

            await MainActor.run { [weak self] in
                guard let self,
                      self.sessionGeneration == sessionGen,
                      self.isDryRunActive else { return }
                self.killSwitch.stop()
                self.isDryRunActive = false
                self.dryRunExecutor = nil
                self.dryRunTask = nil
                self.stateMachine.transition(.stopped)
                self.phase = self.stateMachine.phase
                self.isActive = false
                self.bubbles = self.stateMachine.bubbles

                if report.passed {
                    self.statusText = "Dry-run self-check passed (\(report.steps.count) steps)."
                } else {
                    let message = report.failureMessage ?? "Dry-run self-check failed."
                    self.statusText = message
                    self.lastError = message
                    self.lastErrorCategory = .unknown
                }
                self.isOverlayVisible = true
            }
        }
    }

    // MARK: - Brain Lifecycle

    private func startEventConsumer(
        for targetBrain: any BrainSession,
        sessionGen: UInt64,
        brainGen: UInt64
    ) {
        eventConsumerTask?.cancel()
        eventConsumerTask = Task { [weak self] in
            for await event in targetBrain.events {
                if Task.isCancelled { return }
                await MainActor.run { [weak self] in
                    self?.handleBrainEvent(event, sessionGen: sessionGen, brainGen: brainGen)
                }
            }
        }
    }

    private func startConnect(
        for targetBrain: any BrainSession,
        apiKey: String,
        sessionGen: UInt64,
        brainGen: UInt64,
        isReconnect: Bool
    ) {
        let modelID = config.modelID
        connectTask?.cancel()
        connectTask = Task { [weak self] in
            do {
                try await targetBrain.connect(apiKey: apiKey, modelID: modelID)
            } catch is CancellationError {
                return
            } catch {
                await MainActor.run { [weak self] in
                    guard let self,
                          self.sessionGeneration == sessionGen,
                          self.brainGeneration == brainGen,
                          self.isActive else { return }

                    let category: ErrorCategory
                    let message: String
                    if let liveError = error as? GeminiLiveError {
                        category = liveError.category
                        message = liveError.errorDescription ?? "Failed to connect to Gemini Live."
                    } else {
                        category = .network
                        message = DebugLog.redact(error.localizedDescription)
                    }

                    if isReconnect {
                        let reconnectMessage = Self.isConfigError(category)
                            ? message
                            : "Reconnect failed: \(message)"
                        self.failSession(message: reconnectMessage, category: category, viaReconnectFailed: !Self.isConfigError(category))
                    } else {
                        self.failSession(message: message, category: category)
                    }
                }
            }
        }
    }

    private func handleBrainEvent(_ event: BrainEvent, sessionGen: UInt64, brainGen: UInt64) {
        guard sessionGeneration == sessionGen,
              brainGeneration == brainGen,
              isActive,
              phase != .stopping else {
            return
        }

        switch event {
        case .setupComplete:
            handleSetupComplete(sessionGen: sessionGen, brainGen: brainGen)

        case .inputTranscription(let text):
            appendStreamingTranscript(role: .user, delta: text)

        case .outputTranscription(let text):
            appendStreamingTranscript(role: .agent, delta: text)

        case .interrupted:
            DebugLog.shared.info("Session interrupted; cancelling pending actions.", category: "session")
            toolTurnGeneration &+= 1
            if let activeID = activeToolCallID {
                cancelledCallIDs.insert(activeID)
                activeToolCallID = nil
            }
            actionExecutor.cancelAllPending()
            pendingToolCalls.removeAll()
            finalizePendingTranscripts()
            if case .acting = phase {
                stateMachine.transition(.actionFinished)
            }
            syncFromStateMachine()

        case .turnComplete:
            finalizePendingTranscripts()
            syncFromStateMachine()

        case .toolCalls(let calls):
            guard !isReconnecting else { return }
            finalizePendingTranscripts()
            pendingToolCalls.append(contentsOf: calls)
            if toolExecutionTask == nil {
                toolExecutionTask = Task { [weak self] in
                    await self?.drainToolCalls(sessionGen: sessionGen, brainGen: brainGen)
                }
            }

        case .toolCallCancellation(let ids):
            let idSet = Set(ids)
            cancelledCallIDs.formUnion(idSet)
            if let activeID = activeToolCallID, idSet.contains(activeID) {
                activeToolCallID = nil
            }
            pendingToolCalls.removeAll { idSet.contains($0.id) }
            actionExecutor.cancelAllPending()
            if case .acting = phase {
                stateMachine.transition(.actionFinished)
            }
            syncFromStateMachine()

        case .error(let code, let message, let category):
            let safeMessage = DebugLog.redact(message)
            DebugLog.shared.error(
                "Brain error (category=\(category), code=\(code.map(String.init) ?? "none")): \(safeMessage)",
                category: "session"
            )
            if Self.isConfigError(category) {
                let friendly = GeminiLiveSession.friendlyMessage(for: category, rawMessage: safeMessage, modelID: config.modelID)
                failSession(message: friendly, category: category)
            } else if category == .network {
                handleDisconnect(reason: safeMessage, sessionGen: sessionGen, brainGen: brainGen)
            } else {
                failSession(message: safeMessage, category: category)
            }

        case .disconnected(let reason):
            handleDisconnect(reason: reason, sessionGen: sessionGen, brainGen: brainGen)
        }
    }

    private func handleSetupComplete(sessionGen: UInt64, brainGen: UInt64) {
        guard let activeBrain = brain else { return }

        if case .reconnecting = phase {
            isReconnecting = false
            stateMachine.transition(.reconnectSucceeded)
            stateMachine.appendOrUpdateTranscript(role: .system, text: "Reconnected.", isFinal: true)
            syncFromStateMachine()
            outboundSender.setBrain(activeBrain, generation: sessionGen, enabled: true)
            if hasStartedCapture {
                screenCapture.forceNextFrame()
            } else {
                startCaptureServicesIfNeeded(sessionGen: sessionGen, brainGen: brainGen)
            }
            DebugLog.shared.info("Session reconnected successfully.", category: "session")
            return
        }

        guard case .starting = phase else { return }
        stateMachine.transition(.setupCompleted)
        syncFromStateMachine()

        outboundSender.setBrain(activeBrain, generation: sessionGen, enabled: true)
        startCaptureServicesIfNeeded(sessionGen: sessionGen, brainGen: brainGen)
    }

    private func startCaptureServicesIfNeeded(sessionGen: UInt64, brainGen: UInt64) {
        guard !hasStartedCapture else { return }
        hasStartedCapture = true

        audioCapture.isMuted = stateMachine.isMuted
        let sender = outboundSender

        do {
            try audioCapture.start { chunk in
                sender.sendAudioChunk(chunk, expectedGeneration: sessionGen)
            }
        } catch {
            failSession(message: "Microphone capture failed: \(DebugLog.redact(error.localizedDescription))", category: .unknown)
            return
        }

        let previousStop = pendingScreenStopTask
        pendingScreenStopTask = nil
        let previousStart = pendingScreenStartTask
        previousStart?.cancel()
        screenStartGeneration &+= 1
        let startGen = screenStartGeneration

        pendingScreenStartTask = Task { [weak self, screenCapture] in
            await previousStart?.value
            await previousStop?.value

            let stillActive: Bool
            if Task.isCancelled {
                stillActive = false
            } else {
                stillActive = await MainActor.run { [weak self] () -> Bool in
                    guard let self else { return false }
                    return self.sessionGeneration == sessionGen
                        && self.brainGeneration == brainGen
                        && self.isActive
                }
            }

            if stillActive && !Task.isCancelled {
                do {
                    try await screenCapture.start(
                        onFrame: { frame in
                            sender.sendVideoFrame(frame.jpegData, expectedGeneration: sessionGen)
                        },
                        onError: { [weak self] error in
                            Task { @MainActor [weak self] in
                                guard let self,
                                      self.sessionGeneration == sessionGen,
                                      self.isActive else { return }
                                self.failSession(
                                    message: "Screen capture stopped: \(DebugLog.redact(error.localizedDescription))",
                                    category: .unknown
                                )
                            }
                        }
                    )
                } catch {
                    if !Task.isCancelled {
                        await MainActor.run { [weak self] in
                            guard let self,
                                  self.sessionGeneration == sessionGen,
                                  self.isActive else { return }
                            self.failSession(
                                message: "Screen capture failed: \(DebugLog.redact(error.localizedDescription))",
                                category: .unknown
                            )
                        }
                    }
                }
            }

            await MainActor.run { [weak self] in
                guard let self, self.screenStartGeneration == startGen else { return }
                self.pendingScreenStartTask = nil
            }
        }
    }

    private func handleDisconnect(reason: String, sessionGen: UInt64, brainGen: UInt64) {
        guard sessionGeneration == sessionGen,
              brainGeneration == brainGen,
              isActive,
              phase != .stopping else {
            return
        }

        let safeReason = DebugLog.redact(reason)

        if case .reconnecting = phase {
            failSession(message: "Reconnect failed: \(safeReason)", category: .network, viaReconnectFailed: true)
            return
        }

        guard stateMachine.reconnectAttempts < stateMachine.maxReconnectAttempts,
              let apiKey = activeAPIKey else {
            failSession(message: "Connection lost: \(safeReason)", category: .network)
            return
        }

        DebugLog.shared.warning("Connection lost (\(safeReason)); attempting reconnect.", category: "session")

        // Keep screen capture and audio capture alive, but drop outgoing frames while reconnecting.
        outboundSender.setEnabled(false)
        isReconnecting = true
        actionExecutor.cancelAllPending()
        pendingToolCalls.removeAll()
        cancelledCallIDs.removeAll()
        toolTurnGeneration &+= 1
        activeToolCallID = nil
        resetPendingTranscripts()
        toolExecutionTask?.cancel()
        toolExecutionTask = nil

        stateMachine.transition(.connectionLost)
        syncFromStateMachine()

        let oldBrain = brain
        brain = nil
        eventConsumerTask?.cancel()
        eventConsumerTask = nil
        connectTask?.cancel()
        connectTask = nil

        if let oldBrain {
            Task {
                await oldBrain.disconnect()
            }
        }

        brainGeneration &+= 1
        let nextBrainGen = brainGeneration
        let replacementBrain = brainFactory()
        brain = replacementBrain

        startEventConsumer(for: replacementBrain, sessionGen: sessionGen, brainGen: nextBrainGen)
        startConnect(for: replacementBrain, apiKey: apiKey, sessionGen: sessionGen, brainGen: nextBrainGen, isReconnect: true)
    }

    private func failSession(message: String, category: ErrorCategory, viaReconnectFailed: Bool = false) {
        let safeMessage = DebugLog.redact(message)
        DebugLog.shared.error("Session failed (category=\(category)): \(safeMessage)", category: "session")

        sessionGeneration &+= 1
        brainGeneration &+= 1

        isReconnecting = false
        isDryRunActive = false
        hasStartedCapture = false
        activeAPIKey = nil
        pendingToolCalls.removeAll()
        cancelledCallIDs.removeAll()
        toolTurnGeneration &+= 1
        activeToolCallID = nil
        resetPendingTranscripts()
        outboundSender.clear()

        actionExecutor.cancelAllPending()
        dryRunExecutor?.cancelAllPending()
        dryRunExecutor = nil

        let previousStart = pendingScreenStartTask
        cancelTasks()
        killSwitch.stop()
        audioCapture.stop()

        let oldBrain = brain
        brain = nil

        if viaReconnectFailed {
            stateMachine.transition(.reconnectFailed(safeMessage))
        } else {
            stateMachine.transition(.failed(message: safeMessage, category: category))
        }

        lastError = safeMessage
        lastErrorCategory = category
        isOverlayVisible = true
        syncFromStateMachine()

        let previousStop = pendingScreenStopTask
        pendingScreenStopTask = Task { [screenCapture, oldBrain] in
            await previousStart?.value
            await previousStop?.value
            await screenCapture.stop()
            if let oldBrain {
                await oldBrain.disconnect()
            }
        }
    }

    // MARK: - Tool Execution

    private func drainToolCalls(sessionGen: UInt64, brainGen: UInt64) async {
        defer {
            if sessionGeneration == sessionGen && brainGeneration == brainGen {
                toolExecutionTask = nil
                activeToolCallID = nil
            }
        }

        while !pendingToolCalls.isEmpty {
            guard !Task.isCancelled,
                  sessionGeneration == sessionGen,
                  brainGeneration == brainGen,
                  isActive,
                  !isReconnecting,
                  let activeBrain = brain else {
                return
            }

            let request = pendingToolCalls.removeFirst()
            if cancelledCallIDs.contains(request.id) {
                continue
            }
            let turnGen = toolTurnGeneration

            let action: AgentAction
            do {
                action = try ToolSchema.decode(name: request.name, args: request.args)
            } catch {
                let errorOutput = "Error: \(error.localizedDescription)"
                DebugLog.shared.warning("Tool decode failed for '\(request.name)': \(error.localizedDescription)", category: "session")
                await sendToolResponseAndForceFrame(
                    brain: activeBrain,
                    callID: request.id,
                    name: request.name,
                    output: errorOutput,
                    sessionGen: sessionGen,
                    brainGen: brainGen,
                    turnGen: turnGen
                )
                continue
            }

            if case .finish(let summary) = action {
                let displaySummary = summary.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                    ? "Task finished."
                    : summary
                pendingToolCalls.removeAll()
                stateMachine.transition(.taskFinished(summary: displaySummary))
                stateMachine.appendOrUpdateTranscript(role: .system, text: displaySummary, isFinal: true)
                syncFromStateMachine()
                statusText = action.statusDescription

                await sendToolResponseAndForceFrame(
                    brain: activeBrain,
                    callID: request.id,
                    name: request.name,
                    output: displaySummary,
                    sessionGen: sessionGen,
                    brainGen: brainGen,
                    turnGen: turnGen
                )
                continue
            }

            activeToolCallID = request.id
            stateMachine.transition(.actionStarted(action.statusDescription))
            syncFromStateMachine()

            let result = await actionExecutor.execute(action) { [weak self] status in
                Task { @MainActor [weak self] in
                    guard let self,
                          self.sessionGeneration == sessionGen,
                          self.brainGeneration == brainGen,
                          self.toolTurnGeneration == turnGen,
                          !self.cancelledCallIDs.contains(request.id),
                          self.activeToolCallID == request.id,
                          case .acting = self.phase,
                          self.isActive,
                          !self.isReconnecting else { return }
                    self.statusText = status
                }
            }

            if activeToolCallID == request.id {
                activeToolCallID = nil
            }

            guard !Task.isCancelled,
                  sessionGeneration == sessionGen,
                  brainGeneration == brainGen,
                  isActive,
                  !isReconnecting else {
                return
            }

            if toolTurnGeneration != turnGen || cancelledCallIDs.contains(request.id) || result == "Cancelled" {
                if toolTurnGeneration == turnGen, case .acting = phase {
                    stateMachine.transition(.actionFinished)
                    syncFromStateMachine()
                }
                continue
            }

            await sendToolResponseAndForceFrame(
                brain: activeBrain,
                callID: request.id,
                name: request.name,
                output: result,
                sessionGen: sessionGen,
                brainGen: brainGen,
                turnGen: turnGen
            )

            if toolTurnGeneration == turnGen, !cancelledCallIDs.contains(request.id), case .acting = phase {
                stateMachine.transition(.actionFinished)
                syncFromStateMachine()
            }
        }
    }

    private func sendToolResponseAndForceFrame(
        brain activeBrain: any BrainSession,
        callID: String,
        name: String,
        output: String,
        sessionGen: UInt64,
        brainGen: UInt64,
        turnGen: UInt64
    ) async {
        guard sessionGeneration == sessionGen,
              brainGeneration == brainGen,
              toolTurnGeneration == turnGen,
              !cancelledCallIDs.contains(callID),
              isActive,
              !isReconnecting else {
            return
        }

        do {
            try await activeBrain.sendToolResponse(callID: callID, name: name, output: output)
        } catch {
            DebugLog.shared.warning(
                "Failed to send tool response for '\(name)': \(DebugLog.redact(error.localizedDescription))",
                category: "session"
            )
        }

        guard sessionGeneration == sessionGen,
              brainGeneration == brainGen,
              toolTurnGeneration == turnGen,
              !cancelledCallIDs.contains(callID),
              isActive,
              !isReconnecting else {
            return
        }
        screenCapture.forceNextFrame()
    }

    // MARK: - Transcripts & Helpers

    private func appendStreamingTranscript(role: TranscriptBubble.Role, delta: String) {
        guard !delta.isEmpty else { return }

        switch role {
        case .user:
            if !pendingOutputTranscript.isEmpty {
                finalizePendingTranscript(role: .agent)
            }
            pendingInputTranscript += delta
            let display = pendingInputTranscript.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !display.isEmpty else { return }
            stateMachine.appendOrUpdateTranscript(role: .user, text: display, isFinal: false)
        case .agent:
            if !pendingInputTranscript.isEmpty {
                finalizePendingTranscript(role: .user)
            }
            pendingOutputTranscript += delta
            let display = pendingOutputTranscript.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !display.isEmpty else { return }
            stateMachine.appendOrUpdateTranscript(role: .agent, text: display, isFinal: false)
        case .system:
            stateMachine.appendOrUpdateTranscript(role: .system, text: delta, isFinal: true)
        }
        syncFromStateMachine()
    }

    private func finalizePendingTranscripts() {
        finalizePendingTranscript(role: .user)
        finalizePendingTranscript(role: .agent)
    }

    private func finalizePendingTranscript(role: TranscriptBubble.Role) {
        switch role {
        case .user:
            let display = pendingInputTranscript.trimmingCharacters(in: .whitespacesAndNewlines)
            pendingInputTranscript = ""
            if !display.isEmpty {
                stateMachine.appendOrUpdateTranscript(role: .user, text: display, isFinal: true)
            }
        case .agent:
            let display = pendingOutputTranscript.trimmingCharacters(in: .whitespacesAndNewlines)
            pendingOutputTranscript = ""
            if !display.isEmpty {
                stateMachine.appendOrUpdateTranscript(role: .agent, text: display, isFinal: true)
            }
        case .system:
            break
        }
    }

    private func resetPendingTranscripts() {
        pendingInputTranscript = ""
        pendingOutputTranscript = ""
    }

    private func cancelTasks() {
        eventConsumerTask?.cancel()
        eventConsumerTask = nil
        connectTask?.cancel()
        connectTask = nil
        toolExecutionTask?.cancel()
        toolExecutionTask = nil
        dryRunTask?.cancel()
        dryRunTask = nil
        pendingScreenStartTask?.cancel()
        pendingScreenStartTask = nil
        screenStartGeneration &+= 1
    }

    private func syncFromStateMachine() {
        phase = stateMachine.phase
        statusText = stateMachine.statusText
        bubbles = stateMachine.bubbles
        isMuted = stateMachine.isMuted
        isActive = stateMachine.isActive
    }

    private static func isConfigError(_ category: ErrorCategory) -> Bool {
        switch category {
        case .apiKeyInvalid, .quotaExceeded, .modelUnavailable:
            return true
        case .permissionMissing, .network, .unknown:
            return false
        }
    }
}

/// Thread-safe, bounded FIFO gate that serializes outbound audio, video, and typed text sends
/// through a single worker task and drops queued items cleanly during reconnect or teardown.
private final class OutboundSender: @unchecked Sendable {
    static let maxQueuedAudioChunks = 15
    static let maxQueuedVideoFrames = 1
    static let maxQueuedTextMessages = 16

    private enum OutboundItem: Sendable {
        case audio(Data)
        case video(Data)
        case text(String)
    }

    private struct State {
        var brain: (any BrainSession)?
        var generation: UInt64 = 0
        var epoch: UInt64 = 0
        var isEnabled = false
        var isWorkerRunning = false
        var queue: [OutboundItem] = []
        var workerTask: Task<Void, Never>?
    }

    private let lock = NSLock()
    private var state = State()

    func setBrain(_ brain: any BrainSession, generation: UInt64, enabled: Bool) {
        let cancelledWorker: Task<Void, Never>? = lock.withLock {
            let previous = state.workerTask
            state.workerTask = nil
            state.isWorkerRunning = false
            state.epoch &+= 1
            state.queue.removeAll(keepingCapacity: false)
            state.brain = brain
            state.generation = generation
            state.isEnabled = enabled
            return previous
        }
        cancelledWorker?.cancel()
    }

    func setEnabled(_ enabled: Bool) {
        let cancelledWorker: Task<Void, Never>? = lock.withLock {
            state.isEnabled = enabled
            guard !enabled else { return nil }
            let previous = state.workerTask
            state.workerTask = nil
            state.isWorkerRunning = false
            state.epoch &+= 1
            state.queue.removeAll(keepingCapacity: false)
            return previous
        }
        cancelledWorker?.cancel()
    }

    func clear() {
        let cancelledWorker: Task<Void, Never>? = lock.withLock {
            let previous = state.workerTask
            state.workerTask = nil
            state.isWorkerRunning = false
            state.brain = nil
            state.generation &+= 1
            state.epoch &+= 1
            state.isEnabled = false
            state.queue.removeAll(keepingCapacity: false)
            return previous
        }
        cancelledWorker?.cancel()
    }

    func sendAudioChunk(_ pcmData: Data, expectedGeneration: UInt64) {
        _ = enqueue(.audio(pcmData), expectedGeneration: expectedGeneration)
    }

    func sendVideoFrame(_ jpegData: Data, expectedGeneration: UInt64) {
        _ = enqueue(.video(jpegData), expectedGeneration: expectedGeneration)
    }

    @discardableResult
    func sendText(_ text: String, expectedGeneration: UInt64) -> Bool {
        enqueue(.text(text), expectedGeneration: expectedGeneration)
    }

    private func enqueue(_ item: OutboundItem, expectedGeneration: UInt64) -> Bool {
        let (enqueued, workerEpoch): (Bool, UInt64?) = lock.withLock {
            guard state.isEnabled,
                  state.generation == expectedGeneration,
                  state.brain != nil else {
                return (false, nil)
            }

            switch item {
            case .video:
                dropOldestMatching(&state.queue, maxCount: Self.maxQueuedVideoFrames) {
                    if case .video = $0 { return true }
                    return false
                }
            case .audio:
                dropOldestMatching(&state.queue, maxCount: Self.maxQueuedAudioChunks) {
                    if case .audio = $0 { return true }
                    return false
                }
            case .text:
                dropOldestMatching(&state.queue, maxCount: Self.maxQueuedTextMessages) {
                    if case .text = $0 { return true }
                    return false
                }
            }

            state.queue.append(item)
            if !state.isWorkerRunning {
                state.isWorkerRunning = true
                state.epoch &+= 1
                return (true, state.epoch)
            }
            return (true, nil)
        }

        guard let epoch = workerEpoch else {
            return enqueued
        }

        let task = Task<Void, Never> { [weak self] in
            guard let self else { return }
            await self.runWorker(epoch: epoch)
        }

        let cancelImmediately = lock.withLock { () -> Bool in
            guard state.epoch == epoch, state.isEnabled, state.isWorkerRunning else {
                return true
            }
            state.workerTask = task
            return false
        }
        if cancelImmediately {
            task.cancel()
        }
        return true
    }

    private func runWorker(epoch: UInt64) async {
        while !Task.isCancelled {
            let next: (brain: any BrainSession, item: OutboundItem)? = lock.withLock {
                guard state.epoch == epoch, state.isEnabled, let brain = state.brain else {
                    if state.epoch == epoch {
                        state.workerTask = nil
                        state.isWorkerRunning = false
                    }
                    return nil
                }
                guard !state.queue.isEmpty else {
                    state.workerTask = nil
                    state.isWorkerRunning = false
                    return nil
                }
                return (brain, state.queue.removeFirst())
            }

            guard let (brain, item) = next else { return }

            do {
                switch item {
                case .audio(let pcmData):
                    try await brain.sendAudioChunk(pcmData)
                case .video(let jpegData):
                    try await brain.sendVideoFrame(jpegData)
                case .text(let text):
                    try await brain.sendText(text)
                }
            } catch {
                switch item {
                case .audio:
                    DebugLog.shared.debug(
                        "Dropped audio chunk on send error: \(DebugLog.redact(error.localizedDescription))",
                        category: "session"
                    )
                case .video:
                    DebugLog.shared.debug(
                        "Dropped video frame on send error: \(DebugLog.redact(error.localizedDescription))",
                        category: "session"
                    )
                case .text:
                    DebugLog.shared.warning(
                        "Failed to send typed command: \(DebugLog.redact(error.localizedDescription))",
                        category: "session"
                    )
                }
            }
        }

        lock.withLock {
            if state.epoch == epoch {
                state.workerTask = nil
                state.isWorkerRunning = false
            }
        }
    }

    private func dropOldestMatching(
        _ queue: inout [OutboundItem],
        maxCount: Int,
        predicate: (OutboundItem) -> Bool
    ) {
        var matchingCount = queue.reduce(into: 0) { count, elem in
            if predicate(elem) { count += 1 }
        }
        while matchingCount >= maxCount,
              let index = queue.firstIndex(where: predicate) {
            queue.remove(at: index)
            matchingCount -= 1
        }
    }
}
