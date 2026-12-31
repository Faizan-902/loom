import Carbon.HIToolbox
import Darwin
import Foundation

/// Persistent non-secret configuration for Skydive.
///
/// Stored at `~/Library/Application Support/Skydive/config.json` with `0o600` permissions.
/// Never stores the Gemini API key (see `KeychainStore`).
struct AppConfig: Codable, Sendable, Equatable {
    /// Canonical privacy disclosure shown during onboarding and in Settings.
    static let privacyNotice =
        "In a session, screen images, microphone audio, and commands are streamed to Google's Gemini API. The free tier may use data to improve Google products."

    static let defaultModelID = "gemini-4-live"
    static let defaultHotkeyKeyCode: UInt32 = UInt32(kVK_Space)
    static let defaultHotkeyModifiers: UInt32 = UInt32(optionKey)

    static let captureFPSRange: ClosedRange<Double> = 0.2...1.0
    static let jpegQualityRange: ClosedRange<Double> = 0.2...1.0
    static let maxFrameEdgeRange: ClosedRange<Int> = 512...1920
    static let actionSpeedRange: ClosedRange<Double> = 0.05...0.5

    var modelID: String
    var hotkeyKeyCode: UInt32
    var hotkeyModifiers: UInt32
    var captureFPS: Double
    var jpegQuality: Double
    var maxFrameEdge: Int
    var actionSpeed: Double
    var debugFrameDumpEnabled: Bool
    var debugFrameDumpCount: Int

