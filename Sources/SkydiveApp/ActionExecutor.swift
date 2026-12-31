import AppKit
import CoreGraphics
import Foundation
import SkydiveCore

/// Sequentially executes validated `AgentAction` commands on a dedicated serial `DispatchQueue`
/// with locked generation-token cancellation.
final class ActionExecutor: @unchecked Sendable {
    typealias GeometryProvider = @Sendable () -> DisplayGeometry
    typealias StatusHandler = @Sendable (String) -> Void
    typealias ExecutionObserver = @Sendable (AgentAction, UInt64) -> Void

    static let dragDurationSeconds: TimeInterval = 0.30
    static let scrollAmountRange: ClosedRange<Int> = 1...50
    static let waitSecondsRange: ClosedRange<Double> = 0.2...5.0
    static let waitPollIncrementSeconds: TimeInterval = 0.05
    static let pasteSettleDelaySeconds: TimeInterval = 0.06
    static let pasteRestoreDelaySeconds: TimeInterval = 0.12
    static let clickHoldDelaySeconds: TimeInterval = 0.02
    static let doubleClickGapSeconds: TimeInterval = 0.04
    static let keyHoldDelaySeconds: TimeInterval = 0.015
    static let pasteVirtualKeyCode: CGKeyCode = 9 // kVK_ANSI_V

    private static let modifierKeyCodes: [(flag: ModifierFlags, cgFlag: CGEventFlags, keyCode: CGKeyCode)] = [
        (.command, .maskCommand, 55),   // kVK_Command
        (.option, .maskAlternate, 58),  // kVK_Option
        (.control, .maskControl, 59),   // kVK_Control
        (.shift, .maskShift, 56)        // kVK_Shift
    ]

    private struct MutableState {
        var generation: UInt64 = 0
        var actionSpeed: Double
        var dryRunMode: Bool
        var dryRunMovesCursor: Bool
        var onWillExecute: ExecutionObserver?
    }

    private struct PasteboardSnapshot {
        let items: [[(NSPasteboard.PasteboardType, Data)]]
    }

    private let lock = NSLock()
    private var state: MutableState
    private let geometryProvider: GeometryProvider
    private let serialQueue = DispatchQueue(
        label: "local.faizankhan.skydive.action-executor",
        qos: .userInteractive
    )

    init(
        actionSpeed: Double = 0.15,
        dryRunMode: Bool = false,
        dryRunMovesCursor: Bool = false,
        geometryProvider: @escaping GeometryProvider = ActionExecutor.mainDisplayGeometry,
        onWillExecute: ExecutionObserver? = nil
    ) {
        self.state = MutableState(
            actionSpeed: Self.clampActionSpeed(actionSpeed),
            dryRunMode: dryRunMode,
            dryRunMovesCursor: dryRunMovesCursor,
            onWillExecute: onWillExecute
        )
        self.geometryProvider = geometryProvider
    }

    var isDryRunMode: Bool {
        lock.withLock { state.dryRunMode }
    }

    var currentGeneration: UInt64 {
        lock.withLock { state.generation }
    }

    func setActionSpeed(_ speed: Double) {
        lock.withLock {
            state.actionSpeed = Self.clampActionSpeed(speed)
        }
    }

    func setOnWillExecute(_ observer: ExecutionObserver?) {
        lock.withLock {
            state.onWillExecute = observer
        }
    }

    /// Increments the cancellation generation so queued and in-flight actions stop immediately.
    @discardableResult
    func cancelAllPending() -> UInt64 {
        let next = lock.withLock { () -> UInt64 in
            state.generation &+= 1
            return state.generation
        }
        DebugLog.shared.info("ActionExecutor cancelled pending actions (generation=\(next)).", category: "executor")
        return next
    }

    /// Enqueues a single action on the serial execution queue and returns a concise result string.
    func execute(
        _ action: AgentAction,
        onStatus: StatusHandler? = nil
    ) async -> String {
        let token = lock.withLock { state.generation }

        return await withCheckedContinuation { continuation in
            serialQueue.async { [weak self] in
                guard let self else {
                    continuation.resume(returning: "Cancelled")
                    return
                }
                let result = self.perform(action, generation: token, onStatus: onStatus)
                continuation.resume(returning: result)
            }
        }
    }

