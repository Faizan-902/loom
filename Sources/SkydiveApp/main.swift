import AppKit
import Foundation

if CommandLine.arguments.contains("--dry-run") {
    Task {
        let passed = await DryRunScript.runCLISelfCheck()
        DebugLog.shared.flush()
        exit(passed ? 0 : 1)
    }
    dispatchMain()
} else {
    MainActor.assumeIsolated {
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        let delegate = AppDelegate()
        app.delegate = delegate
        withExtendedLifetime(delegate) {
            app.run()
        }
    }
}
