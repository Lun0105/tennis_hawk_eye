import Foundation

public enum SessionEvent: Equatable, Sendable {
    case lineCall(LineCall)
    case serveStarted
    case decision(Decision, milestones: [MatchMilestone])
    case pending(PendingDecision)
    case resumed
    /// 發球擦網後落在發球區內，依規則重發：不計失誤也不計分。
    case serveReplayed
    /// 依後來的發球修正了先前的判決。announcesScore：這次沒有別的判決會報分。
    case corrected(announcesScore: Bool)
}

/// 裁判的運作方式。
public enum UmpireStyle: Sendable {
    /// 依相機高度選擇。
    case automatic
    /// 逐球判定；相機夠高時落點準，壓線時請人確認。
    case perBall
    /// 逐分推論；相機低、落點不準時，用發球順序與站位反推比分，永遠不停下來等人。
    case sequence
}

/// 供畫面繪製的完整狀態。
public struct SessionSnapshot: Sendable {
    public var time = 0.0
    public var ball: BallObservation?
    public var trail: [BallObservation] = []
    public var players: [TrackedPlayer] = []
    /// 目前（或最近一次）擊球的球員。
    public var hitterID: Int?
    public var lastCall: LineCall?
    public var pending: PendingDecision?
    public var isRallyActive = false
    public var match: MatchEngine
    public var serverSide: CourtSide
    public var serviceBox: CourtRegion
    /// 逐球紀錄；revision 不變時內容也不變。
    public var rallies: [RallyRecord] = []
    public var ralliesRevision = 0
}

/// 串起追蹤、落點、裁判與計分。非執行緒安全，請固定在同一個佇列使用。
public final class MatchSession {
    public let camera: CameraModel
    private var tracker: BallTracker
    private var analyzer: FlightAnalyzer
    private var playerTracker: PlayerTracker
    private var referee: Referee
    public private(set) var match: MatchEngine
    public private(set) var log: RallyLog
    private var now = 0.0
    private var hitterID: Int?
    private var lastCall: LineCall?
    private var flushed = false
    /// 逐分推論的裁判；使用逐球判定時為 nil。
    private var sequence: SequenceUmpire?
    /// 逐分推論中，各次發球的判讀與逐球紀錄。
    private var readings: [Int: (reading: RallyReading, record: Int?)] = [:]
    private var verdicts: [ScoreDecoder.Step] = []
    /// 推論的起點：開賽時，或最近一次人工修改後。
    private var origin: MatchEngine
    private var wonAt: Double?
    private var ballTrack: Int?
    private var ballTrail: [BallObservation] = []
    /// 測試與現場調校用：輸出每個飛行事件與裁判反應。
    var debugLog: ((String) -> Void)?
    var debugTracker: BallTracker { tracker }

    public init(camera: CameraModel, match: MatchEngine, config: Referee.Config = .init(), log: RallyLog = .init(), style: UmpireStyle = .automatic) {
        self.camera = camera
        self.match = match
        self.log = log
        tracker = BallTracker(imageWidth: camera.width,
                              minimumGravity: 9.81 * camera.focal / max(camera.depth(Vec3(0, Court.halfLength + 5, 0)), 1))
        analyzer = FlightAnalyzer(camera: camera)
        playerTracker = PlayerTracker(format: match.rules.format)
        referee = Referee(format: match.rules.format)
        referee.config = config
        origin = match
        if style == .sequence || style == .automatic && camera.position.z < Self.lowCamera {
            sequence = SequenceUmpire(camera: camera, match: match)
        }
        prepareServe(delay: 0)
    }

    /// 是否使用逐分推論。
    public var infersFromSequence: Bool { sequence != nil }

    /// 低於這個高度（公尺）時，遠端的落點看不準，改用逐分推論。
    static let lowCamera = 2.0

    private func side(of team: Team) -> CourtSide { team == match.state.nearTeam ? .near : .far }
    private func team(on side: CourtSide) -> Team { side == .near ? match.state.nearTeam : match.state.nearTeam.other }

    private func prepareServe(delay: Double) {
        guard match.state.winner == nil else { return }
        referee.prepareServe(server: side(of: match.servingTeam), court: match.state.serveCourt, notBefore: now + delay)
    }

    // MARK: 影格輸入

    public func updatePlayers(time: Double, boxes: [ImageRect]) {
        playerTracker.process(time: time, boxes: boxes, camera: camera)
    }

