import Foundation

/// 一段飛行的三維重建：以重力與空氣阻力，由單鏡頭的影像弧線解出位置與速度。
struct FlightArc: Sendable {
    var id = 0
    var samples: [ArcSample]
    /// 換算成 30fps 的格數，代表證據多寡。
    var n = 0.0
    /// 顏色分數平均。
    var score = 0.0

    // 擬合結果；開頭受擊球影響的幾格可能已略去，因此 start 不一定等於第一個點的時間。
    var start = 0.0
    var end = 0.0
    var p0 = Vec3(0, 0, 0), v0 = Vec3(0, 0, 0)
    var p1 = Vec3(0, 0, 0), v1 = Vec3(0, 0, 0)
    /// 重投影誤差中位數（像素）。
    var error = Double.infinity
    /// 沿場地方向速度的不確定度（公尺／秒）。
    var depthSigma = Double.infinity
    /// 推算（或實際看到）的落地。
    var landing = Vec3(0, 0, 0)
    var landingTime = 0.0
    /// 真的看到彈地，落點由影像直接換算。
    var bounceSeen = false
    /// 通過網子平面時的高度；沒有通過則為 nil。
    var netHeight: Double?

    var firstTime: Double { samples.first!.time }
    /// 往遠端為正，因此正值表示近端球員打的。
    var hitter: CourtSide { v0.y > 0 ? .near : .far }
    var speed: Double { abs(v0.y) }
}

/// 彈道擬合。
struct FlightFitter: Sendable {
    static let gravity = 9.81
    static let drag = 0.0195
    let camera: CameraModel
    private let scale: Double
    private let eye: Vec3

    init(camera: CameraModel) {
        self.camera = camera
        scale = camera.width / 1920
        eye = camera.position
    }

    /// 六個未知數（起點、初速）的先驗平均與標準差。
    private struct Prior {
        var mean: [Double], sigma: [Double]
        static let any = Prior(mean: [0, 0, 1.2, 0, 0, 0], sigma: [8, 14, 2.5, 8, 22, 8])
    }

    static func step(_ p: inout Vec3, _ v: inout Vec3, _ dt: Double) {
        let a = Vec3(0, 0, -gravity) - v * (drag * v.length)
        p = p + v * dt + a * (0.5 * dt * dt)
        v = v + a * dt
    }

    /// 一般飛行。擊球瞬間的幾格常不在同一條拋物線上，明顯較好時才略去。
    func fit(_ samples: [ArcSample], n: Double) -> FlightArc? {
        guard var best = solve(samples[...], origin: samples[0].time, prior: .any)?.arc else { return nil }
        if samples.count >= 11, best.error > 0.6 * scale {
            for k in [2, 4] where samples.count - k >= 8 {
                guard let q = solve(samples[k...], origin: samples[k].time, prior: .any)?.arc else { continue }
                if q.error < 0.65 * best.error, q.depthSigma < best.depthSigma + 1.5 { best = q }
            }
        }
        best.samples = samples
        best.n = n
        best.score = samples.reduce(0) { $0 + $1.score } / Double(samples.count)
        best.netHeight = crossing(best)
        return best
    }

    /// 發球：擊球點必在底線後上方，藉此解掉單鏡頭的深度不確定。
    func fitServe(_ arc: FlightArc, side: CourtSide, x: Double) -> FlightArc? {
        let h = -side.sign
        let prior = Prior(mean: [x, -11.8 * h, 2.6, 0, 24 * h, 0], sigma: [0.7, 0.5, 0.25, 8, 9, 5])
        var best: FlightArc?, bestCost = Double.infinity
        for k in 0..<5 {
            for d in k == 0 ? [0.0, 1, 2, 3] : [0.0] {
                guard arc.samples.count - k >= 6 else { continue }
                let s = arc.samples[k...]
                guard let r = solve(s, origin: s.first!.time - d / 30, prior: prior) else { continue }
                let cost = r.cost + 4.5 * Double(k)
                if cost < bestCost { best = r.arc; bestCost = cost }
            }
        }
        guard var a = best, a.error < 3 * scale else { return nil }
        a.id = arc.id; a.samples = arc.samples; a.n = arc.n; a.score = arc.score
        a.start = arc.start
        a.netHeight = crossing(a)
        return a
    }

