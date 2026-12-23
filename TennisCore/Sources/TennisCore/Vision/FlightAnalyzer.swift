import Foundation

public struct BounceEvent: Equatable, Sendable {
    public var time: Double
    public var position: Vec2
    public var sigma: Vec2
    public var incoming: Vec3
    public var outgoing: Vec3
    /// 落地前深度方向速度的標準差；單鏡頭最難量的就是這個分量。
    public var incomingSigmaY: Double
    /// 往回推算到擊球方底線時的球高（公尺），用來辨識過頭發球；無法推算時為 nil。
    public var heightAtHitterBaseline: Double?
    public var imagePosition: Vec2

    /// 由飛行方向推得的擊球方；方向不夠明確時為 nil。
    public var hitter: CourtSide? {
        // 落點很深又朝外飛，只可能來自對面；擦網或掛網的球會落在網前。
        let deep = abs(position.y) > 6 && incoming.y * position.y > 0 && abs(incoming.y) > 4
        guard deep || abs(incoming.y) > max(1.5, 2.5 * incomingSigmaY) else { return nil }
        return incoming.y > 0 ? .near : .far
    }

    public init(time: Double, position: Vec2, sigma: Vec2, incoming: Vec3, outgoing: Vec3,
                incomingSigmaY: Double = 0.5, heightAtHitterBaseline: Double? = nil, imagePosition: Vec2 = Vec2(0, 0)) {
        self.time = time; self.position = position; self.sigma = sigma
        self.incoming = incoming; self.outgoing = outgoing
        self.incomingSigmaY = incomingSigmaY
        self.heightAtHitterBaseline = heightAtHitterBaseline; self.imagePosition = imagePosition
    }
}

/// 非彈地的急劇轉向：擊球、碰網或撞圍網。
public struct KinkEvent: Equatable, Sendable {
    public var time: Double
    public var imagePosition: Vec2
    /// 轉折前後的影像速度（像素／秒）。
    public var before: Vec2
    public var after: Vec2
}

public enum FlightEvent: Equatable, Sendable {
    case bounce(BounceEvent)
    case kink(KinkEvent)
}

/// 單鏡頭落點重建。
///
/// 單一影像點沒有深度，但在短時間內球必須遵守重力與空氣阻力；再加上
/// 「轉折瞬間球心高度等於球半徑」的條件，就能以最小平方解出落點與前後速度。
/// 彈地與擊球的區別也由此而來：彈地能用這個模型解釋且水平方向不變，擊球則不行。
public struct FlightAnalyzer: Sendable {
    public let camera: CameraModel
    private let noise: Double
    private var pathID = -1
    private var lastEvent = -Double.infinity
    private var lastBounce = -Double.infinity
    private var lastChecked = -Double.infinity

    static let gravity = 9.81
    /// 0.5·ρ·Cd·A/m，網球約 0.02 /m。
    static let drag = 0.0195

    private let preWindow = 0.22, postWindow = 0.17, latency = 0.095

    public init(camera: CameraModel) {
        self.camera = camera
        noise = max(0.7 * camera.width / 1920, 0.5)
    }

    /// 每加入新的觀測後呼叫；flush 為 true 時（球已跟丟）不再等待更多觀測。
    public mutating func analyze(path: [BallObservation], pathID: Int, flush: Bool = false) -> FlightEvent? {
        // 換了軌跡後，新路徑會回頭補上先前的觀測；lastBounce 保留，同一次落地才不會回報兩次。
        if pathID != self.pathID { self.pathID = pathID; lastEvent = -.infinity; lastChecked = -.infinity }
        guard let end = path.last?.time else { return nil }
        let minPost = flush ? 3 : 4
        guard let newest = path.indices.last(where: { i in
            path.count - i >= minPost && (flush || end - path[i].time >= latency)
        }) else { return nil }
        // 跟丟後接回時會一次補進多格，要逐格檢查，否則會跳過剛好落在其中的彈地。
        let first = path.partitioningIndex { $0.time > lastChecked }
        for s in min(first, flush ? newest : newest + 1)..<(newest + 1) {
            lastChecked = path[s].time
            if let e = examine(path, s, flush: flush && s == newest) { return e }
        }
        return nil
    }

