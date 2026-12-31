import AppKit
import Combine
import SwiftUI

/// Coordinates application lifecycle, global hotkey, menu bar, floating overlay, onboarding, and settings.
@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate {
    private var config: AppConfig
    private let keychainStore: KeychainStore
    private let permissionChecker: PermissionChecker
    private let hotkey: Hotkey
    private let sessionController: SessionController
    private let menuBar: MenuBar
    private let overlayController: OverlayPanelController

    private var onboardingWindow: NSWindow?
    private var onboardingModel: PermissionOnboardingModel?
    private var settingsWindow: NSWindow?
    private var settingsModel: SettingsViewModel?
    private var hotkeyErrorMessage: String?
    private var cancellables: Set<AnyCancellable> = []

    override init() {
        let loadedConfig = AppConfig.load()
        let keychain = KeychainStore()
        let permissions = PermissionChecker()
        let session = SessionController(
            config: loadedConfig,
            keychainStore: keychain,
            permissionChecker: permissions
        )

        self.config = loadedConfig
        self.keychainStore = keychain
        self.permissionChecker = permissions
        self.hotkey = Hotkey()
        self.sessionController = session
        self.menuBar = MenuBar()

        var openSettingsAction: (@MainActor () -> Void)?
        self.overlayController = OverlayPanelController(
            controller: session,
            onOpenSettings: {
                openSettingsAction?()
            }
        )

        super.init()

        openSettingsAction = { [weak self] in
            self?.showSettings()
        }
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        setupMainMenu()
        configureExcludedWindows()
        wireCallbacks()
        registerConfiguredHotkey()
        bindSessionState()
        syncUI()

        DebugLog.shared.info("Skydive launched (model=\(config.modelID)).", category: "app")

        let permissions = permissionChecker.checkAll()
        let hasAPIKey = keychainStore.load() != nil
        if !permissions.allGranted || !hasAPIKey {
            showOnboarding()
        }
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        false
    }

    func applicationWillTerminate(_ notification: Notification) {
        hotkey.unregister()
        sessionController.stopSession(reason: "Application terminating")
        DebugLog.shared.info("Skydive terminating.", category: "app")
        DebugLog.shared.flush()
    }

    func windowDidBecomeKey(_ notification: Notification) {
        guard let window = notification.object as? NSWindow, window === onboardingWindow else {
            return
        }
        onboardingModel?.refreshAll()
    }

    // MARK: - Wiring

    private func configureExcludedWindows() {
        let windowNumber = overlayController.windowNumber
        guard windowNumber > 0 else { return }
        sessionController.screenCapture.setExcludedWindowNumbers([windowNumber])
    }

    private func wireCallbacks() {
        hotkey.onPress = { [weak self] in
            self?.sessionController.toggleSession()
        }

        sessionController.onRequestOnboarding = { [weak self] in
            self?.showOnboarding()
        }

        sessionController.onRequestSettings = { [weak self] in
            self?.showSettings()
        }

        menuBar.onToggleSession = { [weak self] in
            self?.sessionController.toggleSession()
        }

        menuBar.onOpenOnboarding = { [weak self] in
            self?.showOnboarding()
        }

        menuBar.onOpenSettings = { [weak self] in
            self?.showSettings()
        }

        menuBar.onRunDryRun = { [weak self] in
            self?.sessionController.runDryRunSelfCheck()
        }

        menuBar.onQuit = {
            NSApplication.shared.terminate(nil)
        }

        menuBar.onWillOpen = { [weak self] in
            self?.syncMenuBar()
        }
    }

    private func bindSessionState() {
        sessionController.objectWillChange
            .sink { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.syncUI()
                }
            }
            .store(in: &cancellables)
    }

    private func syncUI() {
        syncMenuBar()

        if sessionController.isOverlayVisible {
            configureExcludedWindows()
            if !overlayController.isVisible {
                overlayController.show()
            } else {
                overlayController.refreshLayout()
            }
        } else if overlayController.isVisible {
            overlayController.hide()
        }
    }

    private func syncMenuBar() {
        let shortcut = hotkey.currentShortcut
            ?? HotkeyShortcut(keyCode: config.hotkeyKeyCode, modifiers: config.hotkeyModifiers)
        menuBar.update(
            statusText: sessionController.statusText,
            isActive: sessionController.isActive,
            hotkeyDisplay: shortcut.displayString
        )
    }

    private func registerConfiguredHotkey() {
        let shortcut = HotkeyShortcut(keyCode: config.hotkeyKeyCode, modifiers: config.hotkeyModifiers)
        do {
            try hotkey.register(shortcut)
            hotkeyErrorMessage = nil
        } catch {
            let msg = "Could not register \(shortcut.displayString): \(error.localizedDescription)"
            DebugLog.shared.warning(msg, category: "hotkey")
            hotkeyErrorMessage = msg
        }
    }

    @discardableResult
    private func applyUpdatedConfig(_ newConfig: AppConfig) -> String? {
        let previousShortcut = HotkeyShortcut(keyCode: config.hotkeyKeyCode, modifiers: config.hotkeyModifiers)
        let nextShortcut = HotkeyShortcut(keyCode: newConfig.hotkeyKeyCode, modifiers: newConfig.hotkeyModifiers)

        config = newConfig
        sessionController.updateConfig(newConfig)

        if previousShortcut != nextShortcut {
            registerConfiguredHotkey()
        }
        syncMenuBar()
        return hotkeyErrorMessage
    }

    // MARK: - Windows

    private func showOnboarding() {
        if let existing = onboardingWindow {
            onboardingModel?.refreshAll()
            NSApplication.shared.activate(ignoringOtherApps: true)
            existing.makeKeyAndOrderFront(nil)
            return
        }

        let model = PermissionOnboardingModel(
            permissionChecker: permissionChecker,
            keychainStore: keychainStore,
            currentModelID: { [weak self] in
                self?.config.modelID ?? AppConfig.defaultModelID
            }
        )
        onboardingModel = model

        let view = PermissionOnboardingView(
            model: model,
            onDone: { [weak self] in
                self?.onboardingWindow?.close()
            },
            onStartSession: { [weak self] in
                self?.onboardingWindow?.close()
                self?.sessionController.startSession()
            }
        )

        let window = NSWindow(contentViewController: NSHostingController(rootView: view))
        window.title = "Skydive Setup"
        window.styleMask = [.titled, .closable, .miniaturizable]
        window.isReleasedWhenClosed = false
        window.delegate = self
        window.center()
        onboardingWindow = window

        NSApplication.shared.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
    }

    private func showSettings() {
        if let existing = settingsWindow {
            settingsModel?.syncFromExternal(config: config, hotkeyErrorMessage: hotkeyErrorMessage)
            NSApplication.shared.activate(ignoringOtherApps: true)
            existing.makeKeyAndOrderFront(nil)
            return
        }

        let model = SettingsViewModel(
            config: config,
            keychainStore: keychainStore,
            hotkeyErrorMessage: hotkeyErrorMessage,
            onConfigChanged: { [weak self] updated in
                self?.applyUpdatedConfig(updated)
            }
        )
        settingsModel = model

        let view = SettingsView(
            model: model,
            sessionController: sessionController,
            onOpenPermissions: { [weak self] in
                self?.showOnboarding()
            },
            onRunDryRun: { [weak self] in
                self?.sessionController.runDryRunSelfCheck()
            }
        )

        let window = NSWindow(contentViewController: NSHostingController(rootView: view))
        window.title = "Skydive Settings"
        window.styleMask = [.titled, .closable, .miniaturizable]
        window.isReleasedWhenClosed = false
        window.center()
        settingsWindow = window

        NSApplication.shared.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
    }

    // MARK: - Main Menu (enables standard editing shortcuts like Cmd+V in text fields)

    private func setupMainMenu() {
        let mainMenu = NSMenu()

        let appMenuItem = NSMenuItem()
        let appMenu = NSMenu()
        appMenu.addItem(
            withTitle: "Settings…",
            action: #selector(handleMenuSettings),
            keyEquivalent: ","
        ).target = self
        appMenu.addItem(.separator())
        appMenu.addItem(
            withTitle: "Quit Skydive",
            action: #selector(NSApplication.terminate(_:)),
            keyEquivalent: "q"
        )
        appMenuItem.submenu = appMenu
        mainMenu.addItem(appMenuItem)

        let editMenuItem = NSMenuItem()
        let editMenu = NSMenu(title: "Edit")
        editMenu.addItem(withTitle: "Undo", action: Selector(("undo:")), keyEquivalent: "z")
        editMenu.addItem(withTitle: "Redo", action: Selector(("redo:")), keyEquivalent: "Z")
        editMenu.addItem(.separator())
        editMenu.addItem(withTitle: "Cut", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        editMenu.addItem(withTitle: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        editMenu.addItem(withTitle: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        editMenu.addItem(withTitle: "Select All", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        editMenuItem.submenu = editMenu
        mainMenu.addItem(editMenuItem)

        NSApplication.shared.mainMenu = mainMenu
    }

    @objc private func handleMenuSettings() {
        showSettings()
    }
}