    private func solve(_ s: ArraySlice<ArcSample>, origin: Double, prior: Prior) -> (arc: FlightArc, cost: Double)? {
        let ts = s.map { $0.time - origin }, uv = s.map(\.position), n = ts.count
        let rays = uv.map(camera.ray)
        var weight = [Double](repeating: 1.0 / 15, count: n), robust = [Double](repeating: 1, count: n)
        var bend = [Vec3](repeating: Vec3(0, 0, 0), count: n)
        var x = prior.mean, covariance: [Double] = [], positions: [Vec3] = [], errors: [Double] = [], final = Vec3(0, 0, 0)
        for _ in 0..<8 {
            var m = NormalEquations(6)
            for i in 0..<n {
                let d = rays[i], w = weight[i] * robust[i] * camera.focal / (1.5 * scale)
                let fall = eye - Vec3(0, 0, -Self.gravity / 2 * ts[i] * ts[i]) - bend[i]
                for r in [Vec3(0, -d.z, d.y), Vec3(d.z, 0, -d.x), Vec3(-d.y, d.x, 0)] {
                    m.add(row: [r.x, r.y, r.z, r.x * ts[i], r.y * ts[i], r.z * ts[i]], rhs: r.dot(fall), weight: w * w)
                }
            }
            for i in 0..<6 {
                var row = [Double](repeating: 0, count: 6)
                row[i] = 1
                m.add(row: row, rhs: prior.mean[i], weight: 1 / (prior.sigma[i] * prior.sigma[i]))
            }
            guard let next = m.solve(), let c = m.inverse() else { return nil }
            x = next
            covariance = c
            let p = Vec3(x[0], x[1], x[2]), v = Vec3(x[3], x[4], x[5])
            (positions, final) = fly(p, v, ts)
            errors = []
            for i in 0..<n {
                bend[i] = positions[i] - (p + v * ts[i] + Vec3(0, 0, -Self.gravity / 2 * ts[i] * ts[i]))
                weight[i] = 1 / max((positions[i] - eye).length, 1.5)
                let e = camera.project(positions[i]).map { ($0 - uv[i]).length } ?? 1000 * scale
                errors.append(e)
                robust[i] = 1 / (1 + (e / (3 * scale)) * (e / (3 * scale))).squareRoot()
            }
            guard errors.allSatisfy(\.isFinite) else { return nil }
        }
        var a = FlightArc(samples: Array(s))
        a.start = s.first!.time
        a.end = s.last!.time
        a.p0 = positions[0]
        a.v0 = Vec3(x[3], x[4], x[5])
        a.p1 = positions[n - 1]
        a.v1 = final
        a.error = errors.sorted()[n / 2]
        a.depthSigma = covariance[4 * 6 + 4].squareRoot()
        var p = a.p1, v = final, t = 0.0
        while p.z > Court.ballRadius, t < 3 { Self.step(&p, &v, 1.0 / 120); t += 1.0 / 120 }
        a.landing = p
        a.landingTime = a.end + t
        let misfit = errors.reduce(0) { $0 + min(($1 / (2 * scale)) * ($1 / (2 * scale)), 9) }
        let penalty = (0..<6).reduce(0.0) { let z = (x[$1] - prior.mean[$1]) / prior.sigma[$1]; return $0 + z * z }
        return (a, misfit + penalty)
    }

    private func fly(_ p0: Vec3, _ v0: Vec3, _ ts: [Double]) -> ([Vec3], Vec3) {
        var p = p0, v = v0, t = 0.0, out: [Vec3] = []
        for x in ts {
            while t < x - 1e-9 { let d = min(1.0 / 120, x - t); Self.step(&p, &v, d); t += d }
            out.append(p)
        }
        return (out, v)
    }

    private func crossing(_ a: FlightArc) -> Double? {
        var p = a.p0, v = a.v0, t = a.start
        for _ in 0..<500 {
            let before = p.y
            Self.step(&p, &v, 1.0 / 120)
            if before * p.y <= 0, before != 0 { return p.z }
            t += 1.0 / 120
            if p.z < -0.3, t > a.end { break }
        }
        return nil
    }

