import Foundation

/// 以「一連串發球」為單位的裁判：逐格收集弧線，認出發球，死球後立刻給出目前最可能的比分，
/// 之後若下一次發球顯示前面判錯，再回頭修正。永遠不會停下來等人。
struct SequenceUmpire: Sendable {
    /// 已經判讀完的一球。
    struct Ball: Sendable {
        var serve: ServeSighting
        var reading: RallyReading
        /// 這一球中每一拍的判定。
        var calls: [BallCall] = []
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
    /// 最近結束的軌跡，包含太短或不像完整飛行而未列入 arcs 的，用來找彈起的球。
    private var recentTracks: [ArcTracker.Track] = []
    private var motionDetector = ServeMotionDetector()
    private var motions: [ServeMotion] = []
    /// 正在進行的發球。
    private(set) var open: ServeSighting?
    private var openShots: [Shot] = []
    /// 進行中這一球每一拍的判定，以及沒認出發球時單獨的擊球。
    private(set) var calls: [BallCall] = []
    private(set) var looseCalls: [BallCall] = []
    private var refits: [Int: (x: Double, arc: FlightArc?)] = [:]
    private var lastServeTime = -Double.infinity
    private var ignoreBefore = -Double.infinity
    private var lastAnalysis = -Double.infinity
    private var closedAt = -Double.infinity
    private var isDirty = false

    /// 落地後多久沒有新的來回就算死球。已明確掛網或出界時不必久等；
    /// 再短就會搶在對手回擊之前判決（以實拍練習賽驗證過）。
    private static func patience(_ last: BallCall?) -> Double {
        guard let last, last.kind != .good, !last.isGuess else { return 1.5 }
        return 0.8
    }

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

    /// 近端球員的姿勢；認出發球動作後，下一格就會納入判斷。
    mutating func observe(_ pose: BodyPose, height: Double, position: Vec2) {
        guard let m = motionDetector.process(pose, height: height, position: position) else { return }
        motions.append(m)
        isDirty = true
    }

    mutating func process(time: Double, candidates: [BallCandidate]) -> Update {
        let u = tracker.process(time: time, candidates: candidates)
        recentTracks.removeAll { t in u.replaced.contains(t.id) || time - t.samples.last!.time > 8 }
        recentTracks += u.finished
        if !u.replaced.isEmpty { arcs.removeAll { u.replaced.contains($0.id) }; isDirty = true }
        for t in u.finished {
            guard var a = reader.fitter.fit(t.samples, n: tracker.length(t)) else { continue }
            a.id = t.id
            guard reader.isPlausible(a) else { continue }
            arcs.insert(a, at: arcs.firstIndex { $0.start > a.start } ?? arcs.endIndex)
            isDirty = true
        }
        guard isDirty || time - lastAnalysis > 0.2 && (open != nil || arcs.contains { $0.landingTime > lastAnalysis - 0.4 }) else { return Update() }
        isDirty = false
        lastAnalysis = time
        let keep = min(open?.time ?? .infinity, time) - 15
        arcs.removeAll { $0.end < keep }
        motions.removeAll { $0.time < keep }
        return analyze(now: time, isFinal: false)
    }

    /// 影片結束時，把還沒收尾的球判讀完。
    mutating func finish(time: Double) -> Update { analyze(now: time, isFinal: true) }

    /// 很久沒有人發球時，檢查比賽是否其實已經結束。
    mutating func concludeMatch(now: Double, after limit: Double) -> Bool {
        open == nil && decoder.concludeMatch(now: now, after: limit)
    }

    private mutating func analyze(now: Double, isFinal: Bool) -> Update {
        var working = arcs
        reader.fitter.markBounces(&working)
        var serves = reader.serves(in: working, motions: motions).filter { $0.time > max(lastServeTime + 1.2, ignoreBefore) }
        guard !serves.isEmpty else { open = nil; openShots = []; calls = []; judgeLoose(working, now: now); return Update() }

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
        calls = []
        for (i, sighting) in serves.enumerated() {
            var s = sighting
            let next = i + 1 < serves.count ? serves[i + 1].time - 1.5 : .infinity
            let shots = reader.shots(of: s, in: working, until: next)
            if !shots[0].isHidden { s.rebound = rebound(of: reader.primary(shots[0]), now: now) }
            let quiet = reader.quietTime(shots, s)
            let wait = Self.patience(reader.calls(shots, serve: s, now: .infinity).last)
            // 對手的球還在飛時先別下結論。
            let flying = tracker.tracks.contains { t in
                tracker.length(t) >= 8 && t.samples[0].time < quiet + 1.8 && t.samples[0].time > s.time + 0.3 && now < quiet + 3.8
            }
            if isFinal || next < .infinity || now > quiet + wait && !flying {
                let ball = Ball(serve: s, reading: reader.read(shots, serve: s), calls: reader.calls(shots, serve: s, now: .infinity))
                closedAt = max(quiet, s.time)
                decoder.add(.init(id: s.id, time: s.time, side: s.side, deuce: reader.deuceEvidence(s), isTossOnly: s.arc == nil, reading: ball.reading),
                            replaysLets: decoder.best.match.rules.replaysLets)
                lastServeTime = s.time
                out.finished.append(ball)
                refits = refits.filter { id, _ in arcs.contains { $0.id == id } }
                if open?.id == s.id { open = nil }
                openShots = []
            } else {
                // 同一次發球可能先由動作、後由拋球認出，識別碼會換，不要重複開始。
                let isSame = open.map { $0.id == s.id || $0.side == s.side && abs($0.time - s.time) < 1.2 } ?? false
                if !isSame { out.started = s }
                open = s
                openShots = shots
                calls = reader.calls(shots, serve: s, now: now)
                looseCalls = []
                return out
            }
        }
        open = nil
        openShots = []
        judgeLoose(working, now: now)
        return out
    }

    /// 發球落地後有沒有看到它彈起。看到就立刻採用；沒看到則要等到該出現的時間過了才算。
    private func rebound(of a: FlightArc, now: Double) -> Bool? {
        if reader.fitter.sawRebound(of: a, in: recentTracks + tracker.tracks, length: tracker.length) { return true }
        return now > a.landingTime + 0.75 ? false : nil
    }

    /// 不在來回中的擊球也判定，讓使用者知道系統有看到球；拋球之後的球要等發球分析完，不在這裡處理。
    private mutating func judgeLoose(_ arcs: [FlightArc], now: Double) {
        looseCalls = arcs.filter { $0.start > max(closedAt, ignoreBefore) }.compactMap { reader.looseCall($0, now: now) }
    }
}