    public func process(time: Double, candidates: [BallCandidate]) -> [SessionEvent] {
        guard time > now else { return [] }
        now = time
        if sequence != nil { return processSequence(time, candidates) }
        tracker.process(time: time, candidates: candidates)
        log.observe(tracker.path, now: time)
        guard match.state.winner == nil else { return [] }

        var out: [RefereeOutput] = []
        let lost = (tracker.current.map { time - $0.time } ?? .infinity) > 0.1
        if !lost { flushed = false }
        let flush = lost && !flushed
        if !lost || flush {
            if let e = analyzer.analyze(path: tracker.path, pathID: tracker.pathID, flush: flush) {
                let r = handle(e)
                debugLog?("\(e) → \(r) [\(referee.phase) hitter \(referee.lastHitter)]")
                out += r
            }
        }
        if flush { flushed = true }
        if !lost, ballReturned() { referee.returned(time: time) }
        let speed = tracker.velocity.length / camera.width
        out += referee.tick(time: time, ballInFlight: !lost && speed > 0.08)
        return out.flatMap(consume)
    }

    // MARK: 逐分推論

    private func processSequence(_ time: Double, _ candidates: [BallCandidate]) -> [SessionEvent] {
        // 比賽結束後再觀察一陣子：若其實還沒結束，下一次發球會讓比分修正回來。
        if let wonAt, time - wonAt > 30 { return [] }
        let update = sequence!.process(time: time, candidates: candidates)
        updateTrail(time)
        if let h = sequence!.hitter { markHitter(side: h, near: nil) }
        return follow(update)
    }

    /// 影片播完時，判讀最後一球。
    public func finish() -> [SessionEvent] {
        guard sequence != nil, wonAt == nil else { return [] }
        return follow(sequence!.finish(time: now))
    }

    private func updateTrail(_ time: Double) {
        if let t = sequence!.visibleBall(now: time, preferring: ballTrack), let p = t.samples.last, p.time > ballTrail.last?.time ?? -.infinity {
            if t.id != ballTrack {
                // 換到另一段軌跡：離得太遠就不要連成一線。
                if let q = ballTrail.last, (p.position - q.position).length > 0.12 * camera.width { ballTrail = [] }
                ballTrack = t.id
            }
            ballTrail.append(BallObservation(time: p.time, position: p.position))
        }
        if let first = ballTrail.first, time - first.time > 3 { ballTrail.removeAll { time - $0.time > 1 } }
        log.observe(ballTrail, now: time)
    }

    private func follow(_ u: SequenceUmpire.Update) -> [SessionEvent] {
        var out: [SessionEvent] = []
        for b in u.finished { out += conclude(b) }
        if let s = u.started {
            log.begin(at: s.time, match: match)
            out.append(.serveStarted)
        }
        return out
    }

    private func conclude(_ b: SequenceUmpire.Ball) -> [SessionEvent] {
        let best = sequence!.decoder.best, id = b.serve.id
        guard let step = best.steps.last(where: { $0.id == id }) else { return [] }
        if log.openID == nil { log.begin(at: b.serve.time, match: match) }
        var record = log.openID
        if step.verdict == .notServe {
            log.discardOpen()
            record = nil
        } else {
            log.close(marks: marks(b.reading), reason: b.reading.shots.count > 1 ? .noReturn : .serveOut, now: now)
        }
        readings[id] = (b.reading, record)

        let revised = best.steps.filter { $0.id != id } != verdicts
        verdicts = best.steps
        match = best.match
        wonAt = match.state.winner == nil ? nil : wonAt ?? now
        let (decision, milestones) = rewriteLog(best.steps, latest: id)
        prepareServe(delay: 0)
        debugLog?("ball \(b.serve.time) → \(step.verdict) revised \(revised)")

        var out: [SessionEvent] = []
        if let c = b.reading.call, step.verdict != .notServe { lastCall = c; out.append(.lineCall(c)) }
        var scored = false
        switch step.verdict {
        case .notServe: break
        case .replay: out.append(.serveReplayed)
        case .outcome:
            guard let decision else { break }
            out.append(.decision(decision, milestones: milestones))
            scored = match.state.faults == 0
        }
        if revised { out.insert(.corrected(announcesScore: !scored), at: scored ? 0 : out.count) }
        return out
    }

    /// 依目前最可能的推論，從頭改寫每一球的紀錄；回傳最新一球的判決。
    private func rewriteLog(_ steps: [ScoreDecoder.Step], latest: Int) -> (Decision?, [MatchMilestone]) {
        var m = origin, result: (Decision?, [MatchMilestone]) = (nil, [])
        for s in steps {
            let before = m
            var milestones: [MatchMilestone] = [], decision: Decision?, winner: Team?
            let known = s.id.flatMap { readings[$0] }
            var status = RallyRecord.Status.decided
            switch s.verdict {
            case .outcome(let o):
                if let i = s.eventIndex { milestones = m.apply(match.events[i]) }
                decision = known?.reading.decision(o, confidence: sequence!.decoder.confidence(of: s.id!))
                if m.state.pointsPlayed > before.state.pointsPlayed {
                    switch o {
                    case .fault: winner = before.servingTeam.other
                    case .point(let side): winner = side == .near ? before.state.nearTeam : before.state.nearTeam.other
                    }
                }
            case .replay:
                status = .replayed
                decision = Decision(outcome: .fault, reason: .netCord, call: nil)
            case .notServe: status = .revoked
            }
            if let r = known?.record {
                log.revise(r, status: status, decision: decision, winner: winner, eventIndex: s.eventIndex, before: before)
            }
            if s.id == latest { result = (decision, milestones) }
        }
        return result
    }

