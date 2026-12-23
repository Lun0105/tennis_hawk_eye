import Foundation

/// 針孔相機：由球場參考點求出焦距與姿態。鏡頭畸變由 iOS 先行校正。
public struct CameraModel: Equatable, Sendable {
    public private(set) var focal: Double
    public let width: Double, height: Double
    /// 旋轉矩陣的三列（相機座標：x 右、y 下、z 前）。
    private var r0: Vec3, r1: Vec3, r2: Vec3
    private var t: Vec3
    /// 校正點的重投影誤差（像素）。
    public private(set) var calibrationError: Double = 0
    /// 7 個姿態參數的共變異數（列優先），用來推算任一地面點的校正不確定度。
    private var poseCovariance: [Double] = []

    public struct Correspondence: Sendable {
        public var world: Vec2, image: Vec2
        /// 有值時只約束這個方向：世界點落在通過 image、以此為法線的影像直線上即可。
        public var normal: Vec2?
        public var weight: Double
        public init(world: Vec2, image: Vec2, normal: Vec2? = nil, weight: Double = 1) {
            self.world = world; self.image = image; self.normal = normal; self.weight = weight
        }
    }

    public enum CalibrationError: Error, Equatable {
        case notEnoughPoints, degenerate, implausible
    }

    /// 相機在球場座標中的位置。
    public var position: Vec3 { (r0 * t.x + r1 * t.y + r2 * t.z) * -1 }

    /// 投影矩陣的三列，(向量, 常數)。
    var rows: [(Vec3, Double)] {
        let cx = width / 2, cy = height / 2
        return [(r0 * focal + r2 * cx, focal * t.x + cx * t.z),
                (r1 * focal + r2 * cy, focal * t.y + cy * t.z),
                (r2, t.z)]
    }

    public func depth(_ p: Vec3) -> Double { r2.dot(p) + t.z }

    /// 投影到影像；位於相機後方則為 nil。
    public func project(_ p: Vec3) -> Vec2? {
        let z = depth(p)
        guard z > 0.05 else { return nil }
        return Vec2(focal * (r0.dot(p) + t.x) / z + width / 2, focal * (r1.dot(p) + t.y) / z + height / 2)
    }

    /// 影像點對應到高度 z 平面上的位置；在地平線以上則為 nil。
    public func groundPoint(_ p: Vec2, z: Double = 0) -> Vec2? {
        let a = (p.x - width / 2) / focal, b = (p.y - height / 2) / focal
        let dir = r0 * a + r1 * b + r2
        let c = position
        guard dir.z < -1e-6 else { return nil }
        let s = (z - c.z) / dir.z
        guard s > 0 else { return nil }
        return Vec2(c.x + dir.x * s, c.y + dir.y * s)
    }

    /// 影像點對應的視線方向（單位向量，球場座標）。
    func ray(_ p: Vec2) -> Vec3 {
        let d = r0 * ((p.x - width / 2) / focal) + r1 * ((p.y - height / 2) / focal) + r2
        return d * (1 / d.length)
    }

    /// 球在該位置的影像直徑（像素）。
    public func ballDiameter(at p: Vec3) -> Double {
        focal * 2 * Court.ballRadius / max(depth(p), 0.5)
    }

    // MARK: 校正

    /// - knownFocal: 相機回報的焦距（像素）；匯入影片時未知可傳 nil，改由球場比例推算。
    /// - pointSigma: 對點的像素誤差；手動約 1–2，自動貼線後約 0.3。
    public init(points: [Correspondence], width: Double, height: Double, knownFocal: Double? = nil,
                pointSigma: Double = 1) throws {
        guard points.count >= 4 else { throw CalibrationError.notEnoughPoints }
        guard let h = Self.homography(points, width, height) else { throw CalibrationError.degenerate }
        self.width = width
        self.height = height

        // h 以主點為原點：h = K [r1 r2 t]
        let num = h[0] * h[0] + h[3] * h[3] - h[1] * h[1] - h[4] * h[4]
        let den = h[7] * h[7] - h[6] * h[6]
        let estimated = num / den > 0 ? (num / den).squareRoot() : 0
        let plausible = (0.3 * width)...(6 * width)
        focal = knownFocal ?? (plausible.contains(estimated) ? estimated : 0.8 * width)

        var a = Vec3(h[0] / focal, h[3] / focal, h[6])
        var b = Vec3(h[1] / focal, h[4] / focal, h[7])
        var c = Vec3(h[2] / focal, h[5] / focal, h[8])
        var scale = 2 / (a.length + b.length)
        if c.z * scale < 0 { scale = -scale }
        a = a * scale; b = b * scale; c = c * scale
        a = a * (1 / a.length)
        b = b - a * a.dot(b)
        guard b.length > 1e-9 else { throw CalibrationError.degenerate }
        b = b * (1 / b.length)
        let n = a.cross(b)
        r0 = Vec3(a.x, b.x, n.x); r1 = Vec3(a.y, b.y, n.y); r2 = Vec3(a.z, b.z, n.z)
        t = c

        try settle(points, knownFocal: knownFocal, pointSigma: pointSigma)
    }

