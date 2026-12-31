import Foundation

/// Serial, redacted, size-capped debug logger writing to `~/Library/Logs/Skydive.log`.
///
/// Never pass raw audio bytes, screen image data, or API key values to this logger.
/// Query-parameter keys (`key=...`) and Google API key tokens (`AIza...`) are redacted defensively.
final class DebugLog: @unchecked Sendable {
    enum Level: String, Sendable {
        case debug = "DEBUG"
        case info = "INFO"
        case warning = "WARN"
        case error = "ERROR"
    }

    static let shared = DebugLog()
    static let defaultMaxBytes: Int64 = 5 * 1024 * 1024 // 5 MB

    static var defaultURL: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Logs/Skydive.log", isDirectory: false)
    }

    private let logURL: URL
    private let maxBytes: Int64
    private let queue = DispatchQueue(label: "local.faizankhan.skydive.debuglog", qos: .utility)

    init(url: URL = defaultURL, maxBytes: Int64 = defaultMaxBytes) {
        self.logURL = url
        self.maxBytes = max(1024, maxBytes)
    }

    /// Scrubs API keys from URL query strings (`key=...`) and Google key tokens (`AIza...`).
    static func redact(_ message: String) -> String {
        message
            .replacing(/key=[^&\s]+/, with: "key=[REDACTED]")
            .replacing(/AIza[A-Za-z0-9_\-]+/, with: "[REDACTED_KEY]")
    }

    func debug(_ message: String, category: String = "app") {
        log(message, level: .debug, category: category)
    }

    func info(_ message: String, category: String = "app") {
        log(message, level: .info, category: category)
    }

    func warning(_ message: String, category: String = "app") {
        log(message, level: .warning, category: category)
    }

    func error(_ message: String, category: String = "app") {
        log(message, level: .error, category: category)
    }

    func log(_ message: String, level: Level = .info, category: String = "app") {
        let timestamp = Date.now.ISO8601Format(
            .iso8601
                .year().month().day()
                .time(includingFractionalSeconds: true)
                .timeZone(separator: .omitted)
        )
        let sanitized = Self.redact(message)
            .replacingOccurrences(of: "\r\n", with: "\\n")
            .replacingOccurrences(of: "\n", with: "\\n")
            .replacingOccurrences(of: "\r", with: "\\n")
        let line = "\(timestamp) [\(level.rawValue)] [\(category)] \(sanitized)\n"

        queue.async { [logURL, maxBytes] in
            Self.append(line: line, to: logURL, maxBytes: maxBytes)
        }
    }

    /// Blocks until all previously enqueued log writes have completed.
    func flush() {
        queue.sync {}
    }

    private static func append(line: String, to logURL: URL, maxBytes: Int64) {
        guard let lineData = line.data(using: .utf8) else { return }

        let fm = FileManager.default
        let dir = logURL.deletingLastPathComponent()
        do {
            try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        } catch {
            return
        }

        rotateIfNeeded(at: logURL, incomingBytes: Int64(lineData.count), maxBytes: maxBytes, fileManager: fm)

        // If a single line exceeds maxBytes, truncate to the trailing maxBytes so the file stays capped.
        let payload: Data
        if Int64(lineData.count) > maxBytes {
            payload = lineData.suffix(Int(maxBytes))
        } else {
            payload = lineData
        }

        if !fm.fileExists(atPath: logURL.path) {
            fm.createFile(atPath: logURL.path, contents: payload, attributes: [.posixPermissions: 0o600])
            return
        }

        do {
            let handle = try FileHandle(forWritingTo: logURL)
            defer { try? handle.close() }
            try handle.seekToEnd()
            try handle.write(contentsOf: payload)
        } catch {
            // Silently drop log write failures to avoid recursive logging or crashing the app.
        }
    }

    private static func rotateIfNeeded(at logURL: URL, incomingBytes: Int64, maxBytes: Int64, fileManager: FileManager) {
        guard fileManager.fileExists(atPath: logURL.path),
              let attributes = try? fileManager.attributesOfItem(atPath: logURL.path),
              let currentSize = attributes[.size] as? NSNumber else {
            return
        }

        if currentSize.int64Value + incomingBytes > maxBytes {
            let backupURL = URL(fileURLWithPath: logURL.path + ".1")
            try? fileManager.removeItem(at: backupURL)
            try? fileManager.moveItem(at: logURL, to: backupURL)
        }
    }
}