    /// Defensively clamps a `CGPoint` into `[bounds.minX, max(minX, maxX - 1)]` x `[bounds.minY, max(minY, maxY - 1)]`.
    static func clampedEventPoint(_ point: CGPoint, in bounds: CGRect) -> CGPoint {
        let maxX = max(bounds.minX, bounds.maxX - 1.0)
        let maxY = max(bounds.minY, bounds.maxY - 1.0)
        return CGPoint(
            x: min(max(point.x, bounds.minX), maxX),
            y: min(max(point.y, bounds.minY), maxY)
        )
    }

    /// Defensively clamps scroll notch count to `1...50`.
    static func clampedScrollAmount(_ amount: Int) -> Int {
        min(max(amount, scrollAmountRange.lowerBound), scrollAmountRange.upperBound)
    }

    /// Defensively clamps wait duration to `0.2...5.0` seconds.
    static func clampedWaitSeconds(_ seconds: Double) -> Double {
        guard seconds.isFinite else { return waitSecondsRange.lowerBound }
        return min(max(seconds, waitSecondsRange.lowerBound), waitSecondsRange.upperBound)
    }

    /// Searches standard macOS Applications folders and bundle identifiers for an app bundle.
    static func findApplicationURL(named rawName: String, fileManager: FileManager = .default) -> URL? {
        let trimmed = rawName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        // First try bundle identifier lookup when given a reverse-DNS style identifier.
        if trimmed.contains("."), !trimmed.contains(" "),
           let byBundleID = NSWorkspace.shared.urlForApplication(withBundleIdentifier: trimmed) {
            return byBundleID
        }

        let targetLower = trimmed.lowercased().hasSuffix(".app")
            ? String(trimmed.dropLast(4)).lowercased()
            : trimmed.lowercased()

        let searchDirectories: [URL] = [
            URL(fileURLWithPath: "/Applications", isDirectory: true),
            URL(fileURLWithPath: "/System/Applications", isDirectory: true),
            URL(fileURLWithPath: "/System/Applications/Utilities", isDirectory: true),
            fileManager.homeDirectoryForCurrentUser.appendingPathComponent("Applications", isDirectory: true)
        ]

        var displayNameMatch: URL?
        for directory in searchDirectories {
            guard let entries = try? fileManager.contentsOfDirectory(
                at: directory,
                includingPropertiesForKeys: [.isDirectoryKey],
                options: [.skipsHiddenFiles]
            ) else {
                continue
            }
            for entry in entries where entry.pathExtension.lowercased() == "app" {
                let baseName = entry.deletingPathExtension().lastPathComponent.lowercased()
                if baseName == targetLower {
                    return entry
                }
                if displayNameMatch == nil, let bundle = Bundle(url: entry) {
                    let displayName = (bundle.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String)?
                        .lowercased()
                    let bundleName = (bundle.object(forInfoDictionaryKey: "CFBundleName") as? String)?
                        .lowercased()
                    if displayName == targetLower || bundleName == targetLower {
                        displayNameMatch = entry
                    }
                }
            }
        }

        return displayNameMatch
    }

    static func mainDisplayGeometry() -> DisplayGeometry {
        let displayID = CGMainDisplayID()
        let bounds = CGDisplayBounds(displayID)
        let pixelWidth: Int
        let pixelHeight: Int
        if let mode = CGDisplayCopyDisplayMode(displayID), mode.pixelWidth > 0, mode.pixelHeight > 0 {
            pixelWidth = mode.pixelWidth
            pixelHeight = mode.pixelHeight
        } else {
            pixelWidth = max(1, CGDisplayPixelsWide(displayID))
            pixelHeight = max(1, CGDisplayPixelsHigh(displayID))
        }
        let scale = bounds.width > 0 ? (Double(pixelWidth) / Double(bounds.width)) : 1.0
        return DisplayGeometry(
            bounds: bounds,
            pixelWidth: pixelWidth,
            pixelHeight: pixelHeight,
            scaleFactor: scale > 0 ? scale : 1.0
        )
    }

