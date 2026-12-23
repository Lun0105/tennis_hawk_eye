import Foundation

/// 以「一連串發球」為單位的裁判：逐格收集弧線，認出發球，死球後立刻給出目前最可能的比分，
/// 之後若下一次發球顯示前面判錯，再回頭修正。永遠不會停下來等人。
struct SequenceUmpire: Sendable {
    /// 已經判讀完的一球。
    struct Ball: Sendable {
        var serve: ServeSighting
        var reading: RallyReading
    }

    struct Update: Sendable {
        /// 剛認出的發球。
        var started: ServeSighting?
        /// 剛判讀完的球；decoder 已納入它。
        var finished: [Ball] = []
    }

    let reader: PointReader
    private(set) var decoder: ScoreDecoder
    private(set) var tracker: ArcTracker
    private(set) var arcs: [FlightArc] = []
    /// 正在進行的發球。
    private(set) var open: ServeSighting?
    private var openShots: [Shot] = []
    private var refits: [Int: (x: Double, arc: FlightArc?)] = [:]
    private var lastServeTime = -Double.infinity
    private var ignoreBefore = -Double.infinity
    private var lastAnalysis = -Double.infinity
    private var isDirty = false

    /// 多久沒有新的來回就算死球：對手最晚約在落地後 1.8 秒內回擊，再加上弧線收尾的時間。
    private static let silence = 2.3

    init(camera: CameraModel, match: MatchEngine) {
        reader = PointReader(camera: camera, format: match.rules.format)
        decoder = ScoreDecoder(match: match)
        tracker = ArcTracker(width: camera.width, height: camera.height)
    }

    var isRallyActive: Bool { open != nil }
    /// 進行中這一球目前由誰打出；不在來回中則為 nil。
    var hitter: CourtSide? { openShots.last?.by }

    /// 畫面上最像球的一條軌跡；盡量沿用 id 指定的那一條，避免標示跳來跳去。
    func visibleBall(now: Double, preferring id: Int?) -> ArcTracker.Track? {
        func weight(_ t: ArcTracker.Track) -> Double {
            let s = t.samples.suffix(12)
            return s.reduce(0) { $0 + $1.score } * (t.id == id ? 1.5 : 1)
        }
        return tracker.tracks.filter { $0.samples.count >= 5 && now - $0.samples.last!.time < 0.1 }.max { weight($0) < weight($1) }
    }

    /// 人工修改比分後重新開始推論；先前的球不再影響結果。
    mutating func reset(match: MatchEngine, ignoringBefore t: Double) {
        decoder = ScoreDecoder(match: match)
        ignoreBefore = t
        open = nil
        openShots = []
    }

    mutating func process(time: Double, candidates: [BallCandidate]) -> Update {
        let u = tracker.process(time: time, candidates: candidates)
        if !u.replaced.isEmpty { arcs.removeAll { u.replaced.contains($0.id) }; isDirty = true }
        for t in u.finished {
            guard var a = reader.fitter.fit(t.samples, n: tracker.length(t)) else { continue }
            a.id = t.id
            guard reader.isPlausible(a) else { continue }
            arcs.insert(a, at: arcs.firstIndex { $0.start > a.start } ?? arcs.endIndex)
            isDirty = true
        }
        guard isDirty || open != nil && time - lastAnalysis > 0.2 else { return Update() }
        isDirty = false
        lastAnalysis = time
        let keep = min(open?.time ?? .infinity, time) - 15
        arcs.removeAll { $0.end < keep }
        return analyze(now: time, isFinal: false)
    }

    /// 影片結束時，把還沒收尾的球判讀完。
    mutating func finish(time: Double) -> Update { analyze(now: time, isFinal: true) }

    private mutating func analyze(now: Double, isFinal: Bool) -> Update {
        var working = arcs
        reader.fitter.markBounces(&working)
        var serves = reader.serves(in: working).filter { $0.time > max(lastServeTime + 1.2, ignoreBefore) }
        guard !serves.isEmpty else { open = nil; openShots = []; return Update() }

        // 發球用擊球點的先驗重新擬合，再重找彈地。
        for i in serves.indices {
            guard let a = serves[i].arc, let k = working.firstIndex(where: { $0.id == a.id }) else { continue }
            let x = serves[i].x ?? (serves[i].side == .near ? 0 : -0.4)
            if refits[a.id]?.x != x { refits[a.id] = (x, reader.fitter.fitServe(arcs.first { $0.id == a.id } ?? a, side: serves[i].side, x: x)) }
            if let r = refits[a.id]?.arc { working[k] = r }
        }
        reader.fitter.markBounces(&working)
        for i in serves.indices { serves[i].arc = serves[i].arc.map { a in working.first { $0.id == a.id } ?? a } }

        var out = Update()
        for (i, s) in serves.enumerated() {
            let next = i + 1 < serves.count ? serves[i + 1].time - 1.5 : .infinity
            let shots = reader.shots(of: s, in: working, until: next)
            let quiet = reader.quietTime(shots, s)
            // 對手的球還在飛時先別下結論。
            let flying = tracker.tracks.contains { t in
                tracker.length(t) >= 8 && t.samples[0].time < quiet + 1.8 && t.samples[0].time > s.time + 0.3 && now < quiet + Self.silence + 1.5
            }
            if isFinal || next < .infinity || now > quiet + Self.silence && !flying {
                let ball = Ball(serve: s, reading: reader.read(shots, serve: s))
                decoder.add(.init(id: s.id, side: s.side, deuce: reader.deuceEvidence(s), isTossOnly: s.arc == nil, reading: ball.reading),
                            replaysLets: decoder.best.match.rules.replaysLets)
                lastServeTime = s.time
                out.finished.append(ball)
                refits = refits.filter { id, _ in arcs.contains { $0.id == id } }
                if open?.id == s.id { open = nil }
                openShots = []
            } else {
                if open?.id != s.id { out.started = s }
                open = s
                openShots = shots
                return out
            }
        }
        open = nil
        openShots = []
        return out
    }
}
