import Foundation

public struct BallObservation: Equatable, Sendable {
    public var time: Double
    public var position: Vec2
    public init(time: Double, position: Vec2) { self.time = time; self.position = position }
}

/// 從每格的候選點中找出真正的球：同時維持多條假設軌跡，每條依「對數似然比」累積證據——
/// 預測得越準、附近平常越少雜點，這一格就越能證明它是球。觀眾席裡碰巧連成線的雜點因此
/// 得不到分數，空曠處的快球則三、四格就能確認。擊球或彈地造成的轉折會接續到同一條路徑。
public struct BallTracker: Sendable {
    struct Track: Sendable {
        var obs: [BallObservation]
        /// 累積證據；隨時間淡忘，跟丟後才降得下來。
        var evidence: Double
        /// 近期候選分數（像不像球）的指數平均。
        var recentScore: Double
        var hits = 3
        var lastTime: Double { obs.last!.time }

        /// 最近數點的等加速度最小平方外插；點數少時退回等速。
        func predict(_ t: Double) -> (position: Vec2, velocity: Vec2) {
            let r = obs.suffix(obs.count >= 5 ? 6 : 3)
            let quadratic = r.count >= 5
            // 以 t 為原點，常數項就是預測位置、一次項是速度。
            var s = [Double](repeating: 0, count: 5), bx = [0.0, 0.0, 0.0], by = bx
            for o in r {
                let u = o.time - t
                var p = 1.0
                for k in 0..<5 { s[k] += p; if k < 3 { bx[k] += p * o.position.x; by[k] += p * o.position.y }; p *= u }
            }
            if quadratic {
                let c0 = s[2] * s[4] - s[3] * s[3], c1 = s[2] * s[3] - s[1] * s[4], c2 = s[1] * s[3] - s[2] * s[2]
                let det = s[0] * c0 + s[1] * c1 + s[2] * c2
                if abs(det) > 1e-18 {
                    let d1 = s[0] * s[4] - s[2] * s[2], d2 = s[1] * s[2] - s[0] * s[3]
                    func solve(_ b: [Double]) -> (Double, Double) {
                        ((c0 * b[0] + c1 * b[1] + c2 * b[2]) / det, (c1 * b[0] + d1 * b[1] + d2 * b[2]) / det)
                    }
                    let x = solve(bx), y = solve(by)
                    return (Vec2(x.0, y.0), Vec2(x.1, y.1))
                }
            }
            let det = s[0] * s[2] - s[1] * s[1]
            guard abs(det) > 1e-15 else { return (obs.last!.position, Vec2(0, 0)) }
            func solve(_ b: [Double]) -> (Double, Double) { ((s[2] * b[0] - s[1] * b[1]) / det, (s[0] * b[1] - s[1] * b[0]) / det) }
            let x = solve(bx), y = solve(by)
            return (Vec2(x.0, y.0), Vec2(x.1, y.1))
        }
        var velocity: Vec2 { predict(lastTime).velocity }
        var travel: Double {
            let r = obs.suffix(12)
            return (r.last!.position - r.first!.position).length
        }
        /// 慢慢移動卻沒有往下的加速度：遠端走動的人頭、手或滾動的球。
        /// 往遠處飛的球因透視也可能接近等速，但影像速度遠高於走路，因此只檢查慢速目標。
        func isCreeping(speed limit: Double, gravity: Double) -> Bool {
            let r = obs[obs.partitioningIndex { $0.time >= lastTime - 0.42 }...]
            guard r.count >= 6, lastTime - r.first!.time > 0.3 else { return false }
            guard (r.last!.position - r.first!.position).length < limit * (lastTime - r.first!.time) else { return false }
            // 二次擬合的二次項：先去掉常數與一次項的影響。
            let n = Double(r.count), m = r.reduce(0) { $0 + $1.time } / n
            var s2 = 0.0, s3 = 0.0, s4 = 0.0, y0 = 0.0, y1 = 0.0, y2 = 0.0
            for o in r {
                let u = o.time - m, y = o.position.y
                s2 += u * u; s3 += u * u * u; s4 += u * u * u * u
                y0 += y; y1 += u * y; y2 += u * u * y
            }
            let a = s4 - s2 * s2 / n - s3 * s3 / s2
            guard a > 0 else { return false }
            return 2 * (y2 - s2 * y0 / n - s3 * y1 / s2) / a < 0.45 * gravity
        }
        /// 停在原地 0.4 秒以上：不是飛行中的球，而是地上的球或背景變化。
        func isStill(_ limit: Double) -> Bool {
            let r = obs[obs.partitioningIndex { $0.time >= lastTime - 0.4 }...]
            guard r.count >= 6, lastTime - r.first!.time > 0.3 else { return false }
            return r.allSatisfy { ($0.position - r.first!.position).length < limit }
        }
    }