    private func isCancelled(_ token: UInt64) -> Bool {
        lock.withLock { state.generation != token }
    }

    private func perform(
        _ action: AgentAction,
        generation token: UInt64,
        onStatus: StatusHandler?
    ) -> String {
        guard !isCancelled(token) else { return "Cancelled" }

        let (speed, dryRun, dryRunMovesCursor, observer) = lock.withLock {
            (state.actionSpeed, state.dryRunMode, state.dryRunMovesCursor, state.onWillExecute)
        }

        guard !isCancelled(token) else { return "Cancelled" }
        observer?(action, token)
        guard !isCancelled(token) else { return "Cancelled" }

        onStatus?(action.statusDescription)

        let geometry = geometryProvider()
        switch action {
        case .click(let x, let y):
            let clamped = NormalizedPoint(x: CoordinateMapper.clamp(x), y: CoordinateMapper.clamp(y))
            let point = Self.clampedEventPoint(CoordinateMapper.toDisplayPoint(clamped, in: geometry), in: geometry.bounds)
            return performClick(point: point, normalized: clamped, speed: speed, dryRun: dryRun, dryRunMovesCursor: dryRunMovesCursor, generation: token)

        case .doubleClick(let x, let y):
            let clamped = NormalizedPoint(x: CoordinateMapper.clamp(x), y: CoordinateMapper.clamp(y))
            let point = Self.clampedEventPoint(CoordinateMapper.toDisplayPoint(clamped, in: geometry), in: geometry.bounds)
            return performDoubleClick(point: point, normalized: clamped, speed: speed, dryRun: dryRun, dryRunMovesCursor: dryRunMovesCursor, generation: token)

        case .rightClick(let x, let y):
            let clamped = NormalizedPoint(x: CoordinateMapper.clamp(x), y: CoordinateMapper.clamp(y))
            let point = Self.clampedEventPoint(CoordinateMapper.toDisplayPoint(clamped, in: geometry), in: geometry.bounds)
            return performRightClick(point: point, normalized: clamped, speed: speed, dryRun: dryRun, dryRunMovesCursor: dryRunMovesCursor, generation: token)

        case .drag(let fromX, let fromY, let toX, let toY):
            let from = NormalizedPoint(x: CoordinateMapper.clamp(fromX), y: CoordinateMapper.clamp(fromY))
            let to = NormalizedPoint(x: CoordinateMapper.clamp(toX), y: CoordinateMapper.clamp(toY))
            let startPt = Self.clampedEventPoint(CoordinateMapper.toDisplayPoint(from, in: geometry), in: geometry.bounds)
            let endPt = Self.clampedEventPoint(CoordinateMapper.toDisplayPoint(to, in: geometry), in: geometry.bounds)
            return performDrag(from: startPt, to: endPt, fromNorm: from, toNorm: to, moveSpeed: speed, dryRun: dryRun, dryRunMovesCursor: dryRunMovesCursor, generation: token)

        case .scroll(let x, let y, let direction, let amount):
            let clamped = NormalizedPoint(x: CoordinateMapper.clamp(x), y: CoordinateMapper.clamp(y))
            let point = Self.clampedEventPoint(CoordinateMapper.toDisplayPoint(clamped, in: geometry), in: geometry.bounds)
            let safeAmount = Self.clampedScrollAmount(amount)
            return performScroll(point: point, direction: direction, amount: safeAmount, speed: speed, dryRun: dryRun, dryRunMovesCursor: dryRunMovesCursor, generation: token)

        case .typeText(let text):
            return performTypeText(text: text, dryRun: dryRun, generation: token)

        case .pressKey(let key, let modifiers):
            return performPressKey(key: key, modifiers: modifiers, dryRun: dryRun, generation: token)

        case .openApp(let name):
            return performOpenApp(name: name, dryRun: dryRun, generation: token)

        case .openURL(let url):
            return performOpenURL(url: url, dryRun: dryRun, generation: token)

        case .wait(let seconds):
            return performWait(seconds: seconds, generation: token)

        case .finish(let summary):
            let message = summary.isEmpty ? "Finished" : summary
            DebugLog.shared.info("Action finished: \(message)", category: "executor")
            return message
        }
    }

