import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

/// Configuration for resizing, JPEG encoding, frame-rate capping, and duplicate-frame suppression.
public struct FrameEncoderConfig: Sendable, Equatable {
    public var maxLongEdge: Int
    public var jpegQuality: Double
    public var minIntervalSeconds: TimeInterval
    public var diffThreshold: Double
    public var diffSampleSize: Int

    public init(
        maxLongEdge: Int = 1280,
        jpegQuality: Double = 0.8,
        minIntervalSeconds: TimeInterval = 1.0,
        diffThreshold: Double = 0.008,
        diffSampleSize: Int = 64
    ) {
        self.maxLongEdge = maxLongEdge
        self.jpegQuality = jpegQuality
        self.minIntervalSeconds = minIntervalSeconds
        self.diffThreshold = diffThreshold
        self.diffSampleSize = diffSampleSize
    }
}

/// Encoded JPEG frame plus metadata used for rate limiting and logging without storing raw pixels.
public struct EncodedFrame: Sendable, Equatable {
    public let jpegData: Data
    public let width: Int
    public let height: Int
    public let contentHash: UInt64
    public let timestamp: Date

    public init(jpegData: Data, width: Int, height: Int, contentHash: UInt64, timestamp: Date) {
        self.jpegData = jpegData
        self.width = width
        self.height = height
        self.contentHash = contentHash
        self.timestamp = timestamp
    }
}

/// Errors thrown during frame encoding.
public enum FrameEncoderError: Error, Sendable, Equatable, LocalizedError {
    case invalidImageDimensions(width: Int, height: Int)
    case resizeFailed
    case jpegEncodingFailed

    public var errorDescription: String? {
        switch self {
        case .invalidImageDimensions(let width, let height):
            return "Invalid image dimensions: \(width)x\(height)"
        case .resizeFailed:
            return "Failed to resize captured frame"
        case .jpegEncodingFailed:
            return "Failed to encode frame as JPEG"
        }
    }
}

/// Pure helpers for resizing `CGImage` frames, encoding JPEGs, and computing visual fingerprints.
public enum FrameEncoder {
    /// Computes aspect-preserving target dimensions capped at `maxLongEdge`, never upscaling smaller images.
    /// Scaled outputs are rounded down to even pixel dimensions (minimum 1 px).
    public static func targetSize(width: Int, height: Int, maxLongEdge: Int) -> (width: Int, height: Int) {
        let safeWidth = max(1, width)
        let safeHeight = max(1, height)
        let safeMax = max(1, maxLongEdge)
        let longEdge = max(safeWidth, safeHeight)

        if longEdge <= safeMax {
            return (width: safeWidth, height: safeHeight)
        }

        let scale = Double(safeMax) / Double(longEdge)
        let scaledWidth = roundDownToEvenOrOne(Double(safeWidth) * scale)
        let scaledHeight = roundDownToEvenOrOne(Double(safeHeight) * scale)
        return (width: scaledWidth, height: scaledHeight)
    }

    /// Resizes `image` to fit within `maxLongEdge`, returning `image` unchanged if already within bounds.
    public static func resize(image: CGImage, maxLongEdge: Int) -> CGImage? {
        guard image.width > 0, image.height > 0 else { return nil }
        let target = targetSize(width: image.width, height: image.height, maxLongEdge: maxLongEdge)
        if target.width == image.width && target.height == image.height {
            return image
        }

        let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        guard let context = CGContext(
            data: nil,
            width: target.width,
            height: target.height,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
        ) else {
            return nil
        }

        context.interpolationQuality = .high
        context.draw(image, in: CGRect(x: 0, y: 0, width: target.width, height: target.height))
        return context.makeImage()
    }

    /// Encodes `image` as JPEG bytes with compression quality clamped to `0.0...1.0`.
    public static func encodeJPEG(image: CGImage, quality: Double) -> Data? {
        guard image.width > 0, image.height > 0 else { return nil }
        let clampedQuality = min(max(quality, 0.0), 1.0)
        let mutableData = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(
            mutableData,
            UTType.jpeg.identifier as CFString,
            1,
            nil
        ) else {
            return nil
        }

        let options: [CFString: Any] = [
            kCGImageDestinationLossyCompressionQuality: clampedQuality
        ]
        CGImageDestinationAddImage(destination, image, options as CFDictionary)
        guard CGImageDestinationFinalize(destination) else {
            return nil
        }
        return mutableData as Data
    }

