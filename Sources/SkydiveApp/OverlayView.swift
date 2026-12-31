import AppKit
import SkydiveCore
import SwiftUI

/// Borderless floating panel that never steals focus from the active application,
/// while still becoming key when the user explicitly clicks its text input.
@MainActor
final class NonActivatingPanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
}

/// Holds editable overlay input state without relying on SwiftUI's `@State` macro.
@MainActor
final class OverlayInputModel: ObservableObject {
    @Published var draftText: String = ""
}

/// Manages the floating top-center HUD overlay panel backed by `OverlayView`.
@MainActor
final class OverlayPanelController {
    static let panelWidth: CGFloat = 560
    static let topMargin: CGFloat = 16

    private let panel: NonActivatingPanel
    private let hostingView: NSHostingView<OverlayView>
    private let inputModel = OverlayInputModel()
    private var lastAppliedSize: CGSize = .zero

    var windowNumber: Int {
        panel.windowNumber
    }

    var isVisible: Bool {
        panel.isVisible
    }

    init(
        controller: SessionController,
        onOpenSettings: @escaping @MainActor () -> Void
    ) {
        let initialFrame = NSRect(x: 0, y: 0, width: Self.panelWidth, height: 112)
        let panel = NonActivatingPanel(
            contentRect: initialFrame,
            styleMask: [.nonactivatingPanel, .borderless, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        panel.level = .statusBar
        panel.sharingType = .none
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient]
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.hidesOnDeactivate = false
        panel.isReleasedWhenClosed = false
        panel.isFloatingPanel = true
        panel.becomesKeyOnlyIfNeeded = true
        panel.animationBehavior = .utilityWindow

        self.panel = panel

        var onLayoutChange: (@MainActor () -> Void)?
        let rootView = OverlayView(
            controller: controller,
            inputModel: inputModel,
            onOpenSettings: onOpenSettings,
            onContentHeightChanged: {
                onLayoutChange?()
            }
        )
        let hostingView = NSHostingView(rootView: rootView)
        hostingView.translatesAutoresizingMaskIntoConstraints = true
        hostingView.autoresizingMask = [.width, .height]
        hostingView.frame = NSRect(origin: .zero, size: initialFrame.size)
        self.hostingView = hostingView

        panel.contentView = hostingView

        onLayoutChange = { [weak self] in
            self?.updateFrame(preserveHorizontalCenter: false)
        }

        updateFrame(preserveHorizontalCenter: false)
    }

    func show() {
        updateFrame(preserveHorizontalCenter: false)
        panel.orderFrontRegardless()
    }

    func hide() {
        if panel.isKeyWindow {
            panel.resignKey()
        }
        panel.orderOut(nil)
    }

    func refreshLayout() {
        guard panel.isVisible else { return }
        updateFrame(preserveHorizontalCenter: false)
    }

    private func updateFrame(preserveHorizontalCenter: Bool) {
        hostingView.layoutSubtreeIfNeeded()
        let fitting = hostingView.fittingSize
        let targetHeight = max(84, ceil(fitting.height))
        let targetSize = CGSize(width: Self.panelWidth, height: targetHeight)

        let visibleFrame = (NSScreen.main ?? NSScreen.screens.first)?.visibleFrame
            ?? NSRect(x: 0, y: 0, width: 1440, height: 900)

        let originX: CGFloat
        if preserveHorizontalCenter && panel.frame.width > 0 {
            originX = round(panel.frame.midX - targetSize.width / 2)
        } else {
            originX = round(visibleFrame.midX - targetSize.width / 2)
        }
        let originY = round(visibleFrame.maxY - targetSize.height - Self.topMargin)
        let targetFrame = NSRect(origin: NSPoint(x: originX, y: originY), size: targetSize)

        guard lastAppliedSize != targetSize || panel.frame.origin != targetFrame.origin else {
            return
        }
        lastAppliedSize = targetSize
        panel.setFrame(targetFrame, display: true, animate: false)
        hostingView.frame = NSRect(origin: .zero, size: targetSize)
    }
}

/// Floating frosted pill/bar displaying live session status, recent transcript bubbles,
/// quick text input, mute/stop controls, and inline error recovery actions.
struct OverlayView: View {
    @ObservedObject var controller: SessionController
    @ObservedObject var inputModel: OverlayInputModel
    let onOpenSettings: @MainActor () -> Void
    let onContentHeightChanged: @MainActor () -> Void

