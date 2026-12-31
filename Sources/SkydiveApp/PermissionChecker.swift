import AppKit
import ApplicationServices
import AVFoundation
import CoreGraphics
import Foundation

/// Required macOS privacy permissions for Skydive.
enum SkydivePermission: String, CaseIterable, Sendable {
    case screenRecording
    case accessibility
    case microphone

    var displayName: String {
        switch self {
        case .screenRecording: return "Screen Recording"
        case .accessibility: return "Accessibility"
        case .microphone: return "Microphone"
        }
    }

    var settingsURLString: String {
        switch self {
        case .screenRecording:
            return "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture"
        case .accessibility:
            return "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility"
        case .microphone:
            return "x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone"
        }
    }

    var settingsURL: URL {
        URL(string: settingsURLString)!
    }
}

/// Snapshot of Skydive's three required macOS permissions.
struct PermissionStatus: Sendable, Equatable {
    let screenRecording: Bool
    let accessibility: Bool
    let microphone: Bool

    var allGranted: Bool {
        screenRecording && accessibility && microphone
    }

    var missingPermissions: [SkydivePermission] {
        SkydivePermission.allCases.filter { !isGranted($0) }
    }

    func isGranted(_ permission: SkydivePermission) -> Bool {
        switch permission {
        case .screenRecording: return screenRecording
        case .accessibility: return accessibility
        case .microphone: return microphone
        }
    }
}

/// Checks, requests, and links to System Settings for Screen Recording, Accessibility, and Microphone.
struct PermissionChecker: Sendable {
    static let screenRecordingSettingsURL = SkydivePermission.screenRecording.settingsURL
    static let accessibilitySettingsURL = SkydivePermission.accessibility.settingsURL
    static let microphoneSettingsURL = SkydivePermission.microphone.settingsURL

    // Matches `kAXTrustedCheckOptionPrompt` without touching the non-Sendable C global in Swift 6 strict mode.
    private static let axTrustedCheckOptionPromptKey = "AXTrustedCheckOptionPrompt"

    func checkAll() -> PermissionStatus {
        PermissionStatus(
            screenRecording: hasScreenRecording(),
            accessibility: hasAccessibility(),
            microphone: hasMicrophone()
        )
    }

    func hasScreenRecording() -> Bool {
        CGPreflightScreenCaptureAccess()
    }

    @discardableResult
    func requestScreenRecording() -> Bool {
        CGRequestScreenCaptureAccess()
    }

    func hasAccessibility() -> Bool {
        AXIsProcessTrusted()
    }

    @discardableResult
    func requestAccessibilityPrompt() -> Bool {
        let options = [Self.axTrustedCheckOptionPromptKey: true] as CFDictionary
        return AXIsProcessTrustedWithOptions(options)
    }

    func microphoneAuthorizationStatus() -> AVAuthorizationStatus {
        AVCaptureDevice.authorizationStatus(for: .audio)
    }

    func hasMicrophone() -> Bool {
        microphoneAuthorizationStatus() == .authorized
    }

    func requestMicrophone() async -> Bool {
        await AVCaptureDevice.requestAccess(for: .audio)
    }

    @MainActor
    func openSettings(for permission: SkydivePermission) {
        NSWorkspace.shared.open(permission.settingsURL)
    }

    /// Launches a fresh instance of the app and terminates the current process.
    @MainActor
    func relaunchApp() {
        let bundleURL = Bundle.main.bundleURL
        if bundleURL.pathExtension == "app" {
            let config = NSWorkspace.OpenConfiguration()
            config.createsNewApplicationInstance = true
            NSWorkspace.shared.openApplication(at: bundleURL, configuration: config) { _, error in
                if let error {
                    DebugLog.shared.error("Failed to relaunch app bundle: \(error.localizedDescription)", category: "permissions")
                    return
                }
                Task { @MainActor in
                    NSApplication.shared.terminate(nil)
                }
            }
            return
        }

        guard let executableURL = Bundle.main.executableURL
                ?? ProcessInfo.processInfo.arguments.first.map(URL.init(fileURLWithPath:)) else {
            DebugLog.shared.error("Failed to relaunch: missing executable path.", category: "permissions")
            return
        }

        let process = Process()
        process.executableURL = executableURL
        process.arguments = Array(ProcessInfo.processInfo.arguments.dropFirst())
        do {
            try process.run()
            NSApplication.shared.terminate(nil)
        } catch {
            DebugLog.shared.error("Failed to relaunch executable: \(error.localizedDescription)", category: "permissions")
        }
    }
}