    /// s：轉折後的第一個觀測。
    private mutating func examine(_ path: [BallObservation], _ s: Int, flush: Bool) -> FlightEvent? {
        func isCandidate(_ i: Int) -> Bool {
            i >= 4 && path.count - i >= 3 && path[i].time > lastEvent + 0.08
                && path[i].time - path[i - 1].time < 0.3
        }
        guard isCandidate(s) else { return nil }

        // 單一彈道就能解釋整段，代表沒有任何轉折。
        let (pre, post) = window(path, s)
        guard let smooth = arcRMS(Array(pre) + Array(post)), smooth > 1.6 * noise else { return nil }

        // 在 s 附近找最能解釋觀測的切點；最佳切點若比 s 晚，等下一格再決定。
        let options = (max(s - 3, 1)..<path.count).filter(isCandidate)
        let fits = options.compactMap { i in fitBounce(path, i).map { (i, $0) } }
        if let (i, f) = fits.min(by: { $0.1.rms < $1.1.rms }),
           f.rms < min(max(2 * noise, 0.12 * smooth), 0.6 * smooth), isPhysical(f), clearsNet(f),
           f.time > lastBounce + 0.2 { // 球彈起後不可能立刻再落地
            guard flush || i <= s else { return nil }
            // 前後誤差達數公尺的解沒有參考價值，多半不是球。
            guard let sigma = covariance(f), sigma.position.y < 2 else { return nil }
            lastEvent = f.time
            lastBounce = f.time
            return .bounce(event(from: f, sigma: sigma))
        }

        let kinks = options.compactMap { i in kink(path, i).map { (i, $0) } }
        guard smooth > 4 * noise, let (i, k) = kinks.min(by: { $0.1.cost < $1.1.cost }), flush || i <= s,
              k.cost < 0.5 * smooth, k.jump > 120 * noise, k.jump > 0.35 * max(k.before.length, k.after.length) else { return nil }
        lastEvent = k.time
        return .kink(KinkEvent(time: k.time, imagePosition: k.position, before: k.before, after: k.after))
    }

    // MARK: 影像轉折偵測

    private struct Kink {
        var cost: Double
        var time: Double, position: Vec2, before: Vec2, after: Vec2
        var jump: Double { (after - before).length }
    }

    private func window(_ path: [BallObservation], _ i: Int) -> (ArraySlice<BallObservation>, ArraySlice<BallObservation>) {
        let t0 = path[i - 1].time, t1 = path[i].time
        var a = path.index(before: i), b = i
        while a > 0, path[a - 1].time >= t0 - preWindow, path[a - 1].time > lastEvent { a -= 1 }
        while b + 1 < path.count, path[b + 1].time <= t1 + postWindow { b += 1 }
        return (path[a..<i], path[i...b])
    }

    private func kink(_ path: [BallObservation], _ i: Int) -> Kink? {
        // 只看轉折前後 0.1 秒，二次曲線就足以描述。
        let t = (path[i - 1].time + path[i].time) / 2
        let (w0, w1) = window(path, i)
        let pre = Array(w0.suffix(max(3, w0.filter { $0.time > t - 0.1 }.count)))
        let post = Array(w1.prefix(max(3, w1.filter { $0.time < t + 0.1 }.count)))
        guard pre.count >= 3, post.count >= 3,
              let a = polyfit(pre, t, degree: pre.count >= 5 ? 2 : 1),
              let b = polyfit(post, t, degree: post.count >= 5 ? 2 : 1) else { return nil }
        let split = ((a.sse + b.sse) / Double(pre.count + post.count)).squareRoot()
        return Kink(cost: split + 0.3 * (a.position - b.position).length,
                    time: t, position: (a.position + b.position) * 0.5, before: a.velocity, after: b.velocity)
    }

    private func polyfit(_ o: [BallObservation], _ t0: Double, degree: Int)
        -> (position: Vec2, velocity: Vec2, sse: Double)? {
        var nx = NormalEquations(degree + 1), ny = NormalEquations(degree + 1)
        func row(_ t: Double) -> [Double] {
            let d = (t - t0) * 10
            return degree == 2 ? [1, d, d * d] : [1, d]
        }
        for p in o {
            nx.add(row: row(p.time), rhs: p.position.x)
            ny.add(row: row(p.time), rhs: p.position.y)
        }
        guard let cx = nx.solve(), let cy = ny.solve() else { return nil }
        var sse = 0.0
        for p in o {
            let r = row(p.time)
            let ex = zip(r, cx).reduce(0) { $0 + $1.0 * $1.1 } - p.position.x
            let ey = zip(r, cy).reduce(0) { $0 + $1.0 * $1.1 } - p.position.y
            sse += ex * ex + ey * ey
        }
        return (Vec2(cx[0], cy[0]), Vec2(cx[1] * 10, cy[1] * 10), sse)
    }