    private func marks(_ r: RallyReading) -> [RallyMark] {
        var out: [RallyMark] = []
        for (i, s) in r.shots.enumerated() where !s.isHidden {
            out.append(RallyMark(time: s.time, kind: .hit(team(on: s.by), isServe: i == 0), imagePosition: s.arcs.first?.samples.first?.position))
        }
        if let c = r.call, c.time > r.shots.last!.time {
            out.append(RallyMark(time: c.time, kind: .bounce(r.netProbability > 0.5 ? nil : c), imagePosition: camera.project(Vec3(c.position.x, c.position.y, 0))))
        }
        return out
    }

    /// 人工修改比分後，以新的比分為準重新開始推論。
    private func restartSequence() {
        guard sequence != nil else { return }
        sequence!.reset(match: match, ignoringBefore: now)
        origin = match
        readings = [:]
        verdicts = []
        wonAt = match.state.winner == nil ? nil : now
    }

    // MARK: 逐球判定

    private func handle(_ e: FlightEvent) -> [RefereeOutput] {
        switch e {
        case .bounce(let b):
            if let side = b.hitter { markHitter(side: side, near: nil) }
            let wasPending = isPending
            var wasServe = false
            if case .serveInFlight = referee.phase { wasServe = true }
            let out = referee.bounce(b, fromOverhead: wasAboveServer(before: b.time))
            // 沒看到擊球瞬間的發球，由落地時間回推。
            if out.contains(.serveStarted) { log.begin(at: b.time - 0.8, match: match) }
            if !wasPending || out.contains(.resumed) {
                let hitter = b.hitter ?? CourtSide(y: b.position.y).other
                log.inferHit(by: team(on: hitter), isServe: out.contains(.serveStarted) || wasServe, beforeBounce: b.time, imageWidth: camera.width)
                let call = out.lazy.compactMap { if case .call(let c) = $0 { return c } else { return nil } }.first
                log.add(RallyMark(time: b.time, kind: .bounce(call), imagePosition: camera.project(Vec3(b.position.x, b.position.y, 0))))
            }
            return out
        case .kink(let k):
            guard let p = playerTracker.nearest(toImage: k.imagePosition),
                  p.box.distance(to: k.imagePosition) < 0.75 * p.box.height else { return [] }
            markHitter(side: p.side, near: p.id)
            // 發球擊出後在畫面中必定往下走；向上的是拋球。
            let overhead = k.after.y > 0 && k.imagePosition.y < p.box.minY + 0.1 * p.box.height
            let wasPending = isPending
            let out = referee.hit(side: p.side, overhead: overhead, time: k.time)
            if out.contains(.serveStarted) { log.begin(at: k.time, match: match) }
            if !wasPending {
                var isServe = false
                if case .serveInFlight = referee.phase { isServe = true }
                if !isServe || (p.side == side(of: match.servingTeam) && overhead) {
                    log.add(RallyMark(time: k.time, kind: .hit(team(on: p.side), isServe: isServe), imagePosition: k.imagePosition))
                }
            }
            return out
        }
    }

    private var isPending: Bool {
        if case .pending = referee.phase { return true } else { return false }
    }

    private func wasAboveServer(before t: Double) -> Bool {
        let server = side(of: match.servingTeam)
        let boxes = playerTracker.players.filter { $0.side == server }.map(\.box)
        return tracker.path.contains { o in
            // 發球擊球點約為身高的 1.5 倍；低機位時一般來回球也會貼著頭頂飛過，因此要求明顯高出頭部。
            t - o.time > 0.3 && t - o.time < 1.4 && boxes.contains {
                o.position.y < $0.minY - 0.15 * $0.height && $0.distance(to: o.position) < 0.8 * $0.height
            }
        }
    }

    /// 不靠深度就能確定的「球已飛回去」：
    /// - 落在遠端後，影像位置低於網子底部連線，只有近端上空的球才可能如此。
    /// - 落在近端 0.9 秒後仍在網頂連線以上，表示正往遠端飛（自然彈跳早已落下或出畫面）。
    private func ballReturned() -> Bool {
        guard let wait = referee.awaitingReturn, let ball = tracker.current else { return false }
        let elapsed = ball.time - wait.since, h = Court.halfLength
        let z = wait.side == .far ? 0.0 : Court.netPostHeight
        guard let a = camera.project(Vec3(-h, 0, z)), let b = camera.project(Vec3(h, 0, z)) else { return false }
        let netY = a.y + (b.y - a.y) * (ball.position.x - a.x) / (b.x - a.x)
        let margin = 0.006 * camera.width
        return wait.side == .far
            ? elapsed > 0.25 && ball.position.y > netY + margin
            : elapsed > 0.9 && ball.position.y < netY - margin
    }

