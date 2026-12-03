import Foundation

/// Evidence behind one locked reading, for side-by-side comparison with a reference meter.
/// EV values exclude lens calibration and ND filter unless the name says otherwise.
struct MeteringDiagnostics: Equatable, Sendable {
    enum Source: String, Sendable {
        case frameMetadata, deviceFallback, demo

        var title: String {
            switch self {
            case .frameMetadata: return "帧元数据"
            case .deviceFallback: return "设备当前值"
            case .demo: return "演示数据"
            }
        }
    }

    /// The auto-exposure range end that was reached while the reading was taken.
    enum ExposureLimit: String, Sendable {
        case dark, bright

        var title: String { self == .dark ? "暗光上限" : "强光下限" }
    }

    var source: Source
    var aperture: Double
    var exposureSeconds: Double
    var iso: Double
    /// log2(N²/t) − log2(ISO/100) of the last frame used.
    var cameraEV100: Double
    /// SpatialMetering.correction of the last frame used.
    var spatialCorrection: Double
    /// Median scene EV100 (camera + spatial) of all fused frames, before calibration.
    var sceneEV100: Double
    var sampleCount: Int
    /// max − min of the fused scene EV100 samples.
    var sampleSpread: Double
    var targetOffset: Double
    /// AE target bias in effect for the last frame; nonzero only for a protection re-meter.
    var targetBias: Double
    var exposureLimit: ExposureLimit?
    /// True when iOS 26 exposureRectOfInterest restricted AE to the spot circle.
    var usesExposureRect: Bool
    var calibrationEV: Double
}

enum ReadingNote: String, CaseIterable, Sendable {
    /// AE reached its dark limit or the metered area was very dark; the reading is less reliable.
    case lowLight
    /// Highlights clipped at the first exposure; the reading comes from a darker re-meter.
    case highlightRemetered
    /// Shadows clipped at the first exposure; the reading comes from a brighter re-meter.
    case shadowRemetered

    var title: String {
        switch self {
        case .lowLight: return "暗光，读数仅供参考"
        case .highlightRemetered: return "高光截断，已降低曝光重测"
        case .shadowRemetered: return "暗部截断，已提高曝光重测"
        }
    }
}