    // MARK: 彈地物理擬合

    struct BounceFit {
        var time: Double, position: Vec2, before: Vec3, after: Vec3
        var rms: Double
        /// 實際採用的觀測（已剔除離群點）與其中轉折前的數量。
        var used: [BallObservation]
        var split: Int
    }

    /// 無轉折飛行的影像殘差。等加速度運動經透視投影後，影像座標是
    /// (二次式)／(1＋c·t)，u、v 共用同一個 c；不需要絕對深度，因此不會退化。
    private func arcRMS(_ obs: [BallObservation]) -> Double? {
        guard let f = fitArc(obs) else { return nil }
        // 只因一個雜點而不平滑時，剔除後重試。
        if f.rms > 1.6 * noise, obs.count >= 9 {
            var rest = obs
            rest.remove(at: f.worst)
            if let g = fitArc(rest), g.rms < 1.6 * noise { return g.rms }
        }
        return f.rms
    }

    private func fitArc(_ obs: [BallObservation]) -> (rms: Double, worst: Int)? {
        guard obs.count >= 6 else { return nil }
        let t0 = obs[obs.count / 2].time
        var x = [Double](repeating: 0, count: 7)
        for _ in 0..<3 {
            var ne = NormalEquations(7)
            for o in obs {
                let t = (o.time - t0) * 5, w = 1 / pow(max(1 + x[6] * t, 0.2), 2)
                let u = o.position.x - camera.width / 2, v = o.position.y - camera.height / 2
                ne.add(row: [1, t, t * t, 0, 0, 0, -t * u], rhs: u, weight: w)
                ne.add(row: [0, 0, 0, 1, t, t * t, -t * v], rhs: v, weight: w)
            }
            guard let s = ne.solve() else { return nil }
            x = s
        }
        var sse = 0.0, worst = 0, worstError = -1.0
        for (k, o) in obs.enumerated() {
            let t = (o.time - t0) * 5, d = max(1 + x[6] * t, 0.2)
            let e = Vec2((x[0] + x[1] * t + x[2] * t * t) / d + camera.width / 2,
                         (x[3] + x[4] * t + x[5] * t * t) / d + camera.height / 2) - o.position
            sse += e.dot(e)
            if e.length > worstError { worstError = e.length; worst = k }
        }
        // 以自由度修正，避免觀測少時殘差被低估。
        return ((sse / Double(2 * obs.count - 7) * 2).squareRoot(), worst)
    }

    /// 彈跳先驗：垂直恢復約 0.78、水平保留約 0.68（硬地至紅土的典型範圍）。
    /// 回傳 (係數, 權重) 的線性約束，讓深度方向的估計穩定。
    private func priorRows(_ x: [Double]) -> [([Double], Double)] {
        let vh = Vec2(x[2], x[3]).length, vz = abs(x[4])
        let sh = 0.8 + 0.14 * min(vh, 50), sz = 0.6 + 0.16 * min(vz, 20)
        func row(_ i: Int, _ k: Double) -> [Double] {
            var r = [Double](repeating: 0, count: 8)
            r[i + 5] = 1; r[i + 2] = -k
            return r
        }
        return [(row(0, 0.68), noise / sh), (row(1, 0.68), noise / sh), (row(2, -0.78), noise / sz)].map { ($0.0, $0.1 * $0.1) }
    }

    private func fitBounce(_ path: [BallObservation], _ i: Int) -> BounceFit? {
        let (pre, post) = window(path, i)
        var obs = Array(pre) + Array(post)
        var split = pre.count
        guard var fit = searchBounce(obs, split) else { return nil }
        // 雜點剔除：最多兩個，且必須讓誤差明顯下降。
        for _ in 0..<2 where fit.rms > 1.8 * noise && obs.count >= 9 {
            let errors = obs.indices.map { k -> Double in
                let x = [fit.position.x, fit.position.y, fit.before.x, fit.before.y, fit.before.z, fit.after.x, fit.after.y, fit.after.z]
                guard let p = camera.project(state(x, obs[k].time - fit.time, k < split)) else { return .infinity }
                return (p - obs[k].position).length
            }
            let worst = errors.indices.max { errors[$0] < errors[$1] }!
            var rest = obs
            rest.remove(at: worst)
            let s = worst < split ? split - 1 : split
            guard let f = searchBounce(rest, s), f.rms < 0.7 * fit.rms else { break }
            fit = f; obs = rest; split = s
        }
        return fit
    }