    /// 以 1920 寬為基準的像素縮放。
    private let scale: Double
    private let area: Double
    /// creepSpeed：遠端底線處 3.5 m/s（快走）的影像速度。
    private let minimumGravity: Double, creepSpeed: Double
    private(set) var tracks: [Track] = []
    private var history: [(time: Double, items: [BallCandidate])] = []
    private(set) var primary: Track?
    /// 目前路徑累積的證據，跨越彈地與擊球延續並隨時間淡忘；剛接回的球才不會立刻被雜訊搶走。
    private var chain = 0.0, chainTime = 0.0
    /// 目前影格間隔（平滑後）；許多時限以格數計，30fps 影片才不會只漏一格就被當成跟丟。
    private var interval = 1.0 / 60

    /// 已確認的球路徑（跨越彈地與擊球），只保留最近 3 秒。
    public private(set) var path: [BallObservation] = []
    /// 路徑中途改接新軌跡時遞增，下游據此重置分析。
    public private(set) var pathID = 0

    /// 解析度再低，定位誤差仍約半個像素，因此尺度設有下限。
    /// - minimumGravity: 球在最遠處時，重力在影像上造成的加速度（像素／秒²）；未知時傳 0 即不檢查。
    public init(imageWidth: Double, minimumGravity: Double = 0) {
        self.minimumGravity = minimumGravity
        creepSpeed = minimumGravity * 3.5 / 9.81
        scale = max(imageWidth / 1920, 0.45)
        area = imageWidth * imageWidth * 0.5
    }

    private var maxGap: Double { max(0.17, 5 * interval) }
    private let relinkGap = 0.45
    /// 累積到這個程度才視為球。
    private let confirmation = 11.0

    public var current: BallObservation? { path.last }

    /// 目前影像速度（像素／秒）。
    public var velocity: Vec2 { primary?.velocity ?? Vec2(0, 0) }

    public mutating func process(time: Double, candidates: [BallCandidate]) {
        guard time > (history.last?.time ?? -.infinity) else { return }
        let dt = history.last.map { time - $0.time } ?? 1.0 / 60
        interval += (min(max(dt, 1.0 / 240), 0.1) - interval) * 0.1
        let clutter = candidates.map { density(at: $0.position, time, candidates.count) }

        if var p = primary {
            if let m = match(p, time, candidates, clutter) {
                append(candidates[m.index], time, gain: m.gain, to: &p)
                path.append(p.obs.last!)
            } else {
                p.evidence -= 1.5
            }
            // 不放開靜止目標的話，下一顆飛來的球會被忽略。
            let resting = p.isStill(3 * scale) || creeps(p)
            chain = resting ? 0 : max(p.evidence, 0)
            chainTime = time
            primary = time - p.lastTime > maxGap || resting ? nil : p
        }

        var next: [Track] = []
        for var tr in tracks {
            if let m = match(tr, time, candidates, clutter) {
                append(candidates[m.index], time, gain: m.gain, to: &tr)
                if tr.evidence > -2 { next.append(tr) }
            } else if time - tr.lastTime < (tr.hits >= 6 ? maxGap : 2.6 * interval) {
                tr.evidence -= 1.5
                next.append(tr)
            }
        }
        next += seeds(time, candidates, clutter, dt)
        tracks = []
        for tr in next.sorted(by: { $0.evidence > $1.evidence }) where tracks.count < 80 {
            let tail = tr.obs.suffix(2)
            if !tracks.contains(where: { $0.obs.suffix(2) == tail }) { tracks.append(tr) }
        }
        history.append((time, candidates))
        if let cut = history.firstIndex(where: { $0.time > time - 1.2 }), cut > 0, history.count > 3 { history.removeFirst(cut) }
        promote(time)
        if let cut = path.firstIndex(where: { $0.time > time - 3 }) { path.removeFirst(cut) } else { path.removeAll() }
    }