    private func performClick(
        point: CGPoint,
        normalized: NormalizedPoint,
        speed: Double,
        dryRun: Bool,
        dryRunMovesCursor: Bool,
        generation token: UInt64
    ) -> String {
        if dryRun {
            if dryRunMovesCursor {
                guard moveCursor(to: point, duration: speed, generation: token) else {
                    return "Cancelled"
                }
            }
            guard !isCancelled(token) else { return "Cancelled" }
            return "[Dry-Run] Clicked (\(normalized.x), \(normalized.y))"
        }

        guard let source = CGEventSource(stateID: .hidSystemState) else {
            return "Error: Could not create CGEventSource."
        }
        guard moveCursor(to: point, duration: speed, generation: token, source: source) else {
            return "Cancelled"
        }

        guard postMouseEvent(source: source, type: .leftMouseDown, point: point, button: .left, clickState: 1) else {
            return "Error: Failed to create leftMouseDown event."
        }
        let held = sleepCancellable(Self.clickHoldDelaySeconds, generation: token)
        _ = postMouseEvent(source: source, type: .leftMouseUp, point: point, button: .left, clickState: 1)
        return held ? "Clicked (\(normalized.x), \(normalized.y))" : "Cancelled"
    }

    private func performDoubleClick(
        point: CGPoint,
        normalized: NormalizedPoint,
        speed: Double,
        dryRun: Bool,
        dryRunMovesCursor: Bool,
        generation token: UInt64
    ) -> String {
        if dryRun {
            if dryRunMovesCursor {
                guard moveCursor(to: point, duration: speed, generation: token) else {
                    return "Cancelled"
                }
            }
            guard !isCancelled(token) else { return "Cancelled" }
            return "[Dry-Run] Double-clicked (\(normalized.x), \(normalized.y))"
        }

        guard let source = CGEventSource(stateID: .hidSystemState) else {
            return "Error: Could not create CGEventSource."
        }
        guard moveCursor(to: point, duration: speed, generation: token, source: source) else {
            return "Cancelled"
        }

        guard postMouseEvent(source: source, type: .leftMouseDown, point: point, button: .left, clickState: 1) else {
            return "Error: Failed to create double-click event."
        }
        let hold1 = sleepCancellable(Self.clickHoldDelaySeconds, generation: token)
        _ = postMouseEvent(source: source, type: .leftMouseUp, point: point, button: .left, clickState: 1)
        guard hold1, sleepCancellable(Self.doubleClickGapSeconds, generation: token) else {
            return "Cancelled"
        }

        guard postMouseEvent(source: source, type: .leftMouseDown, point: point, button: .left, clickState: 2) else {
            return "Error: Failed to create second click event."
        }
        let hold2 = sleepCancellable(Self.clickHoldDelaySeconds, generation: token)
        _ = postMouseEvent(source: source, type: .leftMouseUp, point: point, button: .left, clickState: 2)
        return hold2 ? "Double-clicked (\(normalized.x), \(normalized.y))" : "Cancelled"
    }

    private func performRightClick(
        point: CGPoint,
        normalized: NormalizedPoint,
        speed: Double,
        dryRun: Bool,
        dryRunMovesCursor: Bool,
        generation token: UInt64
    ) -> String {
        if dryRun {
            if dryRunMovesCursor {
                guard moveCursor(to: point, duration: speed, generation: token) else {
                    return "Cancelled"
                }
            }
            guard !isCancelled(token) else { return "Cancelled" }
            return "[Dry-Run] Right-clicked (\(normalized.x), \(normalized.y))"
        }

        guard let source = CGEventSource(stateID: .hidSystemState) else {
            return "Error: Could not create CGEventSource."
        }
        guard moveCursor(to: point, duration: speed, generation: token, source: source) else {
            return "Cancelled"
        }

        guard postMouseEvent(source: source, type: .rightMouseDown, point: point, button: .right, clickState: 1) else {
            return "Error: Failed to create rightMouseDown event."
        }
        let held = sleepCancellable(Self.clickHoldDelaySeconds, generation: token)
        _ = postMouseEvent(source: source, type: .rightMouseUp, point: point, button: .right, clickState: 1)
        return held ? "Right-clicked (\(normalized.x), \(normalized.y))" : "Cancelled"
    }