    private func searchBounce(_ obs: [BallObservation], _ split: Int) -> BounceFit? {
        guard split >= 4, obs.count - split >= 3 else { return nil }
        // 彈地時刻落在兩個觀測之間；黃金分割搜尋。
        var lo = obs[split - 1].time, hi = obs[split].time
        let g = 0.618033988749895
        var t1 = hi - g * (hi - lo), t2 = lo + g * (hi - lo)
        guard var f1 = solve(obs, split, t1), var f2 = solve(obs, split, t2) else { return nil }
        for _ in 0..<9 {
            if f1.rms < f2.rms {
                hi = t2; t2 = t1; f2 = f1; t1 = hi - g * (hi - lo)
                guard let f = solve(obs, split, t1) else { return nil }
                f1 = f
            } else {
                lo = t1; t1 = t2; f1 = f2; t2 = lo + g * (hi - lo)
                guard let f = solve(obs, split, t2) else { return nil }
                f2 = f
            }
        }
        return f1.rms < f2.rms ? f1 : f2
    }

    /// 給定彈地時刻，未知數為 [X, Y, 前速度(3), 後速度(3)]，投影式乘開後是線性的；
    /// 反覆以深度重新加權並更新阻力。
    private func solve(_ obs: [BallObservation], _ split: Int, _ tb: Double) -> BounceFit? {
        let rows = camera.rows, r = Court.ballRadius
        var x = [Double](repeating: 0, count: 8)
        var weights = [Double](repeating: 1, count: obs.count)
        for pass in 0..<4 {
            var ne = NormalEquations(8)
            let accBefore = acceleration(Vec3(x[2], x[3], x[4]), pass > 0)
            let accAfter = acceleration(Vec3(x[5], x[6], x[7]), pass > 0)
            for (k, o) in obs.enumerated() {
                let dt = o.time - tb
                let known = Vec3(0, 0, r) + (k < split ? accBefore : accAfter) * (0.5 * dt * dt)
                for (axis, value) in [(0, o.position.x), (1, o.position.y)] {
                    let a = rows[2].0 * value - rows[axis].0
                    let c = rows[2].1 * value - rows[axis].1
                    var row = [Double](repeating: 0, count: 8)
                    row[0] = a.x; row[1] = a.y
                    let v = k < split ? 2 : 5
                    row[v] = a.x * dt; row[v + 1] = a.y * dt; row[v + 2] = a.z * dt
                    ne.add(row: row, rhs: -(a.dot(known) + c), weight: weights[k])
                }
            }
            for (row, w) in priorRows(x) { ne.add(row: row, rhs: 0, weight: w) }
            guard let s = ne.solve() else { return nil }
            x = s
            for (k, o) in obs.enumerated() {
                let d = camera.depth(state(x, o.time - tb, k < split))
                guard d > 0.3 else { return nil }
                weights[k] = 1 / (d * d)
            }
        }
        var sse = 0.0
        for (k, o) in obs.enumerated() {
            guard let p = camera.project(state(x, o.time - tb, k < split)) else { return nil }
            let e = p - o.position
            sse += e.dot(e)
        }
        return BounceFit(time: tb, position: Vec2(x[0], x[1]), before: Vec3(x[2], x[3], x[4]),
                         after: Vec3(x[5], x[6], x[7]), rms: (sse / Double(obs.count)).squareRoot(),
                         used: obs, split: split)
    }

    private func acceleration(_ v: Vec3, _ withDrag: Bool) -> Vec3 {
        let g = Vec3(0, 0, -Self.gravity)
        // 未收斂的極端速度不套用阻力，避免發散。
        guard withDrag, v.length < 80 else { return g }
        return g - v * (Self.drag * v.length)
    }

    private func state(_ x: [Double], _ dt: Double, _ before: Bool) -> Vec3 {
        let v = before ? Vec3(x[2], x[3], x[4]) : Vec3(x[5], x[6], x[7])
        return Vec3(x[0], x[1], Court.ballRadius) + v * dt + acceleration(v, true) * (0.5 * dt * dt)
    }