    private func creeps(_ t: Track) -> Bool {
        minimumGravity > 0 && t.isCreeping(speed: creepSpeed, gravity: minimumGravity)
    }

    /// 這個位置平常每格、每平方像素出現多少雜點。略過最近 0.25 秒，以免把球自己的軌跡算進去。
    private func density(at p: Vec2, _ time: Double, _ count: Int) -> Double {
        let radius = 14 * scale
        var n = 0, frames = 0
        for h in history where time - h.time > 0.25 {
            frames += 1
            for c in h.items where abs(c.position.x - p.x) < radius && abs(c.position.y - p.y) < radius { n += 1 }
        }
        let overall = Double(count + 2) / area
        guard frames > 0 else { return overall }
        return max(Double(n) / (Double(frames) * 4 * radius * radius), overall)
    }

    private func append(_ c: BallCandidate, _ time: Double, gain: Double, to tr: inout Track) {
        // 約半秒前的證據權重降為三分之一，舊的好表現不能一直掩護之後的雜訊。
        tr.evidence = tr.evidence * exp(-(time - tr.lastTime) / 0.45) + gain
        tr.hits += 1
        tr.obs.append(BallObservation(time: time, position: c.position))
        tr.recentScore += (c.score - tr.recentScore) * 0.15
        if tr.obs.count > 180 { tr.obs.removeFirst() }
    }

    private func gain(error: Double, sigma: Double, clutter: Double, score: Double) -> Double {
        let g = log(1 / (2 * .pi * sigma * sigma * clutter)) - error * error / (2 * sigma * sigma)
        return min(g, 7) + 5 * (score - 0.35)
    }

    private func match(_ tr: Track, _ time: Double, _ cs: [BallCandidate], _ clutter: [Double]) -> (index: Int, gain: Double)? {
        let (predicted, v) = tr.predict(time)
        let dt = time - tr.lastTime, step = v.length * dt
        // 定位雜訊＋外插誤差：點數少、漏格久時較大。
        let sigma = (tr.obs.count >= 6 ? 1.6 : 2.2) * scale + (tr.obs.count >= 5 ? 0.06 : 0.1) * step + 60 * scale * max(dt - interval, 0)
        let gate = min(3.5 * sigma, 110 * scale)
        var best: (index: Int, gain: Double)?
        for (i, c) in cs.enumerated() {
            let d = (c.position - predicted).length
            // 球落地時影子就在旁邊；明顯不像球的候選不能接替一直很像球的目標。
            guard d < gate, tr.obs.count < 8 || c.score > tr.recentScore - 0.5 else { continue }
            let g = gain(error: d, sigma: sigma, clutter: clutter[i], score: c.score) - 4 * misalignment(c, v, dt)
            if g > best?.gain ?? -.infinity { best = (i, g) }
        }
        return best
    }

    /// 曝光期間球會拖出一條線，方向必與飛行方向相同；不符者多半是肢體或球拍。0 為相符或無法判斷。
    private func misalignment(_ c: BallCandidate, _ v: Vec2, _ dt: Double) -> Double {
        guard let s = c.streak, v.length * dt > 6 * scale, s.length > 6 * scale else { return 0 }
        let cosine = abs(s.dot(v)) / (s.length * v.length)
        return cosine > 0.9 ? 0 : 0.9 - cosine
    }

