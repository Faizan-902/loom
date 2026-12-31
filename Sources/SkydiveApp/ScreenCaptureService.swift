import CoreGraphics
import CoreMedia
import CoreVideo
import Foundation
import ScreenCaptureKit
import SkydiveCore
import VideoToolbox

/// Errors thrown while setting up or starting ScreenCaptureKit capture.
enum ScreenCaptureError: Error, Sendable, LocalizedError {
    case noDisplayAvailable
    case failedToStart(String)

    var errorDescription: String? {
        switch self {
        case .noDisplayAvailable:
            return "No display is available for screen capture."
        case .failedToStart(let detail):
            return "Failed to start screen capture: \(detail)"
        }
    }
}

/// Captures the main display via ScreenCaptureKit, resizes and JPEG-encodes frames with `FrameEncoder`,
/// and enforces 1 FPS / duplicate-frame gating via `FrameSendGate`.
///
/// Logs only frame dimensions, byte count, and hash — never raw image contents.
final class ScreenCaptureService: @unchecked Sendable {
    typealias FrameHandler = @Sendable (EncodedFrame) -> Void
    typealias ErrorHandler = @Sendable (Error) -> Void

    private struct MutableState {
        var config: AppConfig
        var encoderConfig: FrameEncoderConfig
        var geometry: DisplayGeometry
        var sendGate = FrameSendGate()
        var excludedWindowNumbers: Set<Int> = []
        var isCapturing = false
        var generation: UInt64 = 0
        var onFrame: FrameHandler?
        var onError: ErrorHandler?
    }

    private let stateLock = NSLock()
    private var state: MutableState
    private let sampleQueue = DispatchQueue(label: "local.faizankhan.skydive.screencapture", qos: .utility)

    private var stream: SCStream?
    private var streamOutput: StreamOutputBridge?
    private let dumpDirectoryURL: URL

    init(
        config: AppConfig = AppConfig(),
        excludedWindowNumbers: Set<Int> = [],
        dumpDirectoryURL: URL = ScreenCaptureService.defaultDumpDirectoryURL
    ) {
        let clamped = config.clamped()
        var initialState = MutableState(
            config: clamped,
            encoderConfig: Self.makeEncoderConfig(from: clamped),
            geometry: Self.mainDisplayGeometry()
        )
        initialState.excludedWindowNumbers = excludedWindowNumbers
        self.state = initialState
        self.dumpDirectoryURL = dumpDirectoryURL
    }