    @FocusState private var isInputFocused: Bool

    private var visibleBubbles: [TranscriptBubble] {
        Array(controller.bubbles.suffix(4))
    }

    private var activeError: (message: String, category: ErrorCategory)? {
        if case .error(let message, let category) = controller.phase {
            return (message, category)
        }
        if let message = controller.lastError, !message.isEmpty {
            return (message, controller.lastErrorCategory ?? .unknown)
        }
        return nil
    }

    private var canSendText: Bool {
        switch controller.phase {
        case .listening, .acting:
            return true
        case .idle, .starting, .reconnecting, .stopping, .error:
            return false
        }
    }

    private var isSendDisabled: Bool {
        !canSendText || inputModel.draftText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private var statusColor: Color {
        switch controller.phase {
        case .listening:
            return .green
        case .acting, .starting, .reconnecting, .stopping:
            return .orange
        case .error:
            return .red
        case .idle:
            return .secondary.opacity(0.65)
        }
    }

    private func showsOpenSettings(for category: ErrorCategory) -> Bool {
        switch category {
        case .apiKeyInvalid, .quotaExceeded, .modelUnavailable:
            return true
        case .permissionMissing, .network, .unknown:
            return false
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            headerRow

            if !visibleBubbles.isEmpty {
                Divider()
                    .opacity(0.35)
                transcriptList
            }

            if let error = activeError {
                errorBanner(message: error.message, category: error.category)
            }

            inputRow
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
        .frame(width: OverlayPanelController.panelWidth)
        .background(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .fill(.ultraThinMaterial)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.14), lineWidth: 1)
        )
        .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
        .fixedSize(horizontal: false, vertical: true)
        .onChange(of: visibleBubbles) { _, _ in
            scheduleHeightUpdate()
        }
        .onChange(of: controller.phase) { _, _ in
            scheduleHeightUpdate()
        }
        .onChange(of: controller.lastError) { _, _ in
            scheduleHeightUpdate()
        }
    }

    private var headerRow: some View {
        HStack(spacing: 10) {
            Circle()
                .fill(statusColor)
                .frame(width: 9, height: 9)
                .shadow(color: statusColor.opacity(controller.phase == .idle ? 0 : 0.45), radius: 3)
                .accessibilityHidden(true)

            Text(controller.statusText)
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(.primary)
                .lineLimit(1)
                .truncationMode(.tail)

            Spacer(minLength: 8)

            Button {
                controller.toggleMute()
            } label: {
                Image(systemName: controller.isMuted ? "mic.slash.fill" : "mic.fill")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(controller.isMuted ? Color.orange : Color.primary)
                    .frame(width: 28, height: 24)
                    .background(
                        RoundedRectangle(cornerRadius: 7, style: .continuous)
                            .fill(controller.isMuted ? Color.orange.opacity(0.16) : Color.primary.opacity(0.08))
                    )
            }
            .buttonStyle(.plain)
            .help(controller.isMuted ? "Unmute microphone" : "Mute microphone")
            .accessibilityLabel(controller.isMuted ? "Unmute microphone" : "Mute microphone")

            Button {
                controller.stopSession(reason: "Overlay stop button")
            } label: {
                Image(systemName: "stop.fill")
                    .font(.system(size: 11, weight: .bold))
                    .foregroundStyle(Color.red)
                    .frame(width: 28, height: 24)
                    .background(
                        RoundedRectangle(cornerRadius: 7, style: .continuous)
                            .fill(Color.red.opacity(0.15))
                    )
            }
            .buttonStyle(.plain)
            .help("Stop session")
            .accessibilityLabel("Stop session")
        }
    }