    private func performDrag(
        from startPoint: CGPoint,
        to endPoint: CGPoint,
        fromNorm: NormalizedPoint,
        toNorm: NormalizedPoint,
        moveSpeed: Double,
        dryRun: Bool,
        dryRunMovesCursor: Bool,
        generation token: UInt64
    ) -> String {
        if dryRun {
            if dryRunMovesCursor {
                guard moveCursor(to: startPoint, duration: moveSpeed, generation: token) else {
                    return "Cancelled"
                }
                guard moveCursor(to: endPoint, duration: Self.dragDurationSeconds, generation: token) else {
                    return "Cancelled"
                }
            }
            guard !isCancelled(token) else { return "Cancelled" }
            return "[Dry-Run] Dragged (\(fromNorm.x), \(fromNorm.y)) to (\(toNorm.x), \(toNorm.y))"
        }

        guard let source = CGEventSource(stateID: .hidSystemState) else {
            return "Error: Could not create CGEventSource."
        }
        guard moveCursor(to: startPoint, duration: moveSpeed, generation: token, source: source) else {
            return "Cancelled"
        }

        guard postMouseEvent(source: source, type: .leftMouseDown, point: startPoint, button: .left, clickState: 1) else {
            return "Error: Failed to create drag mouseDown event."
        }

        var currentPoint = startPoint
        var completed = sleepCancellable(Self.clickHoldDelaySeconds, generation: token)
        if completed {
            let steps = max(1, Int((Self.dragDurationSeconds * 60.0).rounded()))
            let stepDelay = Self.dragDurationSeconds / Double(steps)
            for step in 1...steps {
                if isCancelled(token) {
                    completed = false
                    break
                }
                let t = Double(step) / Double(steps)
                let eased = Self.easeInOutCubic(t)
                currentPoint = CGPoint(
                    x: startPoint.x + (endPoint.x - startPoint.x) * eased,
                    y: startPoint.y + (endPoint.y - startPoint.y) * eased
                )
                _ = postMouseEvent(source: source, type: .leftMouseDragged, point: currentPoint, button: .left, clickState: 1)
                if !sleepCancellable(stepDelay, generation: token) {
                    completed = false
                    break
                }
            }
        }

        // Always release the left mouse button even if cancelled mid-drag.
        let releasePoint = completed ? endPoint : currentPoint
        _ = postMouseEvent(source: source, type: .leftMouseUp, point: releasePoint, button: .left, clickState: 1)
        return completed
            ? "Dragged (\(fromNorm.x), \(fromNorm.y)) to (\(toNorm.x), \(toNorm.y))"
            : "Cancelled"
    }

    private func performScroll(
        point: CGPoint,
        direction: ScrollDirection,
        amount: Int,
        speed: Double,
        dryRun: Bool,
        dryRunMovesCursor: Bool,
        generation token: UInt64
    ) -> String {
        if dryRun {
            if dryRunMovesCursor {
                guard moveCursor(to: point, duration: speed, generation: token) else {
                    return "Cancelled"
                }
            }
            guard !isCancelled(token) else { return "Cancelled" }
            return "[Dry-Run] Scrolled \(direction.rawValue) by \(amount)"
        }

        guard let source = CGEventSource(stateID: .hidSystemState) else {
            return "Error: Could not create CGEventSource."
        }
        guard moveCursor(to: point, duration: speed, generation: token, source: source) else {
            return "Cancelled"
        }

        let deltaY: Int32
        let deltaX: Int32
        switch direction {
        case .up:
            deltaY = Int32(amount)
            deltaX = 0
        case .down:
            deltaY = -Int32(amount)
            deltaX = 0
        case .left:
            deltaY = 0
            deltaX = Int32(amount)
        case .right:
            deltaY = 0
            deltaX = -Int32(amount)
        }

        guard let scrollEvent = CGEvent(
            scrollWheelEvent2Source: source,
            units: .line,
            wheelCount: 2,
            wheel1: deltaY,
            wheel2: deltaX,
            wheel3: 0
        ) else {
            return "Error: Failed to create scroll wheel event."
        }
        scrollEvent.location = point
        scrollEvent.post(tap: .cghidEventTap)
        return "Scrolled \(direction.rawValue) by \(amount)"
    }

