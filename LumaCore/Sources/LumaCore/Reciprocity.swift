import Foundation

/// HARMAN Film Reciprocity Failure Compensation, Dec 2023.
public enum ReciprocityProfile: String, CaseIterable, Codable, Sendable {
    // Declaration order is the picker order: none, ILFORD by box speed, Kentmere, custom last.
    // Raw values are persisted and must stay unchanged.
    case none
    case ilfordPanF, ilfordOrtho, ilfordDelta100, ilfordFP4, ilfordSFX
    case ilfordHP5, ilfordDelta400, ilfordXP2, ilfordDelta3200
    case kentmere100, kentmere400
    case custom
    public var title: String {
        switch self {
        case .none: return "不修正"
        case .ilfordHP5: return "ILFORD HP5 PLUS"
        case .ilfordFP4: return "ILFORD FP4 PLUS"
        case .custom: return "自定义指数"
        case .ilfordSFX: return "ILFORD SFX 200"
        case .ilfordPanF: return "ILFORD PAN F PLUS"
        case .ilfordDelta100: return "ILFORD DELTA 100"
        case .ilfordDelta400: return "ILFORD DELTA 400"
        case .ilfordDelta3200: return "ILFORD DELTA 3200"
        case .ilfordXP2: return "ILFORD XP2 SUPER"
        case .ilfordOrtho: return "ILFORD ORTHO PLUS"
        case .kentmere100: return "KENTMERE PAN 100"
        case .kentmere400: return "KENTMERE PAN 400"
        }
    }
    public var manufacturerExponent: Double? {
        switch self {
        case .none, .custom: return nil
        case .ilfordSFX: return 1.43
        case .ilfordPanF, .ilfordDelta3200: return 1.33
        case .ilfordDelta100, .ilfordFP4, .kentmere100: return 1.26
        case .ilfordDelta400: return 1.41
        case .ilfordHP5, .ilfordXP2: return 1.31
        case .ilfordOrtho: return 1.25
        case .kentmere400: return 1.30
        }
    }
    public func correct(seconds: Double, customExponent: Double = 1.3) -> ReciprocityResult? {
        // ILFORD: no adjustment at 1 second or shorter.
        guard self != .none, seconds.isFinite, seconds > 1 else { return nil }
        let exponent = manufacturerExponent ?? customExponent
        guard exponent.isFinite, (1...2).contains(exponent) else { return nil }
        let corrected = pow(seconds, exponent)
        guard corrected.isFinite else { return nil }
        return ReciprocityResult(meteredSeconds: seconds, correctedSeconds: corrected,
            note: self == .custom ? "自定义估算，请实拍验证" : "厂商未提供适用上限；极长曝光需实拍验证")
    }
}

public struct ReciprocityResult: Equatable, Sendable {
    public let meteredSeconds: Double
    public let correctedSeconds: Double
    public let note: String
}
