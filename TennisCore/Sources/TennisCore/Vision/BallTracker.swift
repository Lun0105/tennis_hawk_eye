import Foundation

public struct BallObservation: Equatable, Sendable {
    public var time: Double
    public var position: Vec2
    public init(time: Double, position: Vec2) { self.time = time; self.position = position }
}

/// 從每格的候選點中找出真正的球：同時維持多條假設軌跡，只有連續、
/// 等速且移動夠遠的才會被確認，擊球或彈地造成的轉折則接續到同一條路徑。
public struct BallTracker: Sendable {
    struct Track: Sendable {
        var obs: [BallObservation]
        var scoreSum: Double
        /// 近期命中率與預測誤差的指數平均（誤差以合理雜訊為單位）。
        var hitRate = 1.0
        var roughness = 0.5
        /// 近期候選分數（像不像球）的指數平均。
        var recentScore: Double
        var lastTime: Double { obs.last!.time }
        var velocity: Vec2 {
            guard obs.count >= 2 else { return Vec2(0, 0) }
            let k = min(obs.count, 4), a = obs[obs.count - k], b = obs[obs.count - 1]
            let v1 = (b.position - a.position) * (1 / (b.time - a.time))
            let c = obs[obs.count - 2]
            let v2 = (b.position - c.position) * (1 / (b.time - c.time))
            // 最近一格的速度反應最快，但雜訊也較大。
            return v1 * 0.4 + v2 * 0.6
        }
        /// 球接近相機時影像速度急遽增加，因此外插時納入一半的加速趨勢。
        func predict(_ t: Double) -> Vec2 {
            var v = velocity
            if obs.count >= 5 {
                let n = obs.count, a = obs[n - 5], b = obs[n - 3], c = obs[n - 1]
                let v1 = (b.position - a.position) * (1 / (b.time - a.time)), v2 = (c.position - b.position) * (1 / (c.time - b.time))
                v = v2 + (v2 - v1) * 0.75
            }
            return obs.last!.position + v * (t - lastTime)
        }
        var meanScore: Double { scoreSum / Double(obs.count) }
        var travel: Double {
            let r = obs.suffix(12)
            return (r.last!.position - r.first!.position).length
        }
        /// 停在原地 0.4 秒以上：不是飛行中的球，而是地上的球或背景變化。
        func isStill(_ limit: Double) -> Bool {
            let r = obs[obs.partitioningIndex { $0.time >= lastTime - 0.4 }...]
            guard r.count >= 8, lastTime - r.first!.time > 0.3 else { return false }
            return r.allSatisfy { ($0.position - r.first!.position).length < limit }
        }
        /// 真正的球：幾乎每格都找得到、走勢平滑、顏色像球。
        var quality: Double { hitRate - 0.25 * roughness + 0.5 * meanScore + 0.01 * Double(min(obs.count, 15)) }
    }

    /// 以 1920 寬為基準的像素縮放。
    private let scale: Double
    private var tracks: [Track] = []
    private var history: [(time: Double, items: [BallCandidate])] = []
    private var primary: Track?
    /// 主軌跡最後一次命中時的品質。
    private var primaryQuality = 0.0

    /// 已確認的球路徑（跨越彈地與擊球），只保留最近 3 秒。
    public private(set) var path: [BallObservation] = []
    /// 路徑中途改接新軌跡時遞增，下游據此重置分析。
    public private(set) var pathID = 0

    public init(imageWidth: Double) { scale = imageWidth / 1920 }

    private let maxGap = 0.17
    private let relinkGap = 0.45

    public var current: BallObservation? { path.last }

    /// 目前影像速度（像素／秒）。
    public var velocity: Vec2 { primary?.velocity ?? Vec2(0, 0) }

    public mutating func process(time: Double, candidates: [BallCandidate]) {
        guard time > (history.last?.time ?? -.infinity) else { return }
        let dt = history.last.map { time - $0.time } ?? 1.0 / 60
        var owned: Int?

        if var p = primary {
            if let m = match(p, time, candidates, excluding: nil) {
                owned = m.index
                append(candidates[m.index], time, error: m.error, to: &p)
                path.append(p.obs.last!)
                primaryQuality = p.quality
            } else {
                p.hitRate *= 0.85
            }
            // 不放開靜止目標的話，下一顆飛來的球會被忽略。
            primary = time - p.lastTime > maxGap || p.isStill(3 * scale) ? nil : p
        }

        // 假設之間可共用候選點，之後再去除重複者，避免雜訊軌跡搶走真球。
        var claimed = Set<Int>()
        var next: [Track] = []
        for var tr in tracks {
            if let m = match(tr, time, candidates, excluding: owned) {
                // 跟著影子的軌跡在落地時會碰到真球，不能讓它佔走，否則真球要很久才接得回來。
                if m.error < 1, candidates[m.index].score < tr.recentScore + 0.5 { claimed.insert(m.index) }
                append(candidates[m.index], time, error: m.error, to: &tr)
                next.append(tr)
            } else if time - tr.lastTime < (tr.obs.count >= 6 ? maxGap : 2.5 * dt) {
                tr.hitRate *= 0.85
                next.append(tr)
            }
        }
        tracks = []
        for tr in next.sorted(by: { $0.quality > $1.quality }) {
            let duplicate = tracks.contains { $0.obs.suffix(2) == tr.obs.suffix(2) }
            if !duplicate, tracks.count < 30 { tracks.append(tr) }
        }
        if let owned { claimed.insert(owned) }
        seed(time, candidates, claimed, dt)
        history.append((time, candidates.enumerated().filter { $0.offset != owned }.map(\.element)))
        if history.count > 3 { history.removeFirst() }
        promote(time)
        if let cut = path.firstIndex(where: { $0.time > time - 3 }) { path.removeFirst(cut) } else { path.removeAll() }
    }

