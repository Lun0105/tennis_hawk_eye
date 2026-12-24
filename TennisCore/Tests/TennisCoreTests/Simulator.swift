import Foundation
@testable import TennisCore

struct SeededRandom: RandomNumberGenerator {
    var s: UInt64
    init(_ seed: UInt64) { s = seed &* 0x9E3779B97F4A7C15 | 1 }
    mutating func next() -> UInt64 {
        s = s &+ 0x9E3779B97F4A7C15
        var z = s
        z = (z ^ (z >> 30)) &* 0xBF58476D1CE4E5B9
        z = (z ^ (z >> 27)) &* 0x94D049BB133111EB
        return z ^ (z >> 31)
    }
    mutating func gauss() -> Double {
        let u = Double.random(in: 1e-12...1, using: &self), v = Double.random(in: 0...1, using: &self)
        return (-2 * log(u)).squareRoot() * cos(2 * .pi * v)
    }
}

/// 與 CameraModel 各自獨立實作的投影，避免用同一份程式驗證自己。
struct SimCamera {
    var position: Vec3, target: Vec3, focal: Double, width: Double, height: Double

    /// fov 為水平視角（度）；iPhone 主鏡頭錄影約 65–70 度。
    init(height h: Double, behind: Double, x: Double = 0, width: Double = 1920, fov: Double = 68, aim: Double = 0) {
        position = Vec3(x, -Court.halfLength - behind, h)
        target = Vec3(0, 1, aim)
        self.width = width; height = width * 9 / 16
        focal = width / 2 / tan(fov / 2 * .pi / 180)
    }
    func depth(_ p: Vec3) -> Double { (p - position).dot(forward) }
    var forward: Vec3 { let d = target - position; return d * (1 / d.length) }
    func project(_ p: Vec3) -> Vec2 {
        let f = forward
        var r = f.cross(Vec3(0, 0, 1)); r = r * (1 / r.length)
        let d = f.cross(r), q = p - position
        return Vec2(width / 2 + focal * q.dot(r) / q.dot(f), height / 2 + focal * q.dot(d) / q.dot(f))
    }
    /// 模擬使用者手動對點（含誤差）後得到的模型。
    func calibrated(clickError: Double = 0, focalKnown: Bool = true,
                    marks: [CourtLandmark] = CourtLandmark.required, rng: inout SeededRandom) throws -> CameraModel {
        let pts = marks.map { m -> CameraModel.Correspondence in
            let p = project(Vec3(m.position.x, m.position.y, 0))
            return .init(world: m.position, image: p + Vec2(rng.gauss(), rng.gauss()) * clickError)
        }
        return try CameraModel(points: pts, width: width, height: height, knownFocal: focalKnown ? focal : nil,
                               pointSigma: max(clickError, 0.1))
    }
}

struct Shot {
    enum End { case afterBounce(Double), volley(Double), dead }
    var side: CourtSide
    var target: Vec2
    var flight: Double          // 飛行秒數
    var spin: Double = 0.15     // 上旋升力係數（向下），0 為平擊
    var end: End
    var hitsNet = false
}

struct SimFrame {
    var time: Double, ball: Vec3?, previousBall: Vec3?, boxes: [ImageRect]
}

/// 產生一段來回：發球（含拋球）→ 多次擊球 → 結束。
struct RallySimulator {
    struct Bounce { var time: Double, position: Vec2, incoming: Vec3 }
    var fps = 60.0
    private(set) var samples: [(t: Double, p: Vec3)] = []
    private(set) var bounces: [Bounce] = []
    private(set) var hits: [(t: Double, side: CourtSide, p: Vec3)] = []
    private(set) var end = 0.0
    private let dt = 0.0005

    static func step(_ p: inout Vec3, _ v: inout Vec3, _ spin: Double, _ dt: Double) {
        let s = v.length, k = 0.0195
        // 上旋的馬格努斯力：垂直於速度、朝下。
        let side = Vec3(v.y, -v.x, 0), l = max(side.length, 1e-6)
        let down = v.cross(side * (1 / l)) * (-1 / max(s, 1e-6))
        let sign = down.z > 0 ? -1.0 : 1.0
        let a = Vec3(0, 0, -9.81) - v * (k * s) + down * (sign * spin * k / 0.55 * s * s)
        v = v + a * dt; p = p + v * dt
    }

    static func launch(from p0: Vec3, to target: Vec2, time: Double, spin: Double) -> Vec3 {
        let goal = Vec3(target.x, target.y, Court.ballRadius)
        func land(_ v0: Vec3) -> Vec3 {
            var p = p0, v = v0
            for _ in 0..<Int(time / 0.002) { step(&p, &v, spin, 0.002) }
            return p
        }
        var v = (goal - p0) * (1 / time) + Vec3(0, 0, 4.9 * time)
        for _ in 0..<25 { v = v + (goal - land(v)) * (0.8 / time) }
        return v
    }