    static var defaultDumpDirectoryURL: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/Skydive/debug_frames", isDirectory: true)
    }

    /// Most recently observed display geometry (bounds, native scale, and latest frame pixel dimensions).
    var currentGeometry: DisplayGeometry {
        stateLock.withLock { state.geometry }
    }

    var isCapturing: Bool {
        stateLock.withLock { state.isCapturing }
    }

    /// Forces the next eligible frame (once minimum interval elapses) to bypass duplicate suppression.
    func forceNextFrame() {
        stateLock.withLock {
            state.sendGate.markActionCompleted()
        }
    }

    /// Updates capture/encoding settings for subsequent frames and, when active, updates stream cadence.
    func updateConfig(_ config: AppConfig) {
        let clamped = config.clamped()
        let encoderConfig = Self.makeEncoderConfig(from: clamped)
        let activeStream: SCStream? = stateLock.withLock {
            state.config = clamped
            state.encoderConfig = encoderConfig
            return stream
        }

        guard let activeStream else { return }
        let streamConfig = Self.makeStreamConfiguration(
            displayGeometry: currentGeometry,
            fps: clamped.captureFPS
        )
        Task {
            do {
                try await activeStream.updateConfiguration(streamConfig)
            } catch {
                DebugLog.shared.warning(
                    "Failed to update SCStream configuration: \(error.localizedDescription)",
                    category: "capture"
                )
            }
        }
    }

    /// Updates window numbers (e.g. Skydive's own overlay panel) excluded from capture.
    func setExcludedWindowNumbers(_ windowNumbers: Set<Int>) {
        stateLock.withLock {
            state.excludedWindowNumbers = windowNumbers
        }
    }

    /// Starts ScreenCaptureKit capture on the main display and sends the first frame immediately.
    func start(
        onFrame: @escaping FrameHandler,
        onError: ErrorHandler? = nil
    ) async throws {
        await stop()

        let startGeneration = stateLock.withLock { () -> UInt64 in
            state.generation &+= 1
            state.sendGate.reset()
            state.onFrame = onFrame
            state.onError = onError
            return state.generation
        }

        let content: SCShareableContent
        do {
            content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        } catch {
            clearIfGenerationMatches(startGeneration)
            throw ScreenCaptureError.failedToStart(error.localizedDescription)
        }

        guard stateLock.withLock({ state.generation == startGeneration }) else { return }

        guard !content.displays.isEmpty else {
            clearIfGenerationMatches(startGeneration)
            throw ScreenCaptureError.noDisplayAvailable
        }

        let mainID = CGMainDisplayID()
        guard let display = content.displays.first(where: { $0.displayID == mainID }) ?? content.displays.first else {
            clearIfGenerationMatches(startGeneration)
            throw ScreenCaptureError.noDisplayAvailable
        }

        let geometry = Self.displayGeometry(for: display)
        guard let (captureFPS, excludedNumbers) = stateLock.withLock({ () -> (Double, Set<Int>)? in
            guard state.generation == startGeneration else { return nil }
            state.geometry = geometry
            return (state.config.captureFPS, state.excludedWindowNumbers)
        }) else {
            return
        }

        let excludedWindows = content.windows.filter { window in
            excludedNumbers.contains(Int(window.windowID))
        }
        let filter = SCContentFilter(display: display, excludingWindows: excludedWindows)
        let streamConfig = Self.makeStreamConfiguration(displayGeometry: geometry, fps: captureFPS)

        let bridge = StreamOutputBridge(owner: self, generation: startGeneration)
        let newStream = SCStream(filter: filter, configuration: streamConfig, delegate: bridge)

        do {
            try newStream.addStreamOutput(bridge, type: .screen, sampleHandlerQueue: sampleQueue)
            try await newStream.startCapture()
        } catch {
            clearIfGenerationMatches(startGeneration)
            throw ScreenCaptureError.failedToStart(error.localizedDescription)
        }

        let installed = stateLock.withLock { () -> Bool in
            guard state.generation == startGeneration else { return false }
            stream = newStream
            streamOutput = bridge
            state.isCapturing = true
            return true
        }

        if !installed {
            try? await newStream.stopCapture()
            return
        }

        DebugLog.shared.info(
            "Screen capture started: \(geometry.pixelWidth)x\(geometry.pixelHeight) px, scale=\(String(format: "%.2f", geometry.scaleFactor)), fps=\(String(format: "%.2f", captureFPS))",
            category: "capture"
        )
    }

    /// Stops ScreenCaptureKit capture and clears all registered callbacks.
    func stop() async {
        let (activeStream, wasCapturing) = stateLock.withLock { () -> (SCStream?, Bool) in
            state.generation &+= 1
            let current = stream
            let capturing = state.isCapturing || current != nil
            stream = nil
            streamOutput = nil
            state.isCapturing = false
            state.onFrame = nil
            state.onError = nil
            state.sendGate.reset()
            return (current, capturing)
        }

        if let activeStream {
            do {
                try await activeStream.stopCapture()
            } catch {
                DebugLog.shared.warning(
                    "SCStream stop returned error: \(error.localizedDescription)",
                    category: "capture"
                )
            }
        }

        if wasCapturing {
            DebugLog.shared.info("Screen capture stopped.", category: "capture")
        }
    }

    private func clearIfGenerationMatches(_ generation: UInt64) {
        stateLock.withLock {
            guard state.generation == generation else { return }
            stream = nil
            streamOutput = nil
            state.isCapturing = false
            state.onFrame = nil
            state.onError = nil
        }
    }

    fileprivate func handleSampleBuffer(_ sampleBuffer: CMSampleBuffer, generation: UInt64) {
        guard Self.isCompleteFrame(sampleBuffer),
              let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else {
            return
        }

        let pixelWidth = CVPixelBufferGetWidth(pixelBuffer)
        let pixelHeight = CVPixelBufferGetHeight(pixelBuffer)
        guard pixelWidth > 0, pixelHeight > 0 else { return }

        let now = Date()
        let snapshot: (encoderConfig: FrameEncoderConfig, appConfig: AppConfig, lastSent: Date?)? =
            stateLock.withLock {
                guard state.generation == generation, state.isCapturing else { return nil }
                let bounds = state.geometry.bounds
                let scale = bounds.width > 0 ? (Double(pixelWidth) / Double(bounds.width)) : state.geometry.scaleFactor
                state.geometry = DisplayGeometry(
                    bounds: bounds,
                    pixelWidth: pixelWidth,
                    pixelHeight: pixelHeight,
                    scaleFactor: scale > 0 ? scale : 1.0
                )
                return (state.encoderConfig, state.config, state.sendGate.lastSentTime)
            }

        guard let snapshot else { return }

        // Skip pixel conversion/resizing before the minimum interval has elapsed.
        if let lastSent = snapshot.lastSent,
           now.timeIntervalSince(lastSent) < snapshot.encoderConfig.minIntervalSeconds {
            return
        }

        var cgImageOut: CGImage?
        let status = VTCreateCGImageFromCVPixelBuffer(pixelBuffer, options: nil, imageOut: &cgImageOut)
        guard status == noErr, let sourceImage = cgImageOut else {
            DebugLog.shared.warning(
                "VTCreateCGImageFromCVPixelBuffer failed with OSStatus \(status).",
                category: "capture"
            )
            return
        }

        guard let resized = FrameEncoder.resize(image: sourceImage, maxLongEdge: snapshot.encoderConfig.maxLongEdge) else {
            DebugLog.shared.warning("Frame resize failed for \(pixelWidth)x\(pixelHeight).", category: "capture")
            return
        }

        let fingerprint = FrameEncoder.computeFingerprint(
            image: resized,
            sampleSize: snapshot.encoderConfig.diffSampleSize
        )

        let allowed = stateLock.withLock { () -> Bool in
            guard state.generation == generation, state.isCapturing else { return false }
            return state.sendGate.shouldSend(
                fingerprint: fingerprint,
                now: now,
                config: snapshot.encoderConfig
            )
        }
        guard allowed else { return }

        guard let jpegData = FrameEncoder.encodeJPEG(image: resized, quality: snapshot.encoderConfig.jpegQuality) else {
            DebugLog.shared.warning(
                "JPEG encoding failed for \(resized.width)x\(resized.height).",
                category: "capture"
            )
            return
        }

        let hash = FrameEncoder.fnv1aHash(jpegData)
        let frame = EncodedFrame(
            jpegData: jpegData,
            width: resized.width,
            height: resized.height,
            contentHash: hash,
            timestamp: now
        )

        let callback = stateLock.withLock { () -> FrameHandler? in
            guard state.generation == generation, state.isCapturing else { return nil }
            return state.onFrame
        }
        guard let callback else { return }

        if snapshot.appConfig.debugFrameDumpEnabled {
            dumpDebugFrame(jpegData: jpegData, timestamp: now, maxCount: snapshot.appConfig.debugFrameDumpCount)
        }

        let hashHex = String(format: "%016llx", hash)
        DebugLog.shared.debug(
            "Frame emitted: \(frame.width)x\(frame.height) bytes=\(jpegData.count) hash=\(hashHex)",
            category: "capture"
        )
        callback(frame)
    }

    fileprivate func handleStreamError(_ error: Error, generation: UInt64) {
        let callback = stateLock.withLock { () -> ErrorHandler? in
            guard state.generation == generation else { return nil }
            stream = nil
            streamOutput = nil
            state.isCapturing = false
            let handler = state.onError
            state.onFrame = nil
            state.onError = nil
            return handler
        }

        DebugLog.shared.error("SCStream stopped with error: \(error.localizedDescription)", category: "capture")
        callback?(error)
    }

    private func dumpDebugFrame(jpegData: Data, timestamp: Date, maxCount: Int) {
        guard maxCount > 0 else { return }
        let fm = FileManager.default
        do {
            try fm.createDirectory(at: dumpDirectoryURL, withIntermediateDirectories: true)
            let formatter = DateFormatter()
            formatter.locale = Locale(identifier: "en_US_POSIX")
            formatter.timeZone = TimeZone(secondsFromGMT: 0)
            formatter.dateFormat = "yyyyMMdd-HHmmss-SSS"
            let filename = "frame-\(formatter.string(from: timestamp)).jpg"
            let fileURL = dumpDirectoryURL.appendingPathComponent(filename, isDirectory: false)
            try jpegData.write(to: fileURL, options: .atomic)
            try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: fileURL.path)

            let existing = try fm.contentsOfDirectory(
                at: dumpDirectoryURL,
                includingPropertiesForKeys: [.creationDateKey],
                options: [.skipsHiddenFiles]
            )
            .filter { $0.lastPathComponent.hasPrefix("frame-") && $0.pathExtension.lowercased() == "jpg" }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }

            if existing.count > maxCount {
                for staleURL in existing.prefix(existing.count - maxCount) {
                    try? fm.removeItem(at: staleURL)
                }
            }
        } catch {
            DebugLog.shared.warning(
                "Debug frame dump failed: \(error.localizedDescription)",
                category: "capture"
            )
        }
    }

    private static func isCompleteFrame(_ sampleBuffer: CMSampleBuffer) -> Bool {
        guard let attachmentsArray = CMSampleBufferGetSampleAttachmentsArray(
            sampleBuffer,
            createIfNecessary: false
        ) as? [[SCStreamFrameInfo: Any]],
              let attachments = attachmentsArray.first,
              let statusRaw = attachments[.status] as? Int,
              let status = SCFrameStatus(rawValue: statusRaw) else {
            return false
        }
        return status == .complete
    }

    private static func makeEncoderConfig(from appConfig: AppConfig) -> FrameEncoderConfig {
        let clampedFPS = min(max(appConfig.captureFPS, 0.2), 1.0)
        return FrameEncoderConfig(
            maxLongEdge: appConfig.maxFrameEdge,
            jpegQuality: appConfig.jpegQuality,
            minIntervalSeconds: 1.0 / clampedFPS
        )
    }

    private static func makeStreamConfiguration(displayGeometry: DisplayGeometry, fps: Double) -> SCStreamConfiguration {
        let config = SCStreamConfiguration()
        config.width = max(1, displayGeometry.pixelWidth)
        config.height = max(1, displayGeometry.pixelHeight)
        config.pixelFormat = kCVPixelFormatType_32BGRA
        config.showsCursor = true
        config.queueDepth = 3
        config.minimumFrameInterval = CMTime(seconds: 1.0 / max(fps, 0.2), preferredTimescale: 600)
        return config
    }

    private static func mainDisplayGeometry() -> DisplayGeometry {
        let displayID = CGMainDisplayID()
        let bounds = CGDisplayBounds(displayID)
        let (pixelWidth, pixelHeight) = displayPixelDimensions(displayID: displayID, fallbackBounds: bounds)
        let scale = bounds.width > 0 ? (Double(pixelWidth) / Double(bounds.width)) : 1.0
        return DisplayGeometry(
            bounds: bounds,
            pixelWidth: pixelWidth,
            pixelHeight: pixelHeight,
            scaleFactor: scale > 0 ? scale : 1.0
        )
    }

    private static func displayGeometry(for display: SCDisplay) -> DisplayGeometry {
        let bounds = CGDisplayBounds(display.displayID)
        let effectiveBounds = (bounds.width > 0 && bounds.height > 0) ? bounds : display.frame
        let (pixelWidth, pixelHeight) = displayPixelDimensions(
            displayID: display.displayID,
            fallbackBounds: effectiveBounds
        )
        let scale = effectiveBounds.width > 0 ? (Double(pixelWidth) / Double(effectiveBounds.width)) : 1.0
        return DisplayGeometry(
            bounds: effectiveBounds,
            pixelWidth: pixelWidth,
            pixelHeight: pixelHeight,
            scaleFactor: scale > 0 ? scale : 1.0
        )
    }

    private static func displayPixelDimensions(displayID: CGDirectDisplayID, fallbackBounds: CGRect) -> (Int, Int) {
        if let mode = CGDisplayCopyDisplayMode(displayID),
           mode.pixelWidth > 0,
           mode.pixelHeight > 0 {
            return (mode.pixelWidth, mode.pixelHeight)
        }
        let width = CGDisplayPixelsWide(displayID)
        let height = CGDisplayPixelsHigh(displayID)
        if width > 0 && height > 0 {
            return (width, height)
        }
        return (max(1, Int(fallbackBounds.width.rounded())), max(1, Int(fallbackBounds.height.rounded())))
    }
}

private final class StreamOutputBridge: NSObject, SCStreamOutput, SCStreamDelegate, @unchecked Sendable {
    private weak var owner: ScreenCaptureService?
    private let generation: UInt64

    init(owner: ScreenCaptureService, generation: UInt64) {
        self.owner = owner
        self.generation = generation
    }

    func stream(
        _ stream: SCStream,
        didOutputSampleBuffer sampleBuffer: CMSampleBuffer,
        of type: SCStreamOutputType
    ) {
        guard type == .screen else { return }
        owner?.handleSampleBuffer(sampleBuffer, generation: generation)
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        owner?.handleStreamError(error, generation: generation)
    }
}
