import CoreGraphics
import Testing
@testable import SkydiveCore

@Suite("CoordinateMapper Tests")
struct CoordinatesTests {
    private let retinaPrimary = DisplayGeometry(
        bounds: CGRect(x: 0, y: 0, width: 1512, height: 982),
        pixelWidth: 3024,
        pixelHeight: 1964,
        scaleFactor: 2.0
    )

    private let nonRetinaDisplay = DisplayGeometry(
        bounds: CGRect(x: 0, y: 0, width: 1920, height: 1080),
        pixelWidth: 1920,
        pixelHeight: 1080,
        scaleFactor: 1.0
    )

    private let offsetSecondary = DisplayGeometry(
        bounds: CGRect(x: 1512, y: -200, width: 2560, height: 1440),
        pixelWidth: 5120,
        pixelHeight: 2880,
        scaleFactor: 2.0
    )

    @Test("Clamp keeps values within 0...1000")
    func clampBounds() {
        #expect(CoordinateMapper.clamp(-500) == 0)
        #expect(CoordinateMapper.clamp(0) == 0)
        #expect(CoordinateMapper.clamp(500) == 500)
        #expect(CoordinateMapper.clamp(1000) == 1000)
        #expect(CoordinateMapper.clamp(2500) == 1000)
    }

    @Test("Corners and center map accurately on Retina 2x display")
    func cornersAndCenterRetina() {
        #expect(CoordinateMapper.toDisplayPoint(NormalizedPoint(x: 0, y: 0), in: retinaPrimary) == CGPoint(x: 0, y: 0))
        #expect(CoordinateMapper.toDisplayPoint(NormalizedPoint(x: 1000, y: 1000), in: retinaPrimary) == CGPoint(x: 1512, y: 982))
        #expect(CoordinateMapper.toDisplayPoint(NormalizedPoint(x: 1000, y: 0), in: retinaPrimary) == CGPoint(x: 1512, y: 0))
        #expect(CoordinateMapper.toDisplayPoint(NormalizedPoint(x: 0, y: 1000), in: retinaPrimary) == CGPoint(x: 0, y: 982))
        #expect(CoordinateMapper.toDisplayPoint(NormalizedPoint(x: 500, y: 500), in: retinaPrimary) == CGPoint(x: 756, y: 491))
    }

    @Test("Corners and center map accurately on non-Retina 1x display")
    func cornersAndCenterNonRetina() {
        #expect(CoordinateMapper.toDisplayPoint(NormalizedPoint(x: 0, y: 0), in: nonRetinaDisplay) == CGPoint(x: 0, y: 0))
        #expect(CoordinateMapper.toDisplayPoint(NormalizedPoint(x: 1000, y: 1000), in: nonRetinaDisplay) == CGPoint(x: 1920, y: 1080))
        #expect(CoordinateMapper.toDisplayPoint(NormalizedPoint(x: 500, y: 500), in: nonRetinaDisplay) == CGPoint(x: 960, y: 540))
    }

    @Test("Negative and >1000 coordinates clamp to display bounds")
    func outOfRangeClamping() {
        let low = CoordinateMapper.toDisplayPoint(NormalizedPoint(x: -50, y: -1), in: retinaPrimary)
        #expect(low == CGPoint(x: 0, y: 0))

        let high = CoordinateMapper.toDisplayPoint(NormalizedPoint(x: 1001, y: 9999), in: retinaPrimary)
        #expect(high == CGPoint(x: 1512, y: 982))
    }

    @Test("Non-zero origin secondary display maps and inverse-maps accurately")
    func nonZeroOriginMapping() {
        let topLeft = CoordinateMapper.toDisplayPoint(NormalizedPoint(x: 0, y: 0), in: offsetSecondary)
        #expect(topLeft == CGPoint(x: 1512, y: -200))

        let bottomRight = CoordinateMapper.toDisplayPoint(NormalizedPoint(x: 1000, y: 1000), in: offsetSecondary)
        #expect(bottomRight == CGPoint(x: 1512 + 2560, y: -200 + 1440))

        let center = CoordinateMapper.toDisplayPoint(NormalizedPoint(x: 500, y: 500), in: offsetSecondary)
        #expect(center == CGPoint(x: 1512 + 1280, y: -200 + 720))
    }

    @Test("Round-trip inverse mapping preserves normalized coordinates")
    func roundTripInverse() {
        let samples = [
            NormalizedPoint(x: 0, y: 0),
            NormalizedPoint(x: 1000, y: 1000),
            NormalizedPoint(x: 500, y: 500),
            NormalizedPoint(x: 123, y: 876),
            NormalizedPoint(x: 999, y: 1)
        ]

        for geometry in [retinaPrimary, nonRetinaDisplay, offsetSecondary] {
            for point in samples {
                let displayPt = CoordinateMapper.toDisplayPoint(point, in: geometry)
                let roundTripped = CoordinateMapper.toNormalizedPoint(displayPt, in: geometry)
                #expect(roundTripped == point)
            }
        }
    }

    @Test("Inverse mapping clamps points outside display bounds")
    func inverseClamping() {
        let below = CoordinateMapper.toNormalizedPoint(CGPoint(x: 1000, y: -500), in: offsetSecondary)
        #expect(below == NormalizedPoint(x: 0, y: 0))

        let above = CoordinateMapper.toNormalizedPoint(CGPoint(x: 9999, y: 9999), in: offsetSecondary)
        #expect(above == NormalizedPoint(x: 1000, y: 1000))
    }

    @Test("Frame pixel mapping respects frame dimensions and clamping")
    func framePixelMapping() {
        #expect(CoordinateMapper.toFramePixel(NormalizedPoint(x: 0, y: 0), frameWidth: 1280, frameHeight: 800) == CGPoint(x: 0, y: 0))
        #expect(CoordinateMapper.toFramePixel(NormalizedPoint(x: 500, y: 250), frameWidth: 1280, frameHeight: 800) == CGPoint(x: 640, y: 200))
        #expect(CoordinateMapper.toFramePixel(NormalizedPoint(x: 1500, y: -20), frameWidth: 1280, frameHeight: 800) == CGPoint(x: 1280, y: 0))
    }
}
