import CoreGraphics
import Foundation
import Testing
@testable import SkydiveCore

@Suite("FrameEncoder")
struct FrameEncoderTests {
    private func makeTestImage(width: Int, height: Int, topColor: (UInt8, UInt8, UInt8), bottomColor: (UInt8, UInt8, UInt8)) throws -> CGImage {
        let bytesPerRow = width * 4
        var pixels = [UInt8](repeating: 255, count: bytesPerRow * height)
        for y in 0..<height {
            let t = height > 1 ? Double(y) / Double(height - 1) : 0.0
            let r = UInt8((Double(topColor.0) * (1.0 - t) + Double(bottomColor.0) * t).rounded())
            let g = UInt8((Double(topColor.1) * (1.0 - t) + Double(bottomColor.1) * t).rounded())
            let b = UInt8((Double(topColor.2) * (1.0 - t) + Double(bottomColor.2) * t).rounded())
            let rowStart = y * bytesPerRow
            for x in 0..<width {
                let offset = rowStart + x * 4
                pixels[offset] = r
                pixels[offset + 1] = g
                pixels[offset + 2] = b
                pixels[offset + 3] = 255
            }
        }

        let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        let data = Data(pixels)
        let provider = try #require(CGDataProvider(data: data as CFData))
        let image = CGImage(
            width: width,
            height: height,
            bitsPerComponent: 8,
            bitsPerPixel: 32,
            bytesPerRow: bytesPerRow,
            space: colorSpace,
            bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue),
            provider: provider,
            decode: nil,
            shouldInterpolate: true,
            intent: .defaultIntent
        )
        return try #require(image)
    }

    @Test("Target size preserves aspect ratio, rounds scaled dimensions even, and never upscales")
    func targetSizeMath() {
        let landscape = FrameEncoder.targetSize(width: 2560, height: 1600, maxLongEdge: 1280)
        #expect(landscape.width == 1280)
        #expect(landscape.height == 800)

        let fhd = FrameEncoder.targetSize(width: 1920, height: 1080, maxLongEdge: 1280)
        #expect(fhd.width == 1280)
        #expect(fhd.height == 720)

        let portrait = FrameEncoder.targetSize(width: 1080, height: 1920, maxLongEdge: 1280)
        #expect(portrait.width == 720)
        #expect(portrait.height == 1280)

        let oddScaled = FrameEncoder.targetSize(width: 2560, height: 1441, maxLongEdge: 1280)
        #expect(oddScaled.width == 1280)
        #expect(oddScaled.height % 2 == 0)
        #expect(oddScaled.height == 720)

        let small = FrameEncoder.targetSize(width: 640, height: 480, maxLongEdge: 1280)
        #expect(small.width == 640)
        #expect(small.height == 480)

        let smallOdd = FrameEncoder.targetSize(width: 301, height: 201, maxLongEdge: 1280)
        #expect(smallOdd.width == 301)
        #expect(smallOdd.height == 201)

        let extreme = FrameEncoder.targetSize(width: 10_000, height: 1, maxLongEdge: 1280)
        #expect(extreme.width == 1280)
        #expect(extreme.height >= 1)
    }

    @Test("Resizes synthetic 2560x1600 image and encodes JPEG within size budget")
    func resizeAndEncodeJPEG() throws {
        let image = try makeTestImage(
            width: 2560,
            height: 1600,
            topColor: (20, 80, 200),
            bottomColor: (230, 140, 40)
        )
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let config = FrameEncoderConfig()
        let result = try FrameEncoder.encode(image: image, config: config, now: now)

        #expect(result.frame.width == 1280)
        #expect(result.frame.height == 800)
        #expect(result.frame.timestamp == now)
        #expect(result.frame.jpegData.count > 0)
        #expect(result.frame.jpegData.count < 500_000)
        #expect(result.fingerprint.count == config.diffSampleSize * config.diffSampleSize)
        #expect(result.frame.contentHash == FrameEncoder.fnv1aHash(result.frame.jpegData))

        // JPEG magic bytes FF D8 FF
        let bytes = Array(result.frame.jpegData.prefix(3))
        #expect(bytes == [0xFF, 0xD8, 0xFF])
    }

    @Test("Detects identical and changed frames via grayscale fingerprint difference")
    func frameFingerprintDiff() throws {
        let frameA = try makeTestImage(width: 320, height: 200, topColor: (10, 10, 10), bottomColor: (10, 10, 10))
        let frameACopy = try makeTestImage(width: 320, height: 200, topColor: (10, 10, 10), bottomColor: (10, 10, 10))
        let frameB = try makeTestImage(width: 320, height: 200, topColor: (240, 240, 240), bottomColor: (240, 240, 240))

        let fpA = FrameEncoder.computeFingerprint(image: frameA, sampleSize: 64)
        let fpACopy = FrameEncoder.computeFingerprint(image: frameACopy, sampleSize: 64)
        let fpB = FrameEncoder.computeFingerprint(image: frameB, sampleSize: 64)

        #expect(FrameEncoder.meanNormalizedDifference(fpA, fpACopy) == 0.0)
        #expect(FrameEncoder.meanNormalizedDifference(fpA, fpB) > 0.8)
        #expect(FrameEncoder.meanNormalizedDifference(fpA, [0, 1, 2]) == 1.0)
    }

    @Test("FrameSendGate enforces 1 FPS cap, skips duplicates, and honors markActionCompleted")
    func sendGateThrottlingAndForceNext() {
        let config = FrameEncoderConfig(minIntervalSeconds: 1.0, diffThreshold: 0.008)
        let t0 = Date(timeIntervalSinceReferenceDate: 100.0)
        let fpSame = [UInt8](repeating: 40, count: 64 * 64)
        let fpChanged = [UInt8](repeating: 200, count: 64 * 64)

        var gate = FrameSendGate()
        // First frame always sends
        #expect(gate.shouldSend(fingerprint: fpSame, now: t0, config: config) == true)
        // Within 1s even a changed frame is throttled
        #expect(gate.shouldSend(fingerprint: fpChanged, now: t0.addingTimeInterval(0.5), config: config) == false)
        // At 1s an identical frame is skipped
        #expect(gate.shouldSend(fingerprint: fpSame, now: t0.addingTimeInterval(1.0), config: config) == false)
        // At 1s a changed frame is allowed
        #expect(gate.shouldSend(fingerprint: fpChanged, now: t0.addingTimeInterval(1.0), config: config) == true)

        // Mark action completed: still respects 1s spacing
        gate.markActionCompleted()
        #expect(gate.forceNextFrame == true)
        #expect(gate.shouldSend(fingerprint: fpChanged, now: t0.addingTimeInterval(1.5), config: config) == false)
        #expect(gate.forceNextFrame == true)

        // Once 1s has passed, identical frame bypasses diff check and clears forceNextFrame
        #expect(gate.shouldSend(fingerprint: fpChanged, now: t0.addingTimeInterval(2.0), config: config) == true)
        #expect(gate.forceNextFrame == false)

        // Following identical frame after 1s is suppressed again
        #expect(gate.shouldSend(fingerprint: fpChanged, now: t0.addingTimeInterval(3.0), config: config) == false)

        // Reset restores immediate send
        gate.reset()
        #expect(gate.shouldSend(fingerprint: fpChanged, now: t0.addingTimeInterval(3.1), config: config) == true)
    }

    @Test("FNV-1a hash is deterministic and sensitive to changes")
    func fnv1aHashDeterminism() {
        let h1 = FrameEncoder.fnv1aHash(Data("skydive".utf8))
        let h2 = FrameEncoder.fnv1aHash(Data("skydive".utf8))
        let h3 = FrameEncoder.fnv1aHash(Data("skydive!".utf8))
        #expect(h1 == h2)
        #expect(h1 != h3)
    }
}
