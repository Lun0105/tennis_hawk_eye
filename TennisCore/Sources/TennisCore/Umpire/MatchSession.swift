import Foundation

public enum SessionEvent: Equatable, Sendable {
    case lineCall(LineCall)
    case serveStarted
    case decision(Decision, milestones: [MatchMilestone])
    case pending(PendingDecision)
    case resumed
    /// 發球擦網後落在發球區內，依規則重發：不計失誤也不計分。
    case serveReplayed
    /// 由實際發球看出開賽前選錯了先發球員，已自動更正。
    case serverInferred(Team)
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
    /// 近端球員最近的姿勢，用來認出發球動作。
    public var pose: BodyPose?
    /// 目前（或最近一次）擊球的球員。
    public var hitterID: Int?
    public var lastCall: LineCall?
    /// 最近幾拍的判定，舊的在前。
    public var calls: [BallCall] = []
    /// 目前這次發球的狀況；比賽結束、最後一發也顯示完後為 nil。
    public var serve: ServeStatus?
    /// 每秒實際處理的影格數；太低時會漏看球。
    public var framesPerSecond = 0.0
    /// 實際發球的人一再和規則對不上，提醒使用者檢查設定。
    public var disagreesWithRules = false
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
    private var pose: BodyPose?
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
    private var readings: [Int: (reading: RallyReading, record: Int?, calls: [BallCall])] = [:]
    private var verdicts: [ScoreDecoder.Step] = []
    /// 推論的起點：開賽時，或最近一次人工修改後。
    private var origin: MatchEngine
    private var wonAt: Double?
    /// 比賽結束是因為久久沒人發球才推定的，可能只是休息。
    private var wonBySilence = false
    /// 逐球判定時，最近幾拍的判定。
    private var recentCalls: [BallCall] = []
    /// 逐球判定時，目前這次發球的判定。
    private var servedCall: BallCall?
    /// 逐分推論時，每次發球是該分的第幾發。
    private var attempts: [Int: Int] = [:]
    /// 最近一次判決的時間，以及當時的發球方；判決後先停留幾秒再換成下一發。
    private var settledAt = -Double.infinity
    private var nextCall = 1
    private var frameInterval = 0.0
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

    /// 需要偵測姿勢的球員：近端最靠後的一位，也就是可能的發球者。不需要時為 nil。
    public var poseSubject: TrackedPlayer? {
        guard sequence != nil, match.state.winner == nil else { return nil }
        return playerTracker.players.filter { $0.side == .near && $0.courtPosition.y < 4 - Court.halfLength && now - $0.lastSeen < 1 }
            .min { $0.courtPosition.y < $1.courtPosition.y }
    }

    public func updatePose(_ p: BodyPose, of player: TrackedPlayer) {
        pose = p
        sequence?.observe(p, height: player.box.height, position: player.courtPosition)
    }

    public func process(time: Double, candidates: [BallCandidate]) -> [SessionEvent] {
        guard time > now else { return [] }
        if now > 0, time - now < 1 { frameInterval += (time - now - frameInterval) * (frameInterval == 0 ? 1 : 0.03) }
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
        if let wonAt, time - wonAt > (wonBySilence ? 300 : 30) { return [] }
        let update = sequence!.process(time: time, candidates: candidates)
        updateTrail(time)
        if let h = sequence!.hitter { markHitter(side: h, near: nil) }
        // 兩分之間偶爾會隔二、三十秒，等久一點才不會提早宣布結束。
        return follow(update) + concludeFromSilence(after: 30)
    }

    /// 影片播完時，判讀最後一球。
    public func finish() -> [SessionEvent] {
        guard sequence != nil, wonAt == nil else { return [] }
        // 影片已經播完，不會再有人發球，不必等那麼久。
        return follow(sequence!.finish(time: now)) + concludeFromSilence(after: 15)
    }