    /// Produces a grayscale downsampled buffer of `sampleSize * sampleSize` bytes for frame diffing.
    public static func computeFingerprint(image: CGImage, sampleSize: Int = 64) -> [UInt8] {
        let size = max(1, sampleSize)
        var buffer = [UInt8](repeating: 0, count: size * size)
        guard image.width > 0, image.height > 0 else { return buffer }

        let colorSpace = CGColorSpaceCreateDeviceGray()
        buffer.withUnsafeMutableBytes { rawBuffer in
            guard let baseAddress = rawBuffer.baseAddress,
                  let context = CGContext(
                      data: baseAddress,
                      width: size,
                      height: size,
                      bitsPerComponent: 8,
                      bytesPerRow: size,
                      space: colorSpace,
                      bitmapInfo: CGImageAlphaInfo.none.rawValue
                  ) else {
                return
            }
            context.interpolationQuality = .medium
            context.draw(image, in: CGRect(x: 0, y: 0, width: size, height: size))
        }
        return buffer
    }

    /// Mean absolute pixel difference normalized to `0.0...1.0`. Returns `1.0` if buffer lengths differ.
    public static func meanNormalizedDifference(_ a: [UInt8], _ b: [UInt8]) -> Double {
        if a.isEmpty && b.isEmpty {
            return 0.0
        }
        guard a.count == b.count, !a.isEmpty else {
            return 1.0
        }

        var totalDiff: UInt64 = 0
        for index in a.indices {
            totalDiff &+= UInt64(abs(Int(a[index]) - Int(b[index])))
        }
        return Double(totalDiff) / (Double(a.count) * 255.0)
    }

    /// Computes a deterministic 64-bit FNV-1a hash of `data`.
    public static func fnv1aHash(_ data: Data) -> UInt64 {
        var hash: UInt64 = 0xcbf29ce484222325
        let prime: UInt64 = 0x00000100000001b3
        for byte in data {
            hash ^= UInt64(byte)
            hash = hash &* prime
        }
        return hash
    }

    /// Resizes, JPEG-encodes, hashes, and fingerprints a frame in a single call.
    public static func encode(
        image: CGImage,
        config: FrameEncoderConfig = .init(),
        now: Date = .init()
    ) throws -> (frame: EncodedFrame, fingerprint: [UInt8]) {
        guard image.width > 0, image.height > 0 else {
            throw FrameEncoderError.invalidImageDimensions(width: image.width, height: image.height)
        }
        guard let resized = resize(image: image, maxLongEdge: config.maxLongEdge) else {
            throw FrameEncoderError.resizeFailed
        }
        guard let jpegData = encodeJPEG(image: resized, quality: config.jpegQuality) else {
            throw FrameEncoderError.jpegEncodingFailed
        }

        let fingerprint = computeFingerprint(image: resized, sampleSize: config.diffSampleSize)
        let hash = fnv1aHash(jpegData)
        let frame = EncodedFrame(
            jpegData: jpegData,
            width: resized.width,
            height: resized.height,
            contentHash: hash,
            timestamp: now
        )
        return (frame: frame, fingerprint: fingerprint)
    }

    private static func roundDownToEvenOrOne(_ value: Double) -> Int {
        let rounded = Int(value.rounded())
        if rounded <= 1 {
            return 1
        }
        return (rounded % 2 == 0) ? rounded : (rounded - 1)
    }
}

/// Enforces minimum send interval (1 FPS cap) and suppresses visually unchanged frames.
public struct FrameSendGate: Sendable {
    public private(set) var lastSentTime: Date?
    public private(set) var lastFingerprint: [UInt8]?
    public private(set) var forceNextFrame: Bool

    public init(
        lastSentTime: Date? = nil,
        lastFingerprint: [UInt8]? = nil,
        forceNextFrame: Bool = false
    ) {
        self.lastSentTime = lastSentTime
        self.lastFingerprint = lastFingerprint
        self.forceNextFrame = forceNextFrame
    }

    /// Forces the next eligible frame (once the minimum interval has elapsed) to bypass duplicate suppression.
    public mutating func markActionCompleted() {
        forceNextFrame = true
    }

    /// Clears recorded send state so the next frame is sent immediately.
    public mutating func reset() {
        lastSentTime = nil
        lastFingerprint = nil
        forceNextFrame = false
    }

    /// Returns true if the frame should be transmitted, updating internal state when allowed.
    public mutating func shouldSend(
        fingerprint: [UInt8],
        now: Date,
        config: FrameEncoderConfig
    ) -> Bool {
        if let lastSentTime, now.timeIntervalSince(lastSentTime) < config.minIntervalSeconds {
            return false
        }

        if !forceNextFrame, let lastFingerprint {
            let difference = FrameEncoder.meanNormalizedDifference(lastFingerprint, fingerprint)
            if difference < config.diffThreshold {
                return false
            }
        }

        lastSentTime = now
        lastFingerprint = fingerprint
        forceNextFrame = false
        return true
    }
}
