import Foundation

/// 相對於相機：near 是靠近手機的半場。
public enum CourtSide: String, Codable, Sendable {
    case near, far
    public var other: CourtSide { self == .near ? .far : .near }
    /// 世界座標 y 的正負號。
    public var sign: Double { self == .near ? -1 : 1 }
    public init(y: Double) { self = y < 0 ? .near : .far }
}

/// 球場座標（公尺）：原點為網子中央地面，x 向右、y 遠離相機、z 向上。
/// 尺寸依 ITF 規則量到線的外緣；中央發球線則以線中心為準。
public enum Court {
    public static let halfLength = 11.885
    public static let singlesHalfWidth = 4.115
    public static let doublesHalfWidth = 5.485
    public static let serviceLine = 6.40
    public static let lineWidth = 0.05
    public static let netCenterHeight = 0.914
    public static let netPostHeight = 1.07
    public static let ballRadius = 0.033
    /// 球落地壓扁後，接觸面的半徑約 3 公分；擦到線就算界內。
    public static let contactRadius = 0.03

    public static func halfWidth(_ format: MatchFormat) -> Double {
        format == .singles ? singlesHalfWidth : doublesHalfWidth
    }

    /// 供畫面疊圖與自動貼線使用的線段（線的外緣）。
    public struct Line: Sendable {
        public let from: Vec2, to: Vec2
        /// 從外緣指向線中心的單位方向；中央線為零。
        public let inward: Vec2
    }

    public static let lines: [Line] = {
        let L = halfLength, S = singlesHalfWidth, D = doublesHalfWidth, V = serviceLine
        var r: [Line] = []
        for s in [-1.0, 1.0] {
            r.append(Line(from: Vec2(-D, s * L), to: Vec2(D, s * L), inward: Vec2(0, -s)))
            r.append(Line(from: Vec2(-S, s * V), to: Vec2(S, s * V), inward: Vec2(0, -s)))
            r.append(Line(from: Vec2(s * D, -L), to: Vec2(s * D, L), inward: Vec2(-s, 0)))
            r.append(Line(from: Vec2(s * S, -L), to: Vec2(s * S, L), inward: Vec2(-s, 0)))
        }
        r.append(Line(from: Vec2(0, -V), to: Vec2(0, V), inward: Vec2(0, 0)))
        return r
    }()
}

/// 校正時可拖曳對齊的地面參考點。
public enum CourtLandmark: String, Codable, CaseIterable, Identifiable, Sendable {
    case farBaselineLeft, farBaselineRight
    case farServiceLeft, farServiceT, farServiceRight
    case nearServiceLeft, nearServiceT, nearServiceRight
    case nearBaselineLeft, nearBaselineRight

    public var id: String { rawValue }

    /// 底線角落為雙打線外緣；發球線端點為單打線外緣。
    public var position: Vec2 {
        let L = Court.halfLength, S = Court.singlesHalfWidth, D = Court.doublesHalfWidth, V = Court.serviceLine
        switch self {
        case .farBaselineLeft: return Vec2(-D, L)
        case .farBaselineRight: return Vec2(D, L)
        case .farServiceLeft: return Vec2(-S, V)
        case .farServiceT: return Vec2(0, V)
        case .farServiceRight: return Vec2(S, V)
        case .nearServiceLeft: return Vec2(-S, -V)
        case .nearServiceT: return Vec2(0, -V)
        case .nearServiceRight: return Vec2(S, -V)
        case .nearBaselineLeft: return Vec2(-D, -L)
        case .nearBaselineRight: return Vec2(D, -L)
        }
    }

    /// 手機架在底線後方時，這四點幾乎一定都在畫面內。
    public static let required: [CourtLandmark] = [.farBaselineLeft, .farBaselineRight, .nearServiceLeft, .nearServiceRight]
}

/// 合法落點的矩形範圍。
public struct CourtRegion: Equatable, Sendable {
    public var minX: Double, maxX: Double, minY: Double, maxY: Double

    public static func half(_ side: CourtSide, _ format: MatchFormat) -> CourtRegion {
        let w = Court.halfWidth(format), l = Court.halfLength
        return side == .near
            ? CourtRegion(minX: -w, maxX: w, minY: -l, maxY: 0)
            : CourtRegion(minX: -w, maxX: w, minY: 0, maxY: l)
    }

    /// 從 server 半場發球時，對角的發球區（含中央線半寬）。
    public static func serviceBox(server: CourtSide, court: ServeCourt) -> CourtRegion {
        // 近端右半區（deuce）發球 → 落在遠端的畫面左側；遠端發球則相反。
        let left = (server == .near) == (court == .deuce)
        let w = Court.singlesHalfWidth, c = Court.lineWidth / 2, v = Court.serviceLine
        let y = server == .near ? (0.0, v) : (-v, 0.0)
        return CourtRegion(minX: left ? -w : -c, maxX: left ? c : w, minY: y.0, maxY: y.1)
    }
}

public enum LineVerdict: String, Codable, Sendable { case `in`, out, uncertain }

public struct LineCall: Equatable, Sendable {
    public var position: Vec2
    public var time: Double
    public var verdict: LineVerdict
    /// 界內機率 0…1。
    public var probabilityIn: Double
    /// 與最近界線的距離（公尺），正值為界內。
    public var margin: Double
    public var sigma: Vec2

    /// 不確定時的最佳猜測。
    public var bestGuessIn: Bool { probabilityIn >= 0.5 }
}

public struct LineJudge: Sendable {
    /// 高於此機率才直接判定，否則回報 uncertain。
    public var confidence = 0.88
    public init() {}

    public func judge(_ p: Vec2, sigma: Vec2, time: Double, region r: CourtRegion) -> LineCall {
        let c = Court.contactRadius
        let sx = max(sigma.x, 1e-4), sy = max(sigma.y, 1e-4)
        let edges = [(p.x - r.minX + c, sx), (r.maxX - p.x + c, sx), (p.y - r.minY + c, sy), (r.maxY - p.y + c, sy)]
        let prob = edges.reduce(1.0) { $0 * 0.5 * erfc(-$1.0 / ($1.1 * 2.0.squareRoot())) }
        let verdict: LineVerdict = prob >= confidence ? .in : prob <= 1 - confidence ? .out : .uncertain
        return LineCall(position: p, time: time, verdict: verdict, probabilityIn: prob,
                        margin: edges.map(\.0).min()!, sigma: Vec2(sx, sy))
    }
}