    /// 久久沒有下一次發球，表示最後一分其實結束了比賽。
    private func concludeFromSilence(after limit: Double) -> [SessionEvent] {
        guard wonAt == nil, sequence!.concludeMatch(now: now, after: limit) else { return [] }
        let best = sequence!.decoder.best
        verdicts = best.steps
        match = best.match
        wonAt = now
        wonBySilence = true
        _ = rewriteLog(best.steps, latest: best.steps.last(where: { $0.id != nil })?.id ?? 0)
        prepareServe(delay: 0)
        return [.corrected(announcesScore: true)]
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
        readings[id] = (b.reading, record, b.calls)
        settledAt = now

        let revised = best.steps.filter { $0.id != id } != verdicts
        verdicts = best.steps
        let inferred = Self.inferredServer(best.match, since: origin), before = Self.inferredServer(match, since: origin)
        match = best.match
        wonAt = match.state.winner == nil ? nil : wonAt ?? now
        wonBySilence = false
        let (decision, milestones) = rewriteLog(best.steps, latest: id)
        prepareServe(delay: 0)
        debugLog?("ball \(b.serve.time) → \(step.verdict) revised \(revised)")

        var out: [SessionEvent] = []
        if inferred != before { out.append(.serverInferred(inferred ?? origin.servingTeam)) }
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

    private static func inferredServer(_ m: MatchEngine, since origin: MatchEngine) -> Team? {
        guard m.events.count > origin.events.count, case .setServer = m.events[origin.events.count] else { return nil }
        return origin.servingTeam.other
    }

    /// 依目前最可能的推論，從頭改寫每一球的紀錄；回傳最新一球的判決。
    private func rewriteLog(_ steps: [ScoreDecoder.Step], latest: Int) -> (Decision?, [MatchMilestone]) {
        var m = origin, result: (Decision?, [MatchMilestone]) = (nil, [])
        for s in steps {
            // 自動更正先發球員不屬於任何一球，要先套用。
            if let i = s.eventIndex { while m.events.count < i { m.apply(match.events[m.events.count]) } }
            let before = m
            if let id = s.id { attempts[id] = before.state.faults + 1 }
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
        attempts = [:]
        verdicts = []
        wonAt = match.state.winner == nil ? nil : now
        wonBySilence = false
    }

    /// 畫面要顯示的判定。已結束的球依目前採用的比分改寫，因此後來更正時也會跟著變。
    private var visibleCalls: [BallCall] {
        guard let sequence else { return recentCalls }
        var out: [BallCall] = []
        for s in verdicts.suffix(3) {
            guard let id = s.id, let known = readings[id] else { continue }
            out += Self.settled(known.calls, known.reading, serveID: id, as: s.verdict).map { numbered($0, attempts[id] ?? 1) }
        }
        out += sequence.calls.map { numbered($0, attemptNow(by: $0.hitter)) }
        return Array((out + sequence.looseCalls).suffix(6))
    }

    private func numbered(_ c: BallCall, _ attempt: Int) -> BallCall {
        var c = c
        if c.isServe { c.attempt = attempt }
        return c
    }

    /// 現在由這一邊發球的話是第幾發；和規則推算的發球方不同時，視為新的第一發。
    private func attemptNow(by s: CourtSide) -> Int { side(of: match.servingTeam) == s ? match.state.faults + 1 : 1 }

    private func serverName(_ s: CourtSide) -> String {
        side(of: match.servingTeam) == s ? match.server.name : Phrases.name(of: team(on: s), in: match)
    }

    /// 依目前進度整理發球狀況。上一發的結果在判決後停留 3 秒，再換成等待下一發。
    private func serveStatus(_ calls: [BallCall]) -> ServeStatus? {
        func status(_ s: CourtSide, _ attempt: Int, _ stage: ServeStatus.Stage) -> ServeStatus { .init(name: serverName(s), attempt: attempt, stage: stage) }
        func called(_ c: BallCall) -> ServeStatus { status(c.hitter, c.attempt ?? 1, .called(c)) }
        let server = side(of: match.servingTeam)
        // 比賽結束後不再等下一發，但最後一發的判定仍要顯示。
        let waiting = match.state.winner == nil ? status(server, match.state.faults + 1, .waiting) : nil
        if let sequence {
            if let o = sequence.open {
                if let c = calls.last(where: { $0.isServe && $0.id == o.id }) { return called(c) }
                return status(o.side, attemptNow(by: o.side), .inFlight)
            }
            if now - settledAt < 3, let c = calls.last(where: { $0.isServe && $0.counts }) { return called(c) }
            return waiting
        }
        switch referee.phase {
        case .awaitingServe:
            if now - settledAt < 3, let servedCall { return called(servedCall) }
            return waiting
        case .serveInFlight:
            return status(server, match.state.faults + 1, .inFlight)
        case .rally, .pending:
            return servedCall.map(called) ?? status(server, match.state.faults + 1, .inFlight)
        }
    }

    private static func settled(_ calls: [BallCall], _ r: RallyReading, serveID: Int, as v: ScoreDecoder.Verdict) -> [BallCall] {
        var out = calls
        if v != .notServe, !out.contains(where: \.isServe), let s = r.shots.first {
            // 只看到拋球、沒看到發出去的球：結果是由前後文推得的。
            out.insert(BallCall(id: serveID, time: s.time, hitter: s.by, isServe: true, kind: v == .outcome(.fault) ? .out : .good,
                                point: nil, landing: nil, isGuess: true, counts: true), at: 0)
        }
        let serve = out.firstIndex(where: \.isServe)
        switch v {
        case .notServe:
            for i in out.indices { out[i].counts = false }
        case .replay:
            if let serve { out[serve].kind = .netCord }
        case .outcome(.fault):
            if let serve, out[serve].kind == .good { out[serve].settle(as: (r.serve?.net ?? 0) > 0.5 ? .net : .out) }
        case .outcome(.point(let side)):
            if let serve { out[serve].settle(as: .good) }
            // 最後一拍沒看到時，不能把結果算在前一拍頭上。
            if r.shots.count > 1, r.shots.last?.isHidden == false, let i = out.indices.last, !out[i].isServe {
                if out[i].hitter == side { out[i].settle(as: .good) }
                else if out[i].kind == .good { out[i].settle(as: r.netProbability > 0.5 ? .net : .out) }
            }
        }
        return out
    }

    // MARK: 逐球判定

    private func remember(_ kind: BallCall.Kind, time: Double, hitter: CourtSide, isServe: Bool, point: Vec3?, landing: LineCall?, isGuess: Bool, counts: Bool) {
        recentCalls.append(BallCall(id: nextCall, time: time, hitter: hitter, isServe: isServe, kind: kind, point: point,
                                    landing: landing, isGuess: isGuess, counts: counts, attempt: isServe ? match.state.faults + 1 : nil))
        if isServe { servedCall = recentCalls.last }
        nextCall += 1
        if recentCalls.count > 6 { recentCalls.removeFirst() }
    }

    /// 逐球判定時，每次落地都留下判定；不在比賽中的球也標示，但不計分。
    private func rememberBounce(_ b: BounceEvent, _ out: [RefereeOutput], isServe: Bool, inPlay: Bool) {
        let side = CourtSide(y: b.position.y), hitter = b.hitter ?? side.other
        let p = Vec3(b.position.x, b.position.y, 0)
        for case .decision(let d) in out where d.reason == .net || d.reason == .serveNet {
            return remember(.net, time: b.time, hitter: hitter, isServe: d.reason == .serveNet, point: Vec3(p.x, 0, 0.9), landing: nil, isGuess: d.isGuess, counts: true)
        }
        let call = out.lazy.compactMap { if case .call(let c) = $0 { return c } else { return nil } }.first
        if call == nil {
            // 彈跳後的第二次落地不是新的一拍；慢慢滾動或拋接的球也不判。
            guard side != hitter, b.incoming.length > 8, b.time - (recentCalls.last?.time ?? -.infinity) > 1 else { return }
        }
        let half = Court.halfWidth(match.rules.format)
        let c = call ?? LineJudge().judge(b.position, sigma: b.sigma, time: b.time,
            region: CourtRegion(minX: -half, maxX: half, minY: side == .near ? -Court.halfLength : 0, maxY: side == .near ? 0 : Court.halfLength))
        remember(c.bestGuessIn ? .good : .out, time: b.time, hitter: hitter, isServe: isServe, point: p, landing: c,
                 isGuess: c.verdict == .uncertain, counts: inPlay || call != nil)
    }

    private func handle(_ e: FlightEvent) -> [RefereeOutput] {
        switch e {
        case .bounce(let b):
            if let side = b.hitter { markHitter(side: side, near: nil) }
            let wasPending = isPending
            var wasServe = false
            if case .serveInFlight = referee.phase { wasServe = true }
            var inPlay = false
            if case .awaitingServe = referee.phase {} else { inPlay = true }
            let out = referee.bounce(b, fromOverhead: wasAboveServer(before: b.time))
            if out.contains(.serveStarted) { servedCall = nil }
            rememberBounce(b, out, isServe: wasServe || out.contains(.serveStarted), inPlay: inPlay || out.contains(.serveStarted))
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
            if out.contains(.serveStarted) { log.begin(at: k.time, match: match); servedCall = nil }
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
            // 沒看到落地就判失誤，或先前標成界內：讓發球的判定和判決一致。
            if d.outcome == .fault {
                let kind: BallCall.Kind = d.reason == .serveNet ? .net : .out
                if servedCall == nil {
                    remember(kind, time: now, hitter: side(of: match.servingTeam), isServe: true, point: nil, landing: nil, isGuess: true, counts: true)
                } else if servedCall?.kind == .good {
                    servedCall?.settle(as: kind)
                    if let c = servedCall, let i = recentCalls.firstIndex(where: { $0.id == c.id }) { recentCalls[i] = c }
                }
            }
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
        settledAt = now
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
        s.pose = pose.flatMap { now - $0.time < 0.3 ? $0 : nil }
        s.hitterID = hitterID
        s.lastCall = lastCall
        s.disagreesWithRules = sequence?.decoder.disagreesWithRules ?? false
        let calls = visibleCalls
        s.calls = calls.filter { now - $0.time < 12 }
        s.serve = serveStatus(calls)
        s.framesPerSecond = frameInterval > 0 ? 1 / frameInterval : 0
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
