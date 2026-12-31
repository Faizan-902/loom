import AppKit
import Foundation

/// Owns the macOS status bar item and keeps its menu synchronized with session state and hotkey.
@MainActor
final class MenuBar: NSObject, NSMenuDelegate {
    private let statusItem: NSStatusItem
    private let menu = NSMenu()

    private let statusHeaderItem = NSMenuItem(title: "Status: Idle", action: nil, keyEquivalent: "")
    private let toggleSessionItem = NSMenuItem(title: "Start Session", action: #selector(handleToggleSession), keyEquivalent: "")
    private let onboardingItem = NSMenuItem(title: "Permissions & Onboarding…", action: #selector(handleOpenOnboarding), keyEquivalent: "")
    private let settingsItem = NSMenuItem(title: "Settings…", action: #selector(handleOpenSettings), keyEquivalent: ",")
    private let dryRunItem = NSMenuItem(title: "Run Dry-Run Self Check", action: #selector(handleRunDryRun), keyEquivalent: "")
    private let quitItem = NSMenuItem(title: "Quit Skydive", action: #selector(handleQuit), keyEquivalent: "q")

    private var isActive = false
    private var statusText = "Idle"
    private var hotkeyDisplay = HotkeyShortcut.defaultShortcut.displayString

    var onToggleSession: (@MainActor () -> Void)?
    var onOpenOnboarding: (@MainActor () -> Void)?
    var onOpenSettings: (@MainActor () -> Void)?
    var onRunDryRun: (@MainActor () -> Void)?
    var onQuit: (@MainActor () -> Void)?
    var onWillOpen: (@MainActor () -> Void)?

    override init() {
        self.statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        super.init()

        configureStatusButton()
        configureMenu()
        applyMenuState()
    }

    func update(statusText: String, isActive: Bool, hotkeyDisplay: String) {
        self.statusText = statusText
        self.isActive = isActive
        self.hotkeyDisplay = hotkeyDisplay
        applyMenuState()
    }

    func menuWillOpen(_ menu: NSMenu) {
        onWillOpen?()
        applyMenuState()
    }

    private func configureStatusButton() {
        guard let button = statusItem.button else { return }
        let symbol = NSImage(systemSymbolName: "figure.skydiving", accessibilityDescription: "Skydive")
            ?? NSImage(systemSymbolName: "waveform.circle.fill", accessibilityDescription: "Skydive")
        symbol?.isTemplate = true
        button.image = symbol
        button.toolTip = "Skydive"
    }

    private func configureMenu() {
        menu.delegate = self
        menu.autoenablesItems = false

        statusHeaderItem.isEnabled = false
        toggleSessionItem.target = self
        onboardingItem.target = self
        settingsItem.target = self
        settingsItem.keyEquivalentModifierMask = [.command]
        dryRunItem.target = self
        quitItem.target = self
        quitItem.keyEquivalentModifierMask = [.command]

        menu.addItem(statusHeaderItem)
        menu.addItem(.separator())
        menu.addItem(toggleSessionItem)
        menu.addItem(onboardingItem)
        menu.addItem(settingsItem)
        menu.addItem(dryRunItem)
        menu.addItem(.separator())
        menu.addItem(quitItem)

        statusItem.menu = menu
    }

    private func applyMenuState() {
        let trimmedStatus = statusText.trimmingCharacters(in: .whitespacesAndNewlines)
        let displayStatus = trimmedStatus.isEmpty ? (isActive ? "Active" : "Idle") : trimmedStatus
        statusHeaderItem.title = "Skydive — \(displayStatus)"

        let actionTitle = isActive ? "Stop Session" : "Start Session"
        let hint = hotkeyDisplay.trimmingCharacters(in: .whitespacesAndNewlines)
        toggleSessionItem.title = hint.isEmpty ? actionTitle : "\(actionTitle) (\(hint))"
        toggleSessionItem.isEnabled = true

        dryRunItem.isEnabled = !isActive

        if let button = statusItem.button {
            button.toolTip = "Skydive — \(displayStatus)"
            button.appearsDisabled = false
        }
    }

    @objc private func handleToggleSession() {
        onToggleSession?()
    }

    @objc private func handleOpenOnboarding() {
        onOpenOnboarding?()
    }

    @objc private func handleOpenSettings() {
        onOpenSettings?()
    }

    @objc private func handleRunDryRun() {
        onRunDryRun?()
    }

    @objc private func handleQuit() {
        onQuit?()
    }
}