    init(serveFrom contact: Vec3, shots: [Shot], start: Double = 1.0, fps: Double = 60, toss: Bool = true) {
        self.fps = fps
        var t = start
        var p = contact
        if toss {
            // 拋球：0.75 秒前從手中向上，頂點約高於擊球點 0.4 m。
            var q = contact - Vec3(0, 0, 1.4)
            let up = (2 * 9.81 * 1.8).squareRoot()
            var z = up
            while !(z < 0 && q.z <= contact.z) { samples.append((t, q)); q.z += z * dt; z -= 9.81 * dt; t += dt }
            p = q
        }
        for s in shots {
            hits.append((t, s.side, p))
            var v = Self.launch(from: p, to: s.target, time: s.flight, spin: s.spin)
            var bounced = 0, sinceBounce = 0.0, since = 0.0, netted = false
            loop: while true {
                samples.append((t, p))
                let before = p
                Self.step(&p, &v, netted || bounced > 0 ? 0 : s.spin, dt)
                t += dt; since += dt
                if s.hitsNet, !netted, before.y * p.y <= 0 {
                    netted = true
                    p.y = before.y; v = Vec3(v.x * 0.1, -v.y * 0.06, min(v.z, 0) * 0.3)
                }
                if p.z < Court.ballRadius, v.z < 0 {
                    bounces.append(.init(time: t, position: p.horizontal, incoming: v))
                    p.z = Court.ballRadius
                    v = Vec3(v.x * 0.7, v.y * 0.7, -v.z * 0.74)
                    bounced += 1; sinceBounce = 0
                }
                if bounced > 0 { sinceBounce += dt }
                switch s.end {
                case .afterBounce(let d): if bounced > 0, sinceBounce >= d { break loop }
                case .volley(let d): if since >= d { break loop }
                case .dead: if bounced >= 3 || since > 6 || abs(p.y) > 19 { break loop }
                }
            }
        }
        end = t
    }

    func position(at t: Double) -> Vec3? {
        guard let f = samples.first, t >= f.t, t <= end else { return nil }
        let i = min(max(Int((t - f.t) / dt), 0), samples.count - 1)
        return samples[i].p
    }

    /// 球員站在自己的擊球點旁，兩次擊球間線性移動。
    func box(_ side: CourtSide, at t: Double, _ cam: SimCamera) -> ImageRect {
        let mine = hits.filter { $0.side == side }.map { h in
            (t: h.t, x: h.p.x - 0.55, y: h.p.y - 0.25 * side.sign * -1)
        }
        var pos = Vec2(0, side.sign * 12.3)
        if let n = mine.first(where: { $0.t >= t }) {
            let prev = mine.last { $0.t < t }
            if let q = prev { let k = (t - q.t) / (n.t - q.t); pos = Vec2(q.x + (n.x - q.x) * k, q.y + (n.y - q.y) * k) }
            else { pos = Vec2(n.x, n.y) }
        } else if let q = mine.last { pos = Vec2(q.x, q.y) }
        let foot = cam.project(Vec3(pos.x, pos.y, 0)), head = cam.project(Vec3(pos.x, pos.y, 1.8))
        let h = foot.y - head.y
        return ImageRect(minX: foot.x - h * 0.2, minY: head.y, maxX: foot.x + h * 0.2, maxY: foot.y)
    }

    /// 執行整段，回傳所有事件。直接輸入帶雜訊的候選點（不經過像素偵測）。
    func run(_ session: MatchSession, _ cam: SimCamera, noise: Double = 0.7, miss: Double = 0.05, clutter: Int = 4,
             tail: Double = 6, offset: Double = 0, watch: ((SessionSnapshot) -> Void)? = nil, rng: inout SeededRandom) -> [SessionEvent] {
        var out: [SessionEvent] = []
        var t = 0.0, n = 0
        let s = cam.width / 1920
        while t < end + tail {
            t += 1 / fps; n += 1
            if n % 5 == 1 {
                session.updatePlayers(time: t + offset, boxes: [box(.near, at: t, cam), box(.far, at: t, cam)])
            }
            var c: [BallCandidate] = []
            if let p = position(at: t), Double.random(in: 0...1, using: &rng) > miss {
                let q = cam.project(p)
                let inFrame = q.x > 0 && q.y > 0 && q.x < cam.width && q.y < cam.height && cam.depth(p) > 1
                // 球與球員身體重疊時偵測不到。
                let hidden = [CourtSide.near, .far].contains { side in
                    let b = box(side, at: t, cam)
                    return b.distance(to: q) == 0 && q.x < b.maxX - b.width * 0.15
                }
                if inFrame, !hidden {
                    c.append(BallCandidate(position: q + Vec2(rng.gauss(), rng.gauss()) * (noise * s), area: 9, score: .random(in: 0.5...0.95, using: &rng)))
                }
            }
            for _ in 0..<clutter {
                c.append(BallCandidate(position: Vec2(.random(in: 0...cam.width, using: &rng), .random(in: 0...cam.height, using: &rng)),
                                       area: 8, score: .random(in: 0.1...0.6, using: &rng)))
            }
            // 球員手腳造成的小區塊。
            for side in [CourtSide.near, .far] {
                let b = box(side, at: t, cam)
                c.append(BallCandidate(position: Vec2(b.minX + b.width * .random(in: 0...1, using: &rng), b.minY + b.height * .random(in: 0...1, using: &rng)),
                                       area: 8, score: .random(in: 0.1...0.5, using: &rng)))
            }
            out += session.process(time: t + offset, candidates: c.shuffled(using: &rng))
            if let watch { watch(session.snapshot) }
            if let log = session.debugLog, let p = position(at: t) {
                let q = cam.project(p), tr = session.debugTracker
                let e = tr.current.map { $0.time == t + offset ? String(format: "%.0f", ($0.position - q).length) : "-" } ?? "none"
                log(String(format: "@%.2f true(%.0f,%.0f) y%.1f z%.1f err %@ id %d n %d v %.0f", t, q.x, q.y, p.y, p.z, e, tr.pathID, tr.path.count, tr.velocity.length))
            }
        }
        return out
    }
}