    /// 9 參數（含彈地時刻）的線性化共變異數，再加上球場校正誤差。
    private func covariance(_ f: BounceFit) -> (position: Vec2, velocityY: Double)? {
        let obs = f.used, split = f.split
        let base = [f.position.x, f.position.y, f.before.x, f.before.y, f.before.z, f.after.x, f.after.y, f.after.z]
        var ne = NormalEquations(9)
        for (k, o) in obs.enumerated() {
            let dt = o.time - f.time
            guard let p0 = camera.project(state(base, dt, k < split)) else { return nil }
            var ru = [Double](repeating: 0, count: 9), rv = ru
            for j in 0..<9 {
                let h = j == 8 ? 1e-5 : 1e-4
                var x = base
                if j < 8 { x[j] += h }
                guard let p = camera.project(state(x, j == 8 ? dt - h : dt, k < split)) else { return nil }
                ru[j] = (p.x - p0.x) / h; rv[j] = (p.y - p0.y) / h
            }
            ne.add(row: ru, rhs: 0); ne.add(row: rv, rhs: 0)
        }
        for (row, w) in priorRows(base) { ne.add(row: row + [0], rhs: 0, weight: w) }
        guard let c = ne.inverse() else { return nil }
        let dof = max(Double(2 * obs.count - 9), 1)
        let s2 = max(noise * noise / 2, f.rms * f.rms * Double(obs.count) / dof)
        let e = camera.groundSigma(at: f.position)
        return (Vec2((max(c[0], 0) * s2 + e.x * e.x).squareRoot(), (max(c[10], 0) * s2 + e.y * e.y).squareRoot()),
                (max(c[3 * 9 + 3], 0) * s2).squareRoot())
    }

    private func isPhysical(_ f: BounceFit) -> Bool {
        let hb = f.before.horizontal, ha = f.after.horizontal
        let ratio = ha.length / max(hb.length, 0.1)
        let sameWay = hb.length < 1.5 || (hb.dot(ha) > 0.5 * hb.length * ha.length && ratio > 0.25 && ratio < 1.35)
        // 從 30 公分落下就有 2.4 m/s；更慢的多半是走動的人或滾動的球。
        return f.before.z < -2.4 && f.before.z > -30 && f.after.z > max(0.3, -0.35 * f.before.z)
            && f.after.z < -1.15 * f.before.z + 0.5
            && sameWay && hb.length < 55
            && abs(f.position.x) < Court.doublesHalfWidth + 5 && abs(f.position.y) < Court.halfLength + 8
    }

    private func event(from f: BounceFit, sigma: (position: Vec2, velocityY: Double)) -> BounceEvent {
        BounceEvent(time: f.time, position: f.position, sigma: sigma.position, incoming: f.before, outgoing: f.after,
                    incomingSigmaY: sigma.velocityY,
                    heightAtHitterBaseline: heightAtBaseline(f),
                    imagePosition: camera.project(Vec3(f.position.x, f.position.y, 0)) ?? Vec2(0, 0))
    }

    /// 往底線方向飛的球必定越過網子；往回推會穿過網子的「軌跡」是人或雜訊。
    private func clearsNet(_ f: BounceFit) -> Bool {
        guard f.position.y * f.before.y > 0, abs(f.position.y) > 3, let z = height(of: f, atY: 0) else { return true }
        return z > 0.5
    }

    /// 由落點與落地前速度往回積分（含阻力），求經過擊球方底線時的高度。
    private func heightAtBaseline(_ f: BounceFit) -> Double? {
        height(of: f, atY: f.before.y > 0 ? -Court.halfLength : Court.halfLength)
    }

    private func height(of f: BounceFit, atY target: Double) -> Double? {
        guard abs(f.before.y) > 4 else { return nil }
        var p = Vec3(f.position.x, f.position.y, Court.ballRadius), v = f.before
        guard (p.y - target) * v.y > 0 else { return nil }
        let h = 0.005
        for _ in 0..<500 {
            v = v - (Vec3(0, 0, -Self.gravity) - v * (Self.drag * v.length)) * h
            p = p - v * h
            if (p.y - target) * f.before.y <= 0 { return p.z }
        }
        return nil
    }
}