    private func performTypeText(text: String, dryRun: Bool, generation token: UInt64) -> String {
        guard !isCancelled(token) else { return "Cancelled" }
        if dryRun {
            return "[Dry-Run] Typed \(text.count) characters"
        }

        guard let source = CGEventSource(stateID: .hidSystemState) else {
            return "Error: Could not create CGEventSource."
        }

        let (snapshot, writtenChangeCount) = Self.runOnMain { () -> (PasteboardSnapshot, Int) in
            let pb = NSPasteboard.general
            let saved = Self.capturePasteboardSnapshot(from: pb)
            pb.clearContents()
            pb.setString(text, forType: .string)
            return (saved, pb.changeCount)
        }

        defer {
            Self.runOnMain {
                let pb = NSPasteboard.general
                guard pb.changeCount == writtenChangeCount else { return }
                Self.restorePasteboardSnapshot(snapshot, to: pb)
            }
        }

        guard sleepCancellable(Self.pasteSettleDelaySeconds, generation: token) else {
            return "Cancelled"
        }

        guard postKeyCombo(
            source: source,
            keyCode: Self.pasteVirtualKeyCode,
            modifiers: .command,
            generation: token
        ) else {
            return "Cancelled"
        }

        guard sleepCancellable(Self.pasteRestoreDelaySeconds, generation: token) else {
            return "Cancelled"
        }

        // Never log typed text contents.
        DebugLog.shared.debug("Typed \(text.count) characters via paste.", category: "executor")
        return "Typed \(text.count) characters"
    }

    private func performPressKey(
        key: String,
        modifiers: [String],
        dryRun: Bool,
        generation token: UInt64
    ) -> String {
        guard !isCancelled(token) else { return "Cancelled" }
        let combo: (keyCode: UInt16, modifiers: ModifierFlags)
        do {
            combo = try KeyTables.resolveCombo(key: key, modifiers: modifiers)
        } catch {
            return "Error: \(error.localizedDescription)"
        }

        let label = modifiers.isEmpty ? key : (modifiers + [key]).joined(separator: "+")
        if dryRun {
            return "[Dry-Run] Pressed \(label)"
        }

        guard let source = CGEventSource(stateID: .hidSystemState) else {
            return "Error: Could not create CGEventSource."
        }

        guard postKeyCombo(
            source: source,
            keyCode: combo.keyCode,
            modifiers: combo.modifiers,
            generation: token
        ) else {
            return "Cancelled"
        }
        return "Pressed \(label)"
    }

    private func performOpenApp(name: String, dryRun: Bool, generation token: UInt64) -> String {
        guard !isCancelled(token) else { return "Cancelled" }
        guard let appURL = Self.findApplicationURL(named: name) else {
            return "Error: Application '\(name)' was not found."
        }
        let resolvedName = appURL.deletingPathExtension().lastPathComponent
        if dryRun {
            return "[Dry-Run] Would open \(resolvedName)"
        }

        let semaphore = DispatchSemaphore(value: 0)
        final class OpenResultBox: @unchecked Sendable {
            var error: Error?
        }
        let resultBox = OpenResultBox()
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.activates = true

        NSWorkspace.shared.openApplication(at: appURL, configuration: configuration) { _, error in
            resultBox.error = error
            semaphore.signal()
        }

        // Wait up to 10s, checking cancellation periodically.
        let deadline = Date().addingTimeInterval(10.0)
        while Date() < deadline {
            if semaphore.wait(timeout: .now() + 0.05) == .success {
                if let error = resultBox.error {
                    return "Error: Failed to open '\(resolvedName)': \(error.localizedDescription)"
                }
                return "Opened \(resolvedName)"
            }
            if isCancelled(token) {
                return "Cancelled"
            }
        }
        return "Opened \(resolvedName) (still launching)"
    }

