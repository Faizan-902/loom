import AppKit
import SwiftUI

/// Observable state backing `PermissionOnboardingView` (avoids SwiftUI `@State` macro dependency).
@MainActor
final class PermissionOnboardingModel: ObservableObject {
    struct KeyFeedback: Equatable {
        let isSuccess: Bool
        let message: String
    }

    let permissionChecker: PermissionChecker
    let keychainStore: KeychainStore
    private let currentModelID: () -> String

    @Published var status = PermissionStatus(screenRecording: false, accessibility: false, microphone: false)
    @Published var keySource: KeySource = .missing
    @Published var apiKeyInput: String = ""
    @Published var keyFeedback: KeyFeedback?
    @Published var isTestingKey = false

    init(
        permissionChecker: PermissionChecker,
        keychainStore: KeychainStore,
        currentModelID: @escaping () -> String
    ) {
        self.permissionChecker = permissionChecker
        self.keychainStore = keychainStore
        self.currentModelID = currentModelID
        refreshAll()
    }

    var isReadyToStart: Bool {
        status.allGranted && keySource != .missing
    }

    var candidateKeyForTesting: String? {
        let trimmed = apiKeyInput.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty {
            return trimmed
        }
        return keychainStore.load()
    }

    func refreshAll() {
        status = permissionChecker.checkAll()
        keySource = keychainStore.loadSource()
    }

    func request(_ permission: SkydivePermission) {
        switch permission {
        case .screenRecording:
            _ = permissionChecker.requestScreenRecording()
            refreshAll()
        case .accessibility:
            _ = permissionChecker.requestAccessibilityPrompt()
            refreshAll()
        case .microphone:
            Task { @MainActor [weak self] in
                guard let self else { return }
                _ = await self.permissionChecker.requestMicrophone()
                self.refreshAll()
            }
        }
    }

    func openSettings(for permission: SkydivePermission) {
        permissionChecker.openSettings(for: permission)
    }

    func relaunchApp() {
        permissionChecker.relaunchApp()
    }

    func saveKey() {
        do {
            try keychainStore.save(apiKey: apiKeyInput)
            apiKeyInput = ""
            keySource = keychainStore.loadSource()
            keyFeedback = KeyFeedback(isSuccess: true, message: "Saved API key to Keychain.")
        } catch {
            keyFeedback = KeyFeedback(isSuccess: false, message: DebugLog.redact(error.localizedDescription))
        }
    }

    func testKey() {
        guard let key = candidateKeyForTesting else {
            keyFeedback = KeyFeedback(isSuccess: false, message: "Enter or save a Gemini API key first.")
            return
        }
        let modelID = currentModelID()
        isTestingKey = true
        keyFeedback = nil

        Task { @MainActor [weak self] in
            let result = await GeminiLiveSession.testAPIKey(key, modelID: modelID)
            guard let self else { return }
            self.isTestingKey = false
            switch result {
            case .success(let message):
                self.keyFeedback = KeyFeedback(isSuccess: true, message: message)
            case .failure(let error):
                self.keyFeedback = KeyFeedback(isSuccess: false, message: DebugLog.redact(error.localizedDescription))
            }
        }
    }
}

/// First-run and re-check checklist for macOS permissions, Gemini API key setup, and privacy notice.
struct PermissionOnboardingView: View {
    @ObservedObject var model: PermissionOnboardingModel
    let onDone: @MainActor () -> Void
    let onStartSession: @MainActor () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            header

            permissionsSection

            apiKeySection

            privacyNoticeCard

