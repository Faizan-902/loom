import CoreGraphics
import Foundation

/// Global listen-only `CGEvent` tap that triggers when Escape is pressed twice within 500 ms.
///
/// Active only during a live session (`start()` / `stop()`).
@MainActor
final class KillSwitch {
    static let escapeKeyCode: Int64 = 53
    static let defaultDoublePressWindowNs: UInt64 = 500_000_000 // 500 ms

    private let doublePressWindowNs: UInt64
    nonisolated(unsafe) private var eventTap: CFMachPort?
    nonisolated(unsafe) private var runLoopSource: CFRunLoopSource?
    nonisolated(unsafe) private var runLoop: CFRunLoop?

    private var lastEscapeTimestampNs: UInt64?
    private(set) var isRunning = false
    var onTrigger: (@MainActor () -> Void)?

    init(
        doublePressWindowNs: UInt64 = defaultDoublePressWindowNs,
        onTrigger: (@MainActor () -> Void)? = nil
    ) {
        self.doublePressWindowNs = doublePressWindowNs
        self.onTrigger = onTrigger
    }

    deinit {
        if let runLoopSource, let runLoop {
            CFRunLoopRemoveSource(runLoop, runLoopSource, .commonModes)
        }
        if let eventTap {
            CGEvent.tapEnable(tap: eventTap, enable: false)
            CFMachPortInvalidate(eventTap)
        }
    }

    /// Starts listening for double-Escape. Returns `true` if the event tap is active.
    @discardableResult
    func start() -> Bool {
        if isRunning, eventTap != nil {
            return true
        }
        stop()

        let mask = CGEventMask(1) << CGEventType.keyDown.rawValue
        let userInfo = Unmanaged.passUnretained(self).toOpaque()

        guard let tap = CGEvent.tapCreate(
            tap: .cgSessionEventTap,
            place: .headInsertEventTap,
            options: .listenOnly,
            eventsOfInterest: mask,
            callback: Self.eventTapCallback,
            userInfo: userInfo
        ) else {
            DebugLog.shared.warning("Failed to create KillSwitch CGEvent tap (check Accessibility permission).", category: "killswitch")
            return false
        }

        guard let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0) else {
            CFMachPortInvalidate(tap)
            DebugLog.shared.error("Failed to create CFRunLoopSource for KillSwitch event tap.", category: "killswitch")
            return false
        }

        let mainLoop = CFRunLoopGetMain()
        CFRunLoopAddSource(mainLoop, source, .commonModes)
        CGEvent.tapEnable(tap: tap, enable: true)

        eventTap = tap
        runLoopSource = source
        runLoop = mainLoop
        lastEscapeTimestampNs = nil
        isRunning = true
        DebugLog.shared.info("KillSwitch event tap started.", category: "killswitch")
        return true
    }

    /// Stops listening, removes the run loop source, and invalidates the Mach port.
    func stop() {
        let wasRunning = isRunning || eventTap != nil || runLoopSource != nil
        isRunning = false
        lastEscapeTimestampNs = nil

        if let runLoopSource, let runLoop {
            CFRunLoopRemoveSource(runLoop, runLoopSource, .commonModes)
        }
        if let eventTap {
            CGEvent.tapEnable(tap: eventTap, enable: false)
            CFMachPortInvalidate(eventTap)
        }

        runLoopSource = nil
        eventTap = nil
        runLoop = nil

        if wasRunning {
            DebugLog.shared.info("KillSwitch event tap stopped.", category: "killswitch")
        }
    }

    private func handleTapDisabled(byTimeout: Bool) {
        guard isRunning, let eventTap else { return }
        let reason = byTimeout ? "timeout" : "user input"
        DebugLog.shared.warning("KillSwitch tap disabled by \(reason); re-enabling.", category: "killswitch")
        CGEvent.tapEnable(tap: eventTap, enable: true)
    }

    private func handleKeyDown(keyCode: Int64, isAutorepeat: Bool) {
        guard isRunning, keyCode == Self.escapeKeyCode, !isAutorepeat else { return }

        let nowNs = DispatchTime.now().uptimeNanoseconds
        if let previousNs = lastEscapeTimestampNs,
           nowNs >= previousNs,
           (nowNs - previousNs) <= doublePressWindowNs {
            lastEscapeTimestampNs = nil
            DebugLog.shared.info("KillSwitch triggered by double Escape.", category: "killswitch")
            onTrigger?()
        } else {
            lastEscapeTimestampNs = nowNs
        }
    }

    private static let eventTapCallback: CGEventTapCallBack = { _, type, event, userInfo in
        if let userInfo {
            let killSwitch = Unmanaged<KillSwitch>.fromOpaque(userInfo).takeUnretainedValue()
            if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
                let byTimeout = (type == .tapDisabledByTimeout)
                if Thread.isMainThread {
                    MainActor.assumeIsolated {
                        killSwitch.handleTapDisabled(byTimeout: byTimeout)
                    }
                } else {
                    Task { @MainActor in
                        killSwitch.handleTapDisabled(byTimeout: byTimeout)
                    }
                }
            } else if type == .keyDown {
                let keyCode = event.getIntegerValueField(.keyboardEventKeycode)
                let isAutorepeat = event.getIntegerValueField(.keyboardEventAutorepeat) != 0
                if keyCode == KillSwitch.escapeKeyCode && !isAutorepeat {
                    if Thread.isMainThread {
                        MainActor.assumeIsolated {
                            killSwitch.handleKeyDown(keyCode: keyCode, isAutorepeat: isAutorepeat)
                        }
                    } else {
                        Task { @MainActor in
                            killSwitch.handleKeyDown(keyCode: keyCode, isAutorepeat: isAutorepeat)
                        }
                    }
                }
            }
        }
        return Unmanaged.passUnretained(event)
    }
}