    private func performOpenURL(url: URL, dryRun: Bool, generation token: UInt64) -> String {
        guard !isCancelled(token) else { return "Cancelled" }
        guard let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              let host = url.host?.trimmingCharacters(in: .whitespacesAndNewlines),
              !host.isEmpty else {
            return "Error: Only http and https URLs with a non-empty host are allowed."
        }

        if dryRun {
            return "[Dry-Run] Would open \(host)"
        }

        let opened = Self.runOnMain {
            NSWorkspace.shared.open(url)
        }
        return opened ? "Opened \(host)" : "Error: Failed to open URL '\(url.absoluteString)'."
    }

    private func performWait(seconds: Double, generation token: UInt64) -> String {
        let clamped = Self.clampedWaitSeconds(seconds)
        guard sleepCancellable(clamped, generation: token) else {
            return "Cancelled"
        }
        let formatted = (clamped.rounded() == clamped)
            ? "\(Int(clamped))"
            : String(format: "%.2f", locale: Locale(identifier: "en_US_POSIX"), clamped)
        return "Waited \(formatted)s"
    }

    @discardableResult
    private func moveCursor(
        to target: CGPoint,
        duration: TimeInterval,
        generation token: UInt64,
        source existingSource: CGEventSource? = nil
    ) -> Bool {
        guard !isCancelled(token) else { return false }
        guard let source = existingSource ?? CGEventSource(stateID: .hidSystemState) else {
            return true
        }

        let start = CGEvent(source: nil)?.location ?? target
        let safeDuration = max(0.0, duration)
        if safeDuration <= 0.005 {
            _ = postMouseEvent(source: source, type: .mouseMoved, point: target, button: .left, clickState: 0)
            return !isCancelled(token)
        }

        let steps = max(1, Int((safeDuration * 60.0).rounded()))
        let stepDelay = safeDuration / Double(steps)
        for step in 1...steps {
            guard !isCancelled(token) else { return false }
            let t = Double(step) / Double(steps)
            let eased = Self.easeInOutCubic(t)
            let current = CGPoint(
                x: start.x + (target.x - start.x) * eased,
                y: start.y + (target.y - start.y) * eased
            )
            _ = postMouseEvent(source: source, type: .mouseMoved, point: current, button: .left, clickState: 0)
            if !sleepCancellable(stepDelay, generation: token) {
                return false
            }
        }
        return !isCancelled(token)
    }

    @discardableResult
    private func postMouseEvent(
        source: CGEventSource,
        type: CGEventType,
        point: CGPoint,
        button: CGMouseButton,
        clickState: Int64
    ) -> Bool {
        guard let event = CGEvent(
            mouseEventSource: source,
            mouseType: type,
            mouseCursorPosition: point,
            mouseButton: button
        ) else {
            return false
        }
        if clickState > 0 {
            event.setIntegerValueField(.mouseEventClickState, value: clickState)
        }
        event.post(tap: .cghidEventTap)
        return true
    }