    /// 前一段往下、下一段從同一處轉而向上，就是看到了彈地：落點改由影像直接換算，比外推準。
    func markBounces(_ arcs: inout [FlightArc]) {
        for i in arcs.indices {
            let a = arcs[i]
            for (j, b) in arcs.enumerated() where j != i {
                guard b.start - a.end >= -0.07, b.start - a.end < 0.11, a.p1.z < 1 else { continue }
                let u = lastPoint(a), w = firstPoint(b)
                guard (u - w).length <= 14 * scale else { continue }
                let down = slope(a.samples.suffix(5)), up = slope(b.samples.prefix(5))
                guard down > 30 * scale, up < down - 90 * scale, (a.v0.y > 0) == (b.v0.y > 0) || b.depthSigma > 2 else { continue }
                guard let p = camera.groundPoint(u.y > w.y ? u : w, z: Court.ballRadius), abs(p.y) < 22 else { continue }
                let shift = abs(p.y - a.landing.y)
                guard shift < 7 || p.y * a.v0.y > 0 && a.depthSigma < 1.5 && abs(p.y) < 14 && shift < 11 else { continue }
                arcs[i].landing = Vec3(p.x, p.y, 0)
                arcs[i].landingTime = a.end
                arcs[i].bounceSeen = true
                break
            }
        }
    }

    /// 落地後有沒有看到球照物理規則彈起。球在淺色地面前常會消失，落地那一刻看不到，
    /// 但彈起後回到深色背景就又看得見；把前後兩段連起來，便知道球確實過網落地，而不是掛網。
    /// 只比對形狀與大致位置：低機位時落點的深度誤差很大，不能要求位置完全吻合。
    func sawRebound(of a: FlightArc, in tracks: [ArcTracker.Track], length: (ArcTracker.Track) -> Double) -> Bool {
        var p = a.p1, v = a.v1, t = a.end
        while p.z > Court.ballRadius, t < a.end + 3 { Self.step(&p, &v, 1.0 / 120); t += 1.0 / 120 }
        guard v.z < 0 else { return false }
        // 往遠端的球彈起後又小又慢，容易和雜訊混淆，要求較嚴。
        let limit = a.v0.y > 0 ? 2.0 : 4.0
        for track in tracks where track.id != a.id {
            guard let first = track.samples.first, first.time > t - 0.12, first.time < t + 0.55, first.time >= a.end - 0.04,
                  length(track) >= 5.9 else { continue }
            let head = track.samples.prefix { $0.time < first.time + 0.32 }
            guard head.count >= 4, track.samples.reduce(0, { $0 + $1.score }) > 0.4 * Double(track.samples.count) else { continue }
            let xs = head.map(\.position.x), ys = head.map(\.position.y)
            guard xs.max()! - xs.min()! + ys.max()! - ys.min()! >= 8 * scale, slope(head) < -30 * scale else { continue }
            let ts = head.map { max($0.time - t, 0) }
            for bounce in [0.55, 0.7, 0.85] {
                for slide in [0.45, 0.6, 0.75, 0.9] {
                    let (path, _) = fly(Vec3(p.x, p.y, Court.ballRadius), Vec3(v.x * slide, v.y * slide, -v.z * bounce), ts)
                    let d = zip(head, path).compactMap { s, q in camera.project(q).map { s.position - $0 } }
                    guard d.count == head.count else { continue }
                    let shift = Vec2(Self.median(d.map(\.x)), Self.median(d.map(\.y)))
                    let shape = Self.median(d.map { ($0 - shift).length })
                    if shape / (3 * scale) + shift.length / (30 * scale) < limit { return true }
                }
            }
        }
        return false
    }

    private static func median(_ v: [Double]) -> Double {
        let s = v.sorted(), n = s.count
        return n % 2 == 1 ? s[n / 2] : (s[n / 2 - 1] + s[n / 2]) / 2
    }

    private func lastPoint(_ a: FlightArc) -> Vec2 { a.samples.last!.position }
    private func firstPoint(_ a: FlightArc) -> Vec2 { (a.samples.first { $0.time >= a.start - 1e-6 } ?? a.samples[0]).position }
    /// 影像垂直速度（像素／秒，向下為正）。
    private func slope(_ s: ArraySlice<ArcSample>) -> Double {
        ArcTracker.quadratic(s, origin: s.last!.time, curved: false).velocity.y
    }
}