    private func markHitter(side: CourtSide, near id: Int?) {
        if let id { hitterID = id; return }
        let candidates = playerTracker.players.filter { $0.side == side }
        if candidates.contains(where: { $0.id == hitterID }) { return }
        hitterID = candidates.first?.id
    }

    private func consume(_ o: RefereeOutput) -> [SessionEvent] {
        switch o {
        case .call(let c):
            lastCall = c
            return [.lineCall(c)]
        case .serveStarted: return [.serveStarted]
        case .resumed: return [.resumed]
        case .pending(let p):
            log.markPending(p, now: now)
            return [.pending(p)]
        case .decision(let d):
            return [settle(d)]
        }
    }

    /// overturning：改判時沿用同一筆逐球紀錄。
    private func settle(_ d: Decision, overturning: Bool = false) -> SessionEvent {
        let before = match
        let milestones: [MatchMilestone]
        switch d.outcome {
        case .fault: milestones = match.apply(.fault)
        case .point(let s): milestones = match.apply(.pointWon(team(on: s)))
        }
        var winner: Team?
        if match.state.pointsPlayed > before.state.pointsPlayed {
            switch d.outcome {
            case .fault: winner = before.servingTeam.other
            case .point(let s): winner = s == .near ? before.state.nearTeam : before.state.nearTeam.other
            }
        }
        let index = match.events.count - 1
        if overturning {
            log.overturn(d, winner: winner, eventIndex: index)
        } else {
            log.settle(d, winner: winner, eventIndex: index, before: before, now: now)
        }
        restartSequence()
        prepareServe(delay: 1.5)
        return .decision(d, milestones: milestones)
    }

    // MARK: 人工操作

    /// 確認待定判決，或在任何時候直接給定結果。
    public func resolve(_ outcome: RallyOutcome) -> SessionEvent? {
        guard match.state.winner == nil else { return nil }
        return settle(Decision(outcome: outcome, reason: .manual, call: nil))
    }

    /// 重打：不計分，回到等待發球（失誤次數保留）。
    public func replay() {
        log.markReplayed(now: now)
        restartSequence()
        prepareServe(delay: 1.0)
    }

    /// 使用者打開回放時停止倒數，以免看到一半就自動判決。
    public func holdPending() { referee.holdPending() }

    /// 放棄進行中的一球（例如中途重新校正）。
    public func discardRally() { log.discardOpen() }

    public func takeClipRequests() -> [ClipRequest] { log.takeRequests() }

    public func undo() {
        if match.undo() != nil { log.undo(eventIndex: match.events.count) } else { log.discardOpen() }
        restartSequence()
        prepareServe(delay: 1.0)
    }

    /// 改判：把上一個判決換成另一種結果。發球失誤改判為發球方得分以外，
    /// 若其實比賽應繼續，請用 undo。
    public func overturnLast() -> SessionEvent? {
        guard let last = match.events.last else { return nil }
        switch last {
        case .pointWon(let t):
            match.undo()
            return settle(Decision(outcome: .point(side(of: t.other)), reason: .manual, call: nil), overturning: true)
        case .fault:
            undo()
            return nil
        default:
            return nil
        }
    }

    public func adjust(_ event: MatchEvent) {
        match.apply(event)
        log.discardOpen()
        restartSequence()
        prepareServe(delay: 1.0)
    }

    public func updateConfig(_ c: Referee.Config) { referee.config = c }

    public var snapshot: SessionSnapshot {
        var s = SessionSnapshot(match: match, serverSide: side(of: match.servingTeam), serviceBox: referee.serviceBox)
        s.time = now
        if sequence != nil {
            if let b = ballTrail.last, now - b.time < 0.12 {
                s.ball = b
                s.trail = ballTrail.filter { now - $0.time < 0.6 }
            }
        } else if let b = tracker.current, now - b.time < 0.12 {
            s.ball = b
            s.trail = tracker.path.filter { now - $0.time < 0.6 }
        }
        s.players = playerTracker.players
        s.hitterID = hitterID
        s.lastCall = lastCall
        s.rallies = log.records
        s.ralliesRevision = log.revision
        if case .pending(let p) = referee.phase { s.pending = p }
        switch referee.phase {
        case .rally, .serveInFlight: s.isRallyActive = true
        default: s.isRallyActive = sequence?.isRallyActive ?? false
        }
        return s
    }
}