    private func append(_ c: BallCandidate, _ time: Double, error: Double, to tr: inout Track) {
        tr.hitRate += (1 - tr.hitRate) * 0.15
        tr.roughness += (min(error, 4) - tr.roughness) * 0.25
        tr.obs.append(BallObservation(time: time, position: c.position))
        tr.scoreSum += c.score
        tr.recentScore += (c.score - tr.recentScore) * 0.15
        if tr.obs.count > 180 {
            tr.scoreSum -= tr.meanScore
            tr.obs.removeFirst()
        }
    }

    private func match(_ tr: Track, _ time: Double, _ cs: [BallCandidate], excluding: Int?) -> (index: Int, error: Double)? {
        let predicted = tr.predict(time)
        let dt = time - tr.lastTime, step = tr.velocity.length * dt
        let gate = min(8 * scale + 0.45 * step, 110 * scale)
        var best: (index: Int, error: Double)?, bestCost = Double.infinity
        for (i, c) in cs.enumerated() where i != excluding {
            let d = (c.position - predicted).length
            // 球落地時影子就在旁邊；明顯不像球的候選不能接替一直很像球的目標。
            guard d < gate, tr.obs.count < 8 || c.score > tr.recentScore - 0.5 else { continue }
            let cost = d / gate + 0.5 * (1 - c.score)
            if cost < bestCost { bestCost = cost; best = (i, d / (3 * scale + 0.1 * step)) }
        }
        return best
    }

    /// 三格近似等速的候選點可以開啟一條新假設。
    private mutating func seed(_ time: Double, _ cs: [BallCandidate], _ used: Set<Int>, _ dt: Double) {
        guard history.count >= 2 else { return }
        let b = history[history.count - 1], a = history[history.count - 2]
        guard time - a.time < 0.2 else { return }
        let maxStep = 9000 * scale * dt
        for (i, c) in cs.enumerated() where !used.contains(i) {
            var best: (cost: Double, a: BallCandidate, b: BallCandidate)?
            for q in b.items {
                let v = c.position - q.position
                let speed = v.length
                guard speed > 1.2 * scale, speed < maxStep else { continue }
                let back = q.position - v * ((b.time - a.time) / (time - b.time))
                let tol = 2.5 * scale + 0.15 * speed
                for p in a.items {
                    let d = (p.position - back).length
                    guard d < tol else { continue }
                    let cost = d / tol + (3 - p.score - q.score - c.score) * 0.5
                    if cost < best?.cost ?? .infinity { best = (cost, p, q) }
                }
            }
            if let m = best {
                tracks.append(Track(obs: [BallObservation(time: a.time, position: m.a.position),
                                          BallObservation(time: b.time, position: m.b.position),
                                          BallObservation(time: time, position: c.position)],
                                    scoreSum: m.a.score + m.b.score + c.score,
                                    recentScore: (m.a.score + m.b.score + c.score) / 3))
            }
        }
    }

    private mutating func promote(_ time: Double) {
        let ready = tracks.filter {
            $0.obs.count >= 5 && $0.travel > 14 * scale && $0.velocity.length > 50 * scale
                && $0.meanScore > 0.3 && $0.roughness < 1.5 && time - $0.lastTime < 0.05
        }.sorted { $0.quality > $1.quality }

        for t in ready {
            if let p = primary {
                // 目前的球仍被穩定追蹤時不換；若它幾乎停住而另一顆快速移動，則是新的來球。
                let lost = time - p.lastTime > 0.045
                let stalled = p.velocity.length < 60 * scale && t.velocity.length > 300 * scale
                guard lost || stalled || t.quality > p.quality + 0.25 else { continue }
            }
            // 優先找能合理延續舊路徑的；球剛消失時，不相干的軌跡（例如球員肢體）不得搶位。
            if splice(t) {
                adopt(t)
                return
            }
        }
        if let best = ready.first, time - (path.last?.time ?? -.infinity) > 0.3 {
            pathID += 1
            path = best.obs
            adopt(best)
        }
    }

    private mutating func adopt(_ t: Track) {
        primary = t
        primaryQuality = t.quality
        tracks.removeAll { $0.obs.last == t.obs.last }
    }

    /// 把新軌跡接到舊路徑上。舊路徑尾端可能誤吃了幾個雜點，因此逐一回溯尋找合理的接點；
    /// 但只有品質優於舊軌跡者才能刪除舊觀測，否則雜訊會吃掉真球。
    /// 都不合理時回傳 false，視為另一顆球。
    private mutating func splice(_ tr: Track) -> Bool {
        for drop in 0..<min(tr.quality > primaryQuality ? 6 : 1, path.count) {
            let last = path[path.count - 1 - drop]
            let tail = tr.obs.filter { $0.time > last.time }
            guard let first = tail.first, tail.count >= 3 else { continue }
            let gap = max(first.time - last.time, 1.0 / 120)
            guard gap < relinkGap else { return false }
            let speed = max(tr.velocity.length, 600 * scale)
            guard (first.position - last.position).length < 25 * scale + 1.6 * speed * gap else { continue }
            path.removeLast(drop)
            path += tail
            return true
        }
        return false
    }
}