    private var transcriptList: some View {
        VStack(alignment: .leading, spacing: 6) {
            ForEach(visibleBubbles) { bubble in
                bubbleRow(bubble)
            }
        }
    }

    @ViewBuilder
    private func bubbleRow(_ bubble: TranscriptBubble) -> some View {
        switch bubble.role {
        case .user:
            HStack {
                Spacer(minLength: 56)
                Text(bubble.text)
                    .font(.system(size: 12))
                    .foregroundStyle(.primary)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 6)
                    .background(
                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                            .fill(Color.accentColor.opacity(0.18))
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                            .strokeBorder(Color.accentColor.opacity(0.28), lineWidth: 0.75)
                    )
                    .opacity(bubble.isFinal ? 1.0 : 0.78)
                    .textSelection(.enabled)
            }
        case .agent:
            HStack {
                Text(bubble.text)
                    .font(.system(size: 12))
                    .foregroundStyle(.primary)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 6)
                    .background(
                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                            .fill(Color.primary.opacity(0.08))
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                            .strokeBorder(Color.primary.opacity(0.10), lineWidth: 0.75)
                    )
                    .opacity(bubble.isFinal ? 1.0 : 0.78)
                    .textSelection(.enabled)
                Spacer(minLength: 56)
            }
        case .system:
            HStack(spacing: 6) {
                Image(systemName: "info.circle")
                    .font(.system(size: 10))
                    .foregroundStyle(.secondary)
                Text(bubble.text)
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
                    .truncationMode(.tail)
                    .textSelection(.enabled)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 6)
            .padding(.vertical, 3)
            .background(
                RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .fill(Color.secondary.opacity(0.09))
            )
        }
    }

    private func errorBanner(message: String, category: ErrorCategory) -> some View {
        HStack(alignment: .center, spacing: 8) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: 12))
                .foregroundStyle(.red)

            Text(message)
                .font(.system(size: 11.5))
                .foregroundStyle(.primary)
                .lineLimit(3)
                .textSelection(.enabled)

            Spacer(minLength: 4)

            if showsOpenSettings(for: category) {
                Button("Open Settings") {
                    onOpenSettings()
                }
                .controlSize(.small)
                .buttonStyle(.borderedProminent)
            }

            Button("Dismiss") {
                controller.dismissError()
            }
            .controlSize(.small)
            .buttonStyle(.bordered)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .background(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(Color.red.opacity(0.12))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(Color.red.opacity(0.28), lineWidth: 0.75)
        )
    }

    private var inputRow: some View {
        HStack(spacing: 8) {
            TextField("Type an instruction…", text: $inputModel.draftText)
                .textFieldStyle(.plain)
                .font(.system(size: 12.5))
                .focused($isInputFocused)
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .background(
                    RoundedRectangle(cornerRadius: 9, style: .continuous)
                        .fill(Color.primary.opacity(0.07))
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 9, style: .continuous)
                        .strokeBorder(Color.primary.opacity(isInputFocused ? 0.30 : 0.12), lineWidth: 0.75)
                )
                .onSubmit {
                    submitDraft()
                }

            Button("Send") {
                submitDraft()
            }
            .controlSize(.small)
            .buttonStyle(.borderedProminent)
            .disabled(isSendDisabled)
        }
    }

    private func submitDraft() {
        guard !isSendDisabled else { return }
        let message = inputModel.draftText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !message.isEmpty else { return }
        controller.sendTypedText(message)
        inputModel.draftText = ""
    }

    private func scheduleHeightUpdate() {
        Task { @MainActor in
            await Task.yield()
            onContentHeightChanged()
        }
    }
}