    /// 三格近似等速的候選點可以開啟一條新假設。
    private func seeds(_ time: Double, _ cs: [BallCandidate], _ clutter: [Double], _ dt: Double) -> [Track] {
        guard history.count >= 2 else { return [] }
        let b = history[history.count - 1], a = history[history.count - 2]
        guard time - a.time < 0.2 else { return [] }
        let maxStep = 9000 * scale * dt
        var out: [Track] = []
        for (i, c) in cs.enumerated() {
            var best: (gain: Double, a: BallCandidate, b: BallCandidate)?
            for q in b.items {
                let v = c.position - q.position
                let speed = v.length
                guard speed > 1.2 * scale, speed < maxStep else { continue }
                let back = q.position - v * ((b.time - a.time) / (time - b.time))
                let sigma = 1.6 * scale + 0.06 * speed
                let u = v * (1 / (time - b.time))
                for p in a.items {
                    let d = (p.position - back).length
                    guard d < 2.5 * sigma else { continue }
                    let g = gain(error: d, sigma: sigma, clutter: clutter[i], score: c.score) + 3 * (p.score + q.score - 0.7)
                        - 4 * (misalignment(p, u, dt) + misalignment(q, u, dt) + misalignment(c, u, dt))
                    if g > best?.gain ?? -.infinity { best = (g, p, q) }
                }
            }
            if let m = best {
                // 任兩點都能連成線，真正的證據從第三點才開始；先扣掉湊巧的可能。
                out.append(Track(obs: [BallObservation(time: a.time, position: m.a.position),
                                       BallObservation(time: b.time, position: m.b.position),
                                       BallObservation(time: time, position: c.position)],
                                 evidence: m.gain - 5, recentScore: (m.a.score + m.b.score + c.score) / 3))
            }
        }
        return out
    }

    private mutating func promote(_ time: Double) {
        let ready = tracks.filter {
            $0.obs.count >= 5 && $0.recentScore > 0.3 && $0.evidence > confirmation && $0.travel > 14 * scale && $0.velocity.length > 50 * scale
                && time - $0.lastTime < max(0.05, 2.2 * interval) && $0.obs.last != primary?.obs.last
        }
        var best: (track: Track, value: Double, continues: Bool)?
        for t in ready where !creeps(t) {
            // 能合理延續舊路徑的（彈地、擊球後）優先；不相干的軌跡要明顯更有把握才能取代。
            let continues = joint(t) != nil
            if !continues, t.evidence < 1.8 * confirmation { continue }
            let value = t.evidence + (continues ? 12 : 0)
            if value > best?.value ?? -.infinity { best = (t, value, continues) }
        }
        guard var b = best else { return }
        let inherited = chain * exp(-(time - chainTime) / 0.45)
        if !b.continues, b.track.evidence < inherited + 6 { return }
        if let p = primary {
            let lost = time - p.lastTime > max(0.045, 1.5 * interval)
            let stalled = p.velocity.length < 60 * scale && b.track.velocity.length > 300 * scale
            guard lost && b.continues || stalled || b.track.evidence > p.evidence + 6 else { return }
        }
        if let j = joint(b.track) {
            path.removeLast(j.drop)
            path += j.tail
            b.track.evidence = max(b.track.evidence, inherited)
        } else {
            pathID += 1
            path = b.track.obs
        }
        adopt(b.track)
    }

    private mutating func adopt(_ t: Track) {
        primary = t
        tracks.removeAll { $0.obs.last == t.obs.last }
    }

    /// 新軌跡接到舊路徑上的接點。舊路徑尾端可能誤吃了幾個雜點，因此逐一回溯尋找合理的位置；
    /// 但只有證據強於舊軌跡者才能刪除舊觀測，否則雜訊會吃掉真球。都不合理時為 nil，視為另一顆球。
    private func joint(_ tr: Track) -> (drop: Int, tail: [BallObservation])? {
        for drop in 0..<min(tr.evidence > (primary?.evidence ?? 0) ? 6 : 1, path.count) {
            let last = path[path.count - 1 - drop]
            let tail = tr.obs.filter { $0.time > last.time }
            guard let first = tail.first, tail.count >= 3 else { continue }
            let gap = max(first.time - last.time, 1.0 / 120)
            guard gap < relinkGap else { return nil }
            let speed = max(tr.velocity.length, 600 * scale)
            guard (first.position - last.position).length < 25 * scale + 1.6 * speed * gap else { continue }
            return (drop, tail)
        }
        return nil
    }
}