    init(
        modelID: String = Self.defaultModelID,
        hotkeyKeyCode: UInt32 = Self.defaultHotkeyKeyCode,
        hotkeyModifiers: UInt32 = Self.defaultHotkeyModifiers,
        captureFPS: Double = 1.0,
        jpegQuality: Double = 0.8,
        maxFrameEdge: Int = 1280,
        actionSpeed: Double = 0.15,
        debugFrameDumpEnabled: Bool = false,
        debugFrameDumpCount: Int = 10
    ) {
        self.modelID = Self.normalizedModelID(modelID)
        self.hotkeyKeyCode = hotkeyKeyCode
        self.hotkeyModifiers = hotkeyModifiers
        self.captureFPS = Self.clamp(captureFPS, to: Self.captureFPSRange, fallback: 1.0)
        self.jpegQuality = Self.clamp(jpegQuality, to: Self.jpegQualityRange, fallback: 0.8)
        self.maxFrameEdge = Self.clamp(maxFrameEdge, to: Self.maxFrameEdgeRange)
        self.actionSpeed = Self.clamp(actionSpeed, to: Self.actionSpeedRange, fallback: 0.15)
        self.debugFrameDumpEnabled = debugFrameDumpEnabled
        self.debugFrameDumpCount = max(0, debugFrameDumpCount)
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            modelID: try container.decodeIfPresent(String.self, forKey: .modelID) ?? Self.defaultModelID,
            hotkeyKeyCode: try container.decodeIfPresent(UInt32.self, forKey: .hotkeyKeyCode) ?? Self.defaultHotkeyKeyCode,
            hotkeyModifiers: try container.decodeIfPresent(UInt32.self, forKey: .hotkeyModifiers) ?? Self.defaultHotkeyModifiers,
            captureFPS: try container.decodeIfPresent(Double.self, forKey: .captureFPS) ?? 1.0,
            jpegQuality: try container.decodeIfPresent(Double.self, forKey: .jpegQuality) ?? 0.8,
            maxFrameEdge: try container.decodeIfPresent(Int.self, forKey: .maxFrameEdge) ?? 1280,
            actionSpeed: try container.decodeIfPresent(Double.self, forKey: .actionSpeed) ?? 0.15,
            debugFrameDumpEnabled: try container.decodeIfPresent(Bool.self, forKey: .debugFrameDumpEnabled) ?? false,
            debugFrameDumpCount: try container.decodeIfPresent(Int.self, forKey: .debugFrameDumpCount) ?? 10
        )
    }

    /// Returns a copy with all fields clamped and normalized to valid bounds.
    func clamped() -> AppConfig {
        AppConfig(
            modelID: modelID,
            hotkeyKeyCode: hotkeyKeyCode,
            hotkeyModifiers: hotkeyModifiers,
            captureFPS: captureFPS,
            jpegQuality: jpegQuality,
            maxFrameEdge: maxFrameEdge,
            actionSpeed: actionSpeed,
            debugFrameDumpEnabled: debugFrameDumpEnabled,
            debugFrameDumpCount: debugFrameDumpCount
        )
    }

    static var defaultURL: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/Skydive/config.json", isDirectory: false)
    }

    /// Loads configuration from disk, creating the parent directory if needed.
    /// Returns default values cleanly when the file is missing or corrupt.
    static func load(from url: URL = defaultURL) -> AppConfig {
        let fm = FileManager.default
        let dir = url.deletingLastPathComponent()
        do {
            try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        } catch {
            DebugLog.shared.warning("Failed to create config directory: \(error.localizedDescription)", category: "config")
        }

        guard fm.fileExists(atPath: url.path) else {
            return AppConfig()
        }

        do {
            let data = try Data(contentsOf: url)
            let decoder = JSONDecoder()
            return try decoder.decode(AppConfig.self, from: data)
        } catch {
            DebugLog.shared.warning("Failed to decode config; using defaults: \(error.localizedDescription)", category: "config")
            return AppConfig()
        }
    }

    /// Atomically writes configuration as pretty-printed JSON with `0o600` POSIX permissions.
    func save(to url: URL = defaultURL) throws {
        let fm = FileManager.default
        let dir = url.deletingLastPathComponent()
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)

        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(self.clamped())

        try Self.writeAtomicPrivate(data: data, to: url)
    }

    private static func writeAtomicPrivate(data: Data, to url: URL) throws {
        let dir = url.deletingLastPathComponent()
        let tempURL = dir.appendingPathComponent(".config.\(UUID().uuidString).tmp", isDirectory: false)
        let tempPath = tempURL.path
        let destPath = url.path

        let fd = open(tempPath, O_WRONLY | O_CREAT | O_EXCL, S_IRUSR | S_IWUSR)
        guard fd >= 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }

        var cleanupTemp = true
        defer {
            if cleanupTemp {
                unlink(tempPath)
            }
        }

        if fchmod(fd, S_IRUSR | S_IWUSR) != 0 {
            let err = errno
            close(fd)
            throw POSIXError(POSIXErrorCode(rawValue: err) ?? .EIO)
        }

        try data.withUnsafeBytes { rawBuffer in
            guard let baseAddress = rawBuffer.baseAddress else { return }
            var bytesWritten = 0
            while bytesWritten < rawBuffer.count {
                let result = write(fd, baseAddress.advanced(by: bytesWritten), rawBuffer.count - bytesWritten)
                if result < 0 {
                    if errno == EINTR { continue }
                    let err = errno
                    close(fd)
                    throw POSIXError(POSIXErrorCode(rawValue: err) ?? .EIO)
                }
                bytesWritten += result
            }
        }

        if fsync(fd) != 0 {
            let err = errno
            close(fd)
            throw POSIXError(POSIXErrorCode(rawValue: err) ?? .EIO)
        }

        if close(fd) != 0 {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }

        if rename(tempPath, destPath) != 0 {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        cleanupTemp = false
    }

    private static func normalizedModelID(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? defaultModelID : trimmed
    }

    private static func clamp(_ value: Double, to range: ClosedRange<Double>, fallback: Double) -> Double {
        guard value.isFinite else { return fallback }
        return min(max(value, range.lowerBound), range.upperBound)
    }

    private static func clamp(_ value: Int, to range: ClosedRange<Int>) -> Int {
        min(max(value, range.lowerBound), range.upperBound)
    }
}
