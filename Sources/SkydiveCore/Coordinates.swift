import CoreGraphics

/// Physical and logical geometry of a macOS display.
public struct DisplayGeometry: Sendable, Equatable {
    /// Display bounds in global display points (may have a non-zero origin for secondary displays).
    public let bounds: CGRect
    /// Native backing pixel width of the display.
    public let pixelWidth: Int
    /// Native backing pixel height of the display.
    public let pixelHeight: Int
    /// Backing scale factor (e.g., 2.0 for Retina, 1.0 for standard DPI).
    public let scaleFactor: Double

    public init(bounds: CGRect, pixelWidth: Int, pixelHeight: Int, scaleFactor: Double) {
        self.bounds = bounds
        self.pixelWidth = pixelWidth
        self.pixelHeight = pixelHeight
        self.scaleFactor = scaleFactor
    }
}

/// A 2D point in the model's normalized `0...1000` coordinate space.
public struct NormalizedPoint: Sendable, Equatable {
    public let x: Int
    public let y: Int

    public init(x: Int, y: Int) {
        self.x = x
        self.y = y
    }
}

/// Pure coordinate transformations between normalized `0...1000` space,
/// global macOS display points, and captured frame pixel coordinates.
public enum CoordinateMapper {
    /// Clamps a normalized coordinate value into `0...1000`.
    public static func clamp(_ value: Int) -> Int {
        min(max(value, 0), 1000)
    }

    /// Maps a normalized `0...1000` point (clamped) linearly onto `geometry.bounds`.
    /// `0` maps to `minX`/`minY` and `1000` maps to `maxX`/`maxY`.
    public static func toDisplayPoint(_ point: NormalizedPoint, in geometry: DisplayGeometry) -> CGPoint {
        let clampedX = clamp(point.x)
        let clampedY = clamp(point.y)
        let rawX = geometry.bounds.minX + (Double(clampedX) / 1000.0) * geometry.bounds.width
        let rawY = geometry.bounds.minY + (Double(clampedY) / 1000.0) * geometry.bounds.height
        return CGPoint(
            x: min(max(rawX, geometry.bounds.minX), geometry.bounds.maxX),
            y: min(max(rawY, geometry.bounds.minY), geometry.bounds.maxY)
        )
    }

    /// Inverse-maps a global display point in `geometry.bounds` back to a clamped normalized `0...1000` point.
    public static func toNormalizedPoint(_ displayPoint: CGPoint, in geometry: DisplayGeometry) -> NormalizedPoint {
        let normX: Int
        if geometry.bounds.width > 0 {
            let scaled = ((displayPoint.x - geometry.bounds.minX) / geometry.bounds.width) * 1000.0
            normX = clamp(Int(scaled.rounded()))
        } else {
            normX = 0
        }

        let normY: Int
        if geometry.bounds.height > 0 {
            let scaled = ((displayPoint.y - geometry.bounds.minY) / geometry.bounds.height) * 1000.0
            normY = clamp(Int(scaled.rounded()))
        } else {
            normY = 0
        }

        return NormalizedPoint(x: normX, y: normY)
    }

    /// Maps a normalized `0...1000` point (clamped) onto pixel coordinates of a captured frame.
    public static func toFramePixel(_ point: NormalizedPoint, frameWidth: Int, frameHeight: Int) -> CGPoint {
        let clampedX = clamp(point.x)
        let clampedY = clamp(point.y)
        let safeWidth = max(0, frameWidth)
        let safeHeight = max(0, frameHeight)
        return CGPoint(
            x: (Double(clampedX) / 1000.0) * Double(safeWidth),
            y: (Double(clampedY) / 1000.0) * Double(safeHeight)
        )
    }
}
