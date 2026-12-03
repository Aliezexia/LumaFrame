import Foundation

public enum ClippingWarning: String, Codable, Sendable { case highlights, shadows }

/// Rendered-frame clipping, not a prediction of film latitude.
public struct ClippingAssessment: Equatable, Codable, Sendable {
    // Development initial values; physical-device verification is still required.
    public static let highlightChannelThreshold: UInt8 = 250
    public static let shadowChannelThreshold: UInt8 = 5
    public let warningFraction: Double
    public let highlightFraction: Double
    public let shadowFraction: Double
    public static let none = ClippingAssessment(highlightFraction: 0, shadowFraction: 0)

    public init(highlightFraction: Double, shadowFraction: Double, warningFraction: Double = 0.05) {
        self.warningFraction = warningFraction.isFinite ? min(1, max(0, warningFraction)) : 0.05
        self.highlightFraction = highlightFraction.isFinite ? min(1, max(0, highlightFraction)) : 0
        self.shadowFraction = shadowFraction.isFinite ? min(1, max(0, shadowFraction)) : 0
    }

    public var warning: ClippingWarning? {
        guard max(highlightFraction, shadowFraction) >= warningFraction else { return nil }
        return highlightFraction >= shadowFraction ? .highlights : .shadows
    }

    public static func assess(highlights: [Double], shadows: [Double], columns: Int, rows: Int,
                              mode: MeteringMode, point: MeteringPoint = .center,
                              aspectRatio: Double) -> ClippingAssessment? {
        func fraction(_ values: [Double]) -> Double? {
            guard values.allSatisfy({ $0.isFinite && (0...1).contains($0) }) else { return nil }
            // Affine encoding avoids the luminance floor and reuses exactly the
            // existing matrix/Gaussian/disk weights without altering correction().
            guard let ev = SpatialMetering.correction(luminances: values.map { 0.5 + 0.5 * $0 },
                columns: columns, rows: rows, mode: mode, point: point, aspectRatio: aspectRatio) else { return nil }
            return min(1, max(0, 0.36 * pow(2, ev) - 1))
        }
        guard let high = fraction(highlights), let low = fraction(shadows) else { return nil }
        // Development initial thresholds by spatial scope; 待真机验证.
        let threshold: Double
        switch mode {
        case .spot: threshold = 0.05
        case .centerWeighted: threshold = 0.10
        case .matrix: threshold = 0.15
        }
        return ClippingAssessment(highlightFraction: high, shadowFraction: low, warningFraction: threshold)
    }
}