    /// 以目前姿態為起點，改用新的約束（可為點或線）重新求解。
    public func refitted(to points: [Correspondence], knownFocal: Double?, pointSigma: Double) throws -> CameraModel {
        guard points.reduce(0, { $0 + ($1.normal == nil ? 2 : 1) }) >= 8 else { throw CalibrationError.notEnoughPoints }
        var m = self
        try m.settle(points, knownFocal: knownFocal, pointSigma: pointSigma)
        return m
    }

    private mutating func settle(_ points: [Correspondence], knownFocal: Double?, pointSigma: Double) throws {
        let plausible = (0.3 * width)...(6 * width)
        try refine(points, knownFocal: knownFocal)
        let sigma = max(pointSigma, calibrationError)
        guard let (_, ne) = linearized(points, knownFocal: knownFocal, sigma: sigma), let c = ne.inverse() else {
            throw CalibrationError.degenerate
        }
        poseCovariance = c
        guard position.z > 0.3, position.z < 40, plausible.contains(focal),
              points.allSatisfy({ depth(Vec3($0.world.x, $0.world.y, 0)) > 0 })
        else { throw CalibrationError.implausible }
    }

    private static func homography(_ pts: [Correspondence], _ w: Double, _ h: Double) -> [Double]? {
        // 影像座標平移到主點並除以寬度，世界座標除以 10，讓方程式條件良好。
        var ne = NormalEquations(8)
        let ws = 0.1
        for p in pts {
            let X = p.world.x * ws, Y = p.world.y * ws
            let u = (p.image.x - w / 2) / w, v = (p.image.y - h / 2) / w
            ne.add(row: [X, Y, 1, 0, 0, 0, -u * X, -u * Y], rhs: u)
            ne.add(row: [0, 0, 0, X, Y, 1, -v * X, -v * Y], rhs: v)
        }
        guard let s = ne.solve() else { return nil }
        return [s[0] * w * ws, s[1] * w * ws, s[2] * w, s[3] * w * ws, s[4] * w * ws, s[5] * w, s[6] * ws, s[7] * ws, 1]
    }

    private func perturbed(_ d: [Double]) -> CameraModel {
        var m = self
        let w = Vec3(d[0], d[1], d[2])
        let angle = w.length
        func rotate(_ v: Vec3) -> Vec3 {
            guard angle > 1e-15 else { return v }
            let k = w * (1 / angle)
            return v * cos(angle) + k.cross(v) * sin(angle) + k * (k.dot(v) * (1 - cos(angle)))
        }
        // 對旋轉矩陣的各行（世界軸在相機座標的方向）左乘增量旋轉。
        let c0 = rotate(Vec3(r0.x, r1.x, r2.x)), c1 = rotate(Vec3(r0.y, r1.y, r2.y)), c2 = rotate(Vec3(r0.z, r1.z, r2.z))
        m.r0 = Vec3(c0.x, c1.x, c2.x); m.r1 = Vec3(c0.y, c1.y, c2.y); m.r2 = Vec3(c0.z, c1.z, c2.z)
        m.t = t + Vec3(d[3], d[4], d[5])
        m.focal = focal * exp(d[6])
        return m
    }

