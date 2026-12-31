import AppKit
import SkydiveCore
import SwiftUI

/// Observable state backing `SettingsView` (avoids SwiftUI `@State` macro dependency).
@MainActor
final class SettingsViewModel: ObservableObject {
    struct KeyFeedback: Equatable {
        let isSuccess: Bool
        let message: String
    }

    let keychainStore: KeychainStore
    private let onConfigChanged: @MainActor (AppConfig) -> String?

    @Published var config: AppConfig
    @Published var modelIDDraft: String
    @Published var apiKeyInput: String = ""
    @Published var keySource: KeySource = .missing
    @Published var keyFeedback: KeyFeedback?
    @Published var isTestingKey = false
    @Published var saveErrorMessage: String?
    @Published var hotkeyErrorMessage: String?

    init(
        config: AppConfig,
        keychainStore: KeychainStore,
        hotkeyErrorMessage: String?,
        onConfigChanged: @escaping @MainActor (AppConfig) -> String?
    ) {
        let clamped = config.clamped()
        self.config = clamped
        self.modelIDDraft = clamped.modelID
        self.keychainStore = keychainStore
        self.hotkeyErrorMessage = hotkeyErrorMessage
        self.onConfigChanged = onConfigChanged
        self.keySource = keychainStore.loadSource()
    }

    var currentShortcut: HotkeyShortcut {
        HotkeyShortcut(keyCode: config.hotkeyKeyCode, modifiers: config.hotkeyModifiers)
    }

    var hotkeyOptions: [HotkeyShortcut] {
        if HotkeyShortcut.presets.contains(currentShortcut) {
            return HotkeyShortcut.presets
        }
        return [currentShortcut] + HotkeyShortcut.presets
    }

    var candidateKeyForTesting: String? {
        let trimmed = apiKeyInput.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty {
            return trimmed
        }
        return keychainStore.load()
    }

    func syncFromExternal(config: AppConfig, hotkeyErrorMessage: String?) {
        let clamped = config.clamped()
        self.config = clamped
        self.modelIDDraft = clamped.modelID
        self.hotkeyErrorMessage = hotkeyErrorMessage
        self.keySource = keychainStore.loadSource()
    }