    @discardableResult
    private func postKeyCombo(
        source: CGEventSource,
        keyCode: CGKeyCode,
        modifiers: ModifierFlags,
        generation token: UInt64
    ) -> Bool {
        guard !isCancelled(token) else { return false }

        var activeFlags: CGEventFlags = []
        var pressedModifiers: [(cgFlag: CGEventFlags, keyCode: CGKeyCode)] = []

        defer {
            // Release all pressed modifier keys in reverse order so none stay stuck.
            for entry in pressedModifiers.reversed() {
                activeFlags.remove(entry.cgFlag)
                if let event = CGEvent(keyboardEventSource: source, virtualKey: entry.keyCode, keyDown: false) {
                    event.type = .flagsChanged
                    event.flags = activeFlags
                    event.post(tap: .cghidEventTap)
                }
            }
        }

        for entry in Self.modifierKeyCodes where modifiers.contains(entry.flag) {
            guard !isCancelled(token) else { return false }
            activeFlags.insert(entry.cgFlag)
            if let event = CGEvent(keyboardEventSource: source, virtualKey: entry.keyCode, keyDown: true) {
                event.type = .flagsChanged
                event.flags = activeFlags
                event.post(tap: .cghidEventTap)
                pressedModifiers.append((cgFlag: entry.cgFlag, keyCode: entry.keyCode))
            }
        }

        guard !isCancelled(token) else { return false }

        let fullFlags = modifiers.cgEventFlags
        guard let keyDown = CGEvent(keyboardEventSource: source, virtualKey: keyCode, keyDown: true) else {
            return false
        }
        keyDown.flags = fullFlags
        keyDown.post(tap: .cghidEventTap)

        let held = sleepCancellable(Self.keyHoldDelaySeconds, generation: token)

        if let keyUp = CGEvent(keyboardEventSource: source, virtualKey: keyCode, keyDown: false) {
            keyUp.flags = fullFlags
            keyUp.post(tap: .cghidEventTap)
        }

        return held
    }

    private func sleepCancellable(_ duration: TimeInterval, generation token: UInt64) -> Bool {
        guard duration > 0 else { return !isCancelled(token) }
        let end = DispatchTime.now().uptimeNanoseconds + UInt64(duration * 1_000_000_000.0)
        let maxIncrementNs = UInt64(Self.waitPollIncrementSeconds * 1_000_000_000.0)

        while true {
            if isCancelled(token) { return false }
            let now = DispatchTime.now().uptimeNanoseconds
            if now >= end { return true }
            let remaining = end - now
            let sliceNs = min(remaining, maxIncrementNs)
            Thread.sleep(forTimeInterval: Double(sliceNs) / 1_000_000_000.0)
        }
    }

    private static func easeInOutCubic(_ t: Double) -> Double {
        let clamped = min(max(t, 0.0), 1.0)
        if clamped < 0.5 {
            return 4.0 * clamped * clamped * clamped
        }
        let inverse = -2.0 * clamped + 2.0
        return 1.0 - (inverse * inverse * inverse) / 2.0
    }

    private static func clampActionSpeed(_ value: Double) -> Double {
        guard value.isFinite else { return 0.15 }
        return min(max(value, AppConfig.actionSpeedRange.lowerBound), AppConfig.actionSpeedRange.upperBound)
    }

    private static func capturePasteboardSnapshot(from pasteboard: NSPasteboard) -> PasteboardSnapshot {
        guard let existingItems = pasteboard.pasteboardItems, !existingItems.isEmpty else {
            return PasteboardSnapshot(items: [])
        }
        var captured: [[(NSPasteboard.PasteboardType, Data)]] = []
        captured.reserveCapacity(existingItems.count)
        for item in existingItems {
            var pairs: [(NSPasteboard.PasteboardType, Data)] = []
            for type in item.types {
                if let data = item.data(forType: type) {
                    pairs.append((type, data))
                }
            }
            if !pairs.isEmpty {
                captured.append(pairs)
            }
        }
        return PasteboardSnapshot(items: captured)
    }

    private static func restorePasteboardSnapshot(_ snapshot: PasteboardSnapshot, to pasteboard: NSPasteboard) {
        pasteboard.clearContents()
        guard !snapshot.items.isEmpty else { return }
        var restoredItems: [NSPasteboardItem] = []
        restoredItems.reserveCapacity(snapshot.items.count)
        for pairs in snapshot.items {
            let item = NSPasteboardItem()
            for (type, data) in pairs {
                item.setData(data, forType: type)
            }
            restoredItems.append(item)
        }
        _ = pasteboard.writeObjects(restoredItems)
    }

    private static func runOnMain<T>(_ work: () -> T) -> T {
        if Thread.isMainThread {
            return work()
        }
        return DispatchQueue.main.sync(execute: work)
    }
}