    private func residuals(_ pts: [Correspondence], knownFocal: Double?, sigma: Double = 1) -> [Double]? {
        var r: [Double] = []
        for p in pts {
            guard let q = project(Vec3(p.world.x, p.world.y, 0)) else { return nil }
            let e = (q - p.image) * (p.weight / sigma)
            if let n = p.normal { r.append(e.dot(n)) } else { r.append(e.x); r.append(e.y) }
        }
        // 已知焦距以 1% 的不確定度約束；未知時僅給極弱的約束以避免發散。
        if let f = knownFocal { r.append(log(focal / f) / 0.01) } else { r.append(log(focal / (0.8 * width)) * 0.05) }
        return r
    }

    private func linearized(_ pts: [Correspondence], knownFocal: Double?, sigma: Double = 1) -> ([Double], NormalEquations)? {
        guard let r = residuals(pts, knownFocal: knownFocal, sigma: sigma) else { return nil }
        var cols: [[Double]] = []
        for k in 0..<7 {
            var d = [Double](repeating: 0, count: 7)
            d[k] = Self.steps[k]
            guard let rp = perturbed(d).residuals(pts, knownFocal: knownFocal, sigma: sigma) else { return nil }
            cols.append(zip(rp, r).map { ($0 - $1) / Self.steps[k] })
        }
        var ne = NormalEquations(7)
        for i in r.indices { ne.add(row: cols.map { $0[i] }, rhs: -r[i]) }
        return (r, ne)
    }

    private static let steps = [1e-6, 1e-6, 1e-6, 1e-5, 1e-5, 1e-5, 1e-6]

    /// Levenberg–Marquardt 最小化重投影誤差（3 旋轉、3 平移、1 焦距）。
    private mutating func refine(_ pts: [Correspondence], knownFocal: Double?) throws {
        guard var r = residuals(pts, knownFocal: knownFocal) else { throw CalibrationError.degenerate }
        var cost = r.reduce(0) { $0 + $1 * $1 }
        var lambda = 1e-3
        for _ in 0..<60 {
            guard let (_, ne) = linearized(pts, knownFocal: knownFocal) else { throw CalibrationError.degenerate }
            var improved = false
            while lambda < 1e8 {
                if let d = ne.solve(damping: lambda) {
                    let m = perturbed(d)
                    if let rn = m.residuals(pts, knownFocal: knownFocal) {
                        let c = rn.reduce(0) { $0 + $1 * $1 }
                        if c < cost {
                            improved = cost - c > 1e-10 * cost + 1e-14
                            self = m; r = rn; cost = c
                            lambda = max(lambda * 0.2, 1e-9)
                            break
                        }
                    }
                }
                lambda *= 5
            }
            if !improved { break }
        }
        let sum = r.dropLast().reduce(0) { $0 + $1 * $1 }
        calibrationError = (sum / Double(pts.count)).squareRoot()
    }

    /// 校正誤差在該地面位置造成的標準差（公尺）。
    public func groundSigma(at p: Vec2) -> Vec2 {
        guard let u = project(Vec3(p.x, p.y, 0)) else { return Vec2(1, 1) }
        var jx = [Double](repeating: 0, count: 7), jy = jx
        for k in 0..<7 {
            var d = [Double](repeating: 0, count: 7)
            d[k] = Self.steps[k]
            guard let q = perturbed(d).groundPoint(u) else { return Vec2(1, 1) }
            jx[k] = (q.x - p.x) / Self.steps[k]; jy[k] = (q.y - p.y) / Self.steps[k]
        }
        func variance(_ j: [Double]) -> Double {
            var v = 0.0
            for a in 0..<7 { for b in 0..<7 { v += j[a] * poseCovariance[a * 7 + b] * j[b] } }
            return max(v, 0)
        }
        return Vec2(variance(jx).squareRoot(), variance(jy).squareRoot())
    }

    /// 取景檢查：各底線後方 1.2 公尺內的落點是否都在畫面中。
    public func seesOutZone(_ side: CourtSide, _ format: MatchFormat) -> Bool {
        let w = Court.halfWidth(format)
        return [Vec2(-w, 0), Vec2(w, 0), Vec2(-w, 1.2), Vec2(w, 1.2)].allSatisfy { d in
            guard let q = project(Vec3(d.x, side.sign * (Court.halfLength + d.y), 0)) else { return false }
            return q.x >= 0 && q.x < width && q.y >= 0 && q.y < height
        }
    }
}
