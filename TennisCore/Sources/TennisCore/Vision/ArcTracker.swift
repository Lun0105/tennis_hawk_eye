import Foundation

struct ArcSample: Equatable, Sendable {
    var time: Double
    var position: Vec2
    var score: Double
    /// 影格編號與候選編號合成的識別碼，用來找出共用同一批點的重複軌跡。
    var key: Int
}

/// 把候選點連成一段段平滑的影像弧線。每一段對應球在兩次轉折（擊球、落地、碰網）之間的飛行；
/// 不要求整場只有一顆球，撿球、傳球與背景車流也各自成段，留給後面用物理條件篩掉。
struct ArcTracker: Sendable {
    struct Track: Sendable {
        var id: Int
        var samples: [ArcSample]
    }

    struct Update: Sendable {
        var finished: [Track] = []
        /// 被後來更長的軌跡取代、應移除的段落。
        var replaced: [Int] = []
    }

    /// 門檻以 1920 像素寬、每秒 30 格為準，再依實際影像換算。
    private let scale: Double
    private let columns: Int
    private var heat: [Double]
    private var frames = 0
    private var interval = 1.0 / 30
    private var last = -Double.infinity
    private var active: [Track] = []
    private var previous: [[ArcSample]] = [[], []]
    private var recent: [(track: Track, keys: Set<Int>)] = []
    private var nextID = 1

    init(width: Double, height: Double) {
        scale = width / 1920
        columns = Int(width / (20 * scale)) + 1
        heat = Array(repeating: 0, count: columns * (Int(height / (20 * scale)) + 1))
    }

    /// 每一格相當於 30fps 的幾格。
    private var unit: Double { interval * 30 }
    func length(_ t: Track) -> Double { Double(t.samples.count) * unit }

    /// 還在延續的軌跡，供畫面標示與判斷回合是否仍在進行。
    var tracks: [Track] { active }

    mutating func process(time: Double, candidates: [BallCandidate]) -> Update {
        if last.isFinite, time - last < 0.2 { interval += (time - last - interval) * (frames < 20 ? 0.3 : 0.02) }
        last = time
        frames += 1
        let points = filter(candidates, time)

        var used = Set<Int>(), kept: [Track] = [], done: [Track] = []
        for var t in active.sorted(by: { $0.samples.count > $1.samples.count }) {
            let long = Double(t.samples.count) * unit
            let (p, v) = predict(t.samples, at: time)
            let gap = (time - t.samples.last!.time) * 30
            let gate = min((t.samples.count >= 5 ? 6 : 9) * scale + 0.18 * v * gap, 70 * scale)
            var best: Int?, bestCost = Double.infinity
            for (j, c) in points.enumerated() where !used.contains(j) {
                let d = (c.position - p).length
                let cost = d - 10 * scale * (c.score - 0.5)
                if d < gate, cost < bestCost { best = j; bestCost = cost }
            }
            if let best {
                used.insert(best)
                t.samples.append(points[best])
                kept.append(t)
            } else if gap <= (long >= 7 ? 4.2 : 1.2 * max(unit, 1)) {
                kept.append(t)
            } else {
                done.append(t)
            }
        }
        // 連續三格近似等速才成立一條新軌跡。
        if !previous[0].isEmpty, !previous[1].isEmpty {
            let slow = 3 * scale * unit, fast = 150 * scale * unit
            for (j, c) in points.enumerated() where !used.contains(j) {
                seed: for q in previous[1] {
                    let v = c.position - q.position, s = v.length
                    guard s >= slow, s <= fast else { continue }
                    let back = q.position - v
                    guard let r = previous[0].min(by: { ($0.position - back).length < ($1.position - back).length }),
                          (r.position - back).length < 3 * scale + 0.15 * s, c.score + q.score + r.score > 1.15 else { continue }
                    kept.append(Track(id: nextID, samples: [r, q, c]))
                    nextID += 1
                    break seed
                }
            }
        }
        active = Array(kept.prefix(120))
        previous = [previous[1], points]
        return close(done, now: time)
    }

    /// 長期熱區：同一小格太常出現候選，就是車流、樹葉等背景。
    private mutating func filter(_ candidates: [BallCandidate], _ time: Double) -> [ArcSample] {
        func cell(_ p: Vec2) -> Int {
            min(max(Int(p.y / (20 * scale)) * columns + Int(p.x / (20 * scale)), 0), heat.count - 1)
        }
        // 前 20 秒資料太少，以 20 秒為分母，免得剛飛過的球把自己擋掉。
        let window = 90 / interval, floor = 20 / interval
        for c in Set(candidates.map { cell($0.position) }) { heat[c] += 1 }
        if Double(frames) > window, frames % 64 == 0 {
            let k = 1 - 64 / window
            for i in heat.indices { heat[i] *= k }
        }
        let total = min(max(Double(frames), floor), window)
        return candidates.enumerated().compactMap { i, c in
            guard c.score > 0.3, heat[cell(c.position)] < 0.06 * total else { return nil }
            return ArcSample(time: time, position: c.position, score: c.score, key: frames * 1024 + i % 1024)
        }
    }

    /// 以最近約 0.23 秒的點外插；回傳位置與每 1/30 秒的位移量。
    private func predict(_ s: [ArcSample], at time: Double) -> (Vec2, Double) {
        let m = min(s.count, max(7, min(14, Int((7 / unit).rounded()))))
        let tail = s.suffix(m)
        let c = Self.quadratic(tail, origin: time, curved: m >= 5)
        return (c.position, c.velocity.length / 30)
    }

    /// 以最小平方法擬合位置對時間的二次（或一次）曲線，回傳 origin 時刻的值；速度與加速度以秒計。
    static func quadratic(_ s: ArraySlice<ArcSample>, origin: Double, curved: Bool) -> (position: Vec2, velocity: Vec2, acceleration: Vec2) {
        var m = NormalEquations(curved ? 3 : 2), my = m
        for q in s {
            let d = (q.time - origin) * 30
            let row = curved ? [1, d, d * d] : [1, d]
            m.add(row: row, rhs: q.position.x)
            my.add(row: row, rhs: q.position.y)
        }
        guard let x = m.solve(), let y = my.solve() else { return (s.last!.position, Vec2(0, 0), Vec2(0, 0)) }
        return (Vec2(x[0], y[0]), Vec2(x[1], y[1]) * 30, curved ? Vec2(x[2], y[2]) * 1800 : Vec2(0, 0))
    }

    private mutating func close(_ done: [Track], now: Double) -> Update {
        var u = Update()
        recent.removeAll { now - $0.track.samples.last!.time > 6 }
        for t in done.sorted(by: { $0.samples.count > $1.samples.count }) {
            let xs = t.samples.map(\.position.x), ys = t.samples.map(\.position.y)
            guard length(t) >= 5.9, xs.max()! - xs.min()! + ys.max()! - ys.min()! >= 30 * scale else { continue }
            let keys = Set(t.samples.map(\.key))
            // 重複的軌跡只留最長的一條。
            if recent.contains(where: { $0.keys.count >= keys.count && Double($0.keys.intersection(keys).count) > 0.3 * Double(keys.count) }) { continue }
            let old = recent.filter { Double($0.keys.intersection(keys).count) > 0.3 * Double($0.keys.count) }.map(\.track.id)
            recent.removeAll { old.contains($0.track.id) }
            u.replaced += old
            u.finished.removeAll { old.contains($0.id) }
            recent.append((t, keys))
            u.finished.append(t)
        }
        return u
    }
}