    func commitModelID() {
        let trimmed = modelIDDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            modelIDDraft = config.modelID
            return
        }
        config.modelID = trimmed
        modelIDDraft = trimmed
        persistConfig()
    }

    func updateModelIDDraft(_ newValue: String) {
        let trimmed = newValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed != config.modelID else { return }
        config.modelID = trimmed
        persistConfig()
    }

    func selectModelPreset(_ modelID: String) {
        modelIDDraft = modelID
        config.modelID = modelID
        persistConfig()
    }

    func selectHotkey(id selectedID: String) {
        guard let shortcut = hotkeyOptions.first(where: { $0.id == selectedID }) else { return }
        config.hotkeyKeyCode = shortcut.keyCode
        config.hotkeyModifiers = shortcut.modifiers
        persistConfig()
    }

    func persistConfig() {
        let clamped = config.clamped()
        config = clamped
        do {
            try clamped.save()
            saveErrorMessage = nil
        } catch {
            let msg = "Failed to save config: \(error.localizedDescription)"
            DebugLog.shared.error(msg, category: "settings")
            saveErrorMessage = msg
        }
        hotkeyErrorMessage = onConfigChanged(clamped)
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

    func removeKey() {
        do {
            try keychainStore.delete()
            keySource = keychainStore.loadSource()
            if keySource == .environment {
                keyFeedback = KeyFeedback(
                    isSuccess: true,
                    message: "Removed Keychain entry. Falling back to GEMINI_API_KEY env."
                )
            } else {
                keyFeedback = KeyFeedback(isSuccess: true, message: "Removed API key from Keychain.")
            }
        } catch {
            keyFeedback = KeyFeedback(isSuccess: false, message: DebugLog.redact(error.localizedDescription))
        }
    }

    func testKey() {
        guard let key = candidateKeyForTesting else {
            keyFeedback = KeyFeedback(isSuccess: false, message: "Enter or save a Gemini API key first.")
            return
        }
        let modelID = config.modelID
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

    func openLog() {
        let url = DebugLog.defaultURL
        if FileManager.default.fileExists(atPath: url.path) {
            NSWorkspace.shared.open(url)
            return
        }
        let dir = url.deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        NSWorkspace.shared.activateFileViewerSelecting([dir])
    }
}

/// Grouped macOS preferences view for API key, model, hotkey, capture tuning, debug options, and actions.
struct SettingsView: View {
    @ObservedObject var model: SettingsViewModel
    @ObservedObject var sessionController: SessionController
    let onOpenPermissions: @MainActor () -> Void
    let onRunDryRun: @MainActor () -> Void

    private static let customModelTag = "__custom__"

    var body: some View {
        Form {
            apiKeySection
            modelSection
            hotkeySection
            captureSection
            debugSection
            privacySection
            actionsSection
        }
        .formStyle(.grouped)
        .frame(width: 540, height: 640)
        .onAppear {
            model.keySource = model.keychainStore.loadSource()
        }
    }

    private var apiKeySection: some View {
        Section("API Key") {
            HStack {
                Text("Source")
                Spacer()
                keySourceBadge
            }

            SecureField("Gemini API key", text: $model.apiKeyInput)

            HStack(spacing: 8) {
                Button("Save") {
                    model.saveKey()
                }
                .disabled(model.apiKeyInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)

                Button("Remove", role: .destructive) {
                    model.removeKey()
                }
                .disabled(model.keySource != .keychain)

                Spacer()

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
    }

    private var modelSection: some View {
        Section("Model") {
            TextField("Model ID", text: $model.modelIDDraft)
                .onSubmit {
                    model.commitModelID()
                }
                .onChange(of: model.modelIDDraft) { _, newValue in
                    model.updateModelIDDraft(newValue)
                }

            Picker("Preset", selection: modelPresetBinding) {
                ForEach(PromptBuilder.fallbackModelIDs, id: \.self) { modelID in
                    Text(modelID).tag(modelID)
                }
                if !PromptBuilder.fallbackModelIDs.contains(model.config.modelID) {
                    Text("Custom (\(model.config.modelID))").tag(Self.customModelTag)
                }
            }
        }
    }

    private var hotkeySection: some View {
        Section("Global Hotkey") {
            HStack {
                Text("Current Shortcut")
                Spacer()
                Text(model.currentShortcut.displayString)
                    .font(.system(.body, design: .monospaced))
                    .padding(.horizontal, 8)
                    .padding(.vertical, 2)
                    .background(
                        RoundedRectangle(cornerRadius: 6, style: .continuous)
                            .fill(Color.primary.opacity(0.08))
                    )
            }

            Picker("Shortcut Preset", selection: hotkeyBinding) {
                ForEach(model.hotkeyOptions) { shortcut in
                    Text(shortcut.displayString).tag(shortcut.id)
                }
            }

            if let error = model.hotkeyErrorMessage {
                Text(error)
                    .font(.caption)
                    .foregroundStyle(.red)
            }
        }
    }

    private var captureSection: some View {
        Section("Capture & Performance") {
            sliderRow(
                title: "Capture FPS",
                valueText: String(format: "%.1f FPS", model.config.captureFPS),
                value: Binding(
                    get: { model.config.captureFPS },
                    set: {
                        model.config.captureFPS = $0
                        model.persistConfig()
                    }
                ),
                range: 0.2...1.0,
                step: 0.1
            )

            sliderRow(
                title: "JPEG Quality",
                valueText: String(format: "%d%%", Int(round(model.config.jpegQuality * 100))),
                value: Binding(
                    get: { model.config.jpegQuality },
                    set: {
                        model.config.jpegQuality = $0
                        model.persistConfig()
                    }
                ),
                range: 0.4...1.0,
                step: 0.05
            )

            sliderRow(
                title: "Max Frame Edge",
                valueText: "\(model.config.maxFrameEdge) px",
                value: Binding(
                    get: { Double(model.config.maxFrameEdge) },
                    set: {
                        model.config.maxFrameEdge = Int(round($0))
                        model.persistConfig()
                    }
                ),
                range: 640...1280,
                step: 64
            )

            sliderRow(
                title: "Action Speed",
                valueText: String(format: "%.2f s", model.config.actionSpeed),
                value: Binding(
                    get: { model.config.actionSpeed },
                    set: {
                        model.config.actionSpeed = $0
                        model.persistConfig()
                    }
                ),
                range: 0.05...0.40,
                step: 0.01
            )
        }
    }

    private var debugSection: some View {
        Section("Debug") {
            Toggle(
                "Save last 10 sent frames locally",
                isOn: Binding(
                    get: { model.config.debugFrameDumpEnabled },
                    set: {
                        model.config.debugFrameDumpEnabled = $0
                        model.persistConfig()
                    }
                )
            )

            Text("When enabled, frames are written to \(ScreenCaptureService.defaultDumpDirectoryURL.path) (off by default).")
                .font(.caption)
                .foregroundStyle(.secondary)
                .textSelection(.enabled)

            HStack {
                Text("Log file: \(DebugLog.defaultURL.path)")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Spacer()
                Button("Open Log") {
                    model.openLog()
                }
                .controlSize(.small)
            }

            if let saveErrorMessage = model.saveErrorMessage {
                Text(saveErrorMessage)
                    .font(.caption)
                    .foregroundStyle(.red)
            }
        }
    }

    private var privacySection: some View {
        Section("Privacy") {
            Text("Privacy notice: \(AppConfig.privacyNotice)")
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private var actionsSection: some View {
        Section("Actions") {
            HStack {
                Button("Permissions Checklist…") {
                    onOpenPermissions()
                }

                Spacer()

                Button("Run Dry-Run Self Check") {
                    onRunDryRun()
                }
                .disabled(sessionController.isActive)
            }
        }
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

    private var modelPresetBinding: Binding<String> {
        Binding(
            get: {
                PromptBuilder.fallbackModelIDs.contains(model.config.modelID)
                    ? model.config.modelID
                    : Self.customModelTag
            },
            set: { selection in
                guard selection != Self.customModelTag else { return }
                model.selectModelPreset(selection)
            }
        )
    }

    private var hotkeyBinding: Binding<String> {
        Binding(
            get: { model.currentShortcut.id },
            set: { selectedID in
                model.selectHotkey(id: selectedID)
            }
        )
    }

    private func sliderRow(
        title: String,
        valueText: String,
        value: Binding<Double>,
        range: ClosedRange<Double>,
        step: Double
    ) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(title)
                Spacer()
                Text(valueText)
                    .font(.system(.caption, design: .monospaced))
                    .foregroundStyle(.secondary)
            }
            Slider(value: value, in: range, step: step)
        }
    }
}