            footerButtons
        }
        .padding(20)
        .frame(width: 520)
        .fixedSize(horizontal: false, vertical: true)
        .onAppear {
            model.refreshAll()
        }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didBecomeKeyNotification)) { _ in
            model.refreshAll()
        }
    }

    private var header: some View {
        HStack(spacing: 12) {
            ZStack {
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .fill(Color.accentColor.opacity(0.14))
                    .frame(width: 44, height: 44)
                Image(systemName: "figure.skydiving")
                    .font(.system(size: 20, weight: .semibold))
                    .foregroundStyle(Color.accentColor)
            }

            VStack(alignment: .leading, spacing: 3) {
                Text("Welcome to Skydive")
                    .font(.title3.weight(.semibold))
                Text("Grant macOS permissions and connect a Gemini API key to get started.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
        }
    }

    private var permissionsSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("Required Permissions")
                    .font(.headline)
                Spacer()
                Button("Re-check") {
                    model.refreshAll()
                }
                .controlSize(.small)
                Button("Relaunch App") {
                    model.relaunchApp()
                }
                .controlSize(.small)
            }

            VStack(spacing: 8) {
                permissionRow(
                    .screenRecording,
                    detail: "Streams screen frames during active sessions.",
                    granted: model.status.screenRecording
                )

                permissionRow(
                    .accessibility,
                    detail: "Runs actions and enables the double-Escape kill switch.",
                    granted: model.status.accessibility
                )

                permissionRow(
                    .microphone,
                    detail: "Captures voice instructions during active sessions.",
                    granted: model.status.microphone
                )
            }

            Text("After enabling Screen Recording in System Settings, click Relaunch App.")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .padding(14)
        .background(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(Color.primary.opacity(0.04))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.08), lineWidth: 1)
        )
    }

    private func permissionRow(
        _ permission: SkydivePermission,
        detail: String,
        granted: Bool
    ) -> some View {
        HStack(spacing: 10) {
            Image(systemName: granted ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                .font(.system(size: 16))
                .foregroundStyle(granted ? Color.green : Color.orange)
                .frame(width: 22)

            VStack(alignment: .leading, spacing: 2) {
                Text(permission.displayName)
                    .font(.subheadline.weight(.medium))
                Text(detail)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Spacer(minLength: 8)

            if !granted {
                Button("Request") {
                    model.request(permission)
                }
                .controlSize(.small)
            }

            Button("Open Settings") {
                model.openSettings(for: permission)
            }
            .controlSize(.small)
        }
        .padding(.vertical, 4)
    }

    private var apiKeySection: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("Gemini API Key")
                    .font(.headline)
                Spacer()
                keySourceBadge
            }

            HStack(spacing: 8) {
                SecureField("Gemini API key", text: $model.apiKeyInput)
                    .textFieldStyle(.roundedBorder)

                Button("Save") {
                    model.saveKey()
                }
                .controlSize(.regular)
                .disabled(model.apiKeyInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)

                Button {
                    model.testKey()
                } label: {
                    HStack(spacing: 5) {
                        if model.isTestingKey {
                            ProgressView()
                                .controlSize(.small)
                        }
                        Text("Test key")
                    }
                }
                .controlSize(.regular)
                .disabled(model.isTestingKey || model.candidateKeyForTesting == nil)
            }

            if let feedback = model.keyFeedback {
                HStack(spacing: 6) {
                    Image(systemName: feedback.isSuccess ? "checkmark.circle.fill" : "xmark.circle.fill")
                        .foregroundStyle(feedback.isSuccess ? Color.green : Color.red)
                    Text(feedback.message)
                        .font(.caption)
                        .foregroundStyle(feedback.isSuccess ? Color.primary : Color.red)
                        .textSelection(.enabled)
                }
            }
        }
        .padding(14)
        .background(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(Color.primary.opacity(0.04))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.08), lineWidth: 1)
        )
    }

    private var keySourceBadge: some View {
        let label: String
        let color: Color
        switch model.keySource {
        case .keychain:
            label = "Keychain"
            color = .green
        case .environment:
            label = "GEMINI_API_KEY env"
            color = .blue
        case .missing:
            label = "Not set"
            color = .orange
        }

        return Text(label)
            .font(.caption.weight(.medium))
            .foregroundStyle(color)
            .padding(.horizontal, 8)
            .padding(.vertical, 3)
            .background(Capsule().fill(color.opacity(0.14)))
    }

    private var privacyNoticeCard: some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: "lock.shield")
                .font(.system(size: 14))
                .foregroundStyle(.secondary)
                .padding(.top, 1)

            Text("Privacy notice: \(AppConfig.privacyNotice)")
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(Color.orange.opacity(0.08))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(Color.orange.opacity(0.22), lineWidth: 0.75)
        )
    }

    private var footerButtons: some View {
        HStack {
            Spacer()
            Button("Done") {
                onDone()
            }
            .keyboardShortcut(.cancelAction)

            Button("Start Session") {
                onStartSession()
            }
            .buttonStyle(.borderedProminent)
            .disabled(!model.isReadyToStart)
            .keyboardShortcut(.defaultAction)
        }
    }
}
