import Foundation

/// 一分（或一次發球）的結果，以半場表示，與隊伍無關。
public enum RallyOutcome: Equatable, Hashable, Sendable {
    case fault
    case point(CourtSide)
}

public enum DecisionReason: String, Sendable {
    case serveOut, serveNet, netCord, out, net, doubleBounce, noReturn, lineClose, lostBall, serveUnclear, manual
}

public struct Decision: Equatable, Sendable {
    public var outcome: RallyOutcome
    public var reason: DecisionReason
    public var call: LineCall?
    /// 沒有十足把握，之後可能依下一次發球自動修正。
    public var isGuess = false
}

/// 系統沒有把握、等待人確認的判決。
public struct PendingDecision: Equatable, Sendable {
    public var reason: DecisionReason
    /// 最佳猜測。
    public var suggested: RallyOutcome?
    public var options: [RallyOutcome]
    public var call: LineCall?
    /// 到時自動採用建議；nil 表示一直等待。
    public var deadline: Double?
}

public enum RefereeOutput: Equatable, Sendable {
    case call(LineCall)
    case serveStarted
    case decision(Decision)
    case pending(PendingDecision)
    case resumed
}

/// 依「落點＋球的行進方向」推進的裁判狀態機。
/// 每個落點都能由飛行方向得知是誰打的，因此漏看幾次擊球也不會跟錯。
public struct Referee: Sendable {
    public struct Config: Equatable, Sendable {
        /// 需要確認時，等幾秒後自動採用最佳判斷；0 表示一定要人確認。
        public var autoAcceptDelay = 10.0
        /// 球落地後多久沒有回擊就視為得分。
        public var noReturnDelay = 2.5
        public init() {}
    }

    public enum Phase: Equatable, Sendable {
        case awaitingServe
        case serveInFlight(since: Double)
        case rally
        case pending(PendingDecision)
    }

    public private(set) var phase: Phase = .awaitingServe
    public private(set) var lastHitter: CourtSide = .near
    public var config = Config()
    public var judge = LineJudge()

    private let format: MatchFormat
    private var server: CourtSide = .near
    private var court: ServeCourt = .deuce
    private var notBefore = -Double.infinity
    /// 對方半場已有一次有效落地。
    private var bounced = false
    private var lastBounce = -Double.infinity
    private var lastActivity = 0.0
    /// 還沒定案的壓線球，以及當時是誰打的、是不是發球。
    private var closeCall: (call: LineCall, hitter: CourtSide, isServe: Bool)?
    private var isServe = false
    /// 沒看到發球動作、第一個落點又在發球區外：可能是失誤，也可能是漏看發球後的來回球。
    private var doubtfulServe = false
    /// 等待發球時卻看到對手把球打過來的時間：表示發球已漏看。
    private var returnSeen = -Double.infinity

    public init(format: MatchFormat) { self.format = format }

    public mutating func prepareServe(server: CourtSide, court: ServeCourt, notBefore: Double) {
        self.server = server
        self.court = court
        self.notBefore = notBefore
        phase = .awaitingServe
        lastHitter = server
        bounced = false
        closeCall = nil
        isServe = false
        doubtfulServe = false
        returnSeen = -.infinity
    }

    public var serviceBox: CourtRegion { .serviceBox(server: server, court: court) }

    // MARK: 輸入

    /// overhead：擊球點高於球員頭部附近（發球特徵）。
    public mutating func hit(side: CourtSide, overhead: Bool, time: Double) -> [RefereeOutput] {
        switch phase {
        case .awaitingServe:
            guard side == server, overhead, time > notBefore else { return [] }
            phase = .serveInFlight(since: time)
            lastHitter = server
            lastActivity = time
            return [.serveStarted]
        case .serveInFlight:
            // 拋球動作可能先被誤認為擊球；以最後一次為準。
            if side == server, overhead { phase = .serveInFlight(since: time) }
            return []
        case .rally:
            lastActivity = time
            if side != lastHitter {
                lastHitter = side
                bounced = false
                isServe = false
            }
            return []
        case .pending:
            return []
        }
    }

    /// 球在有效落地後又飛回擊球方半場：即使漏看擊球瞬間，也確定對手已回擊。
    public mutating func returned(time: Double) {
        guard phase == .rally, bounced else { return }
        lastHitter = lastHitter.other
        bounced = false
        isServe = false
        lastActivity = time
    }

    /// 等待回擊中的落點：(半場, 時間)；沒有則為 nil。
    var awaitingReturn: (side: CourtSide, since: Double)? {
        phase == .rally && bounced ? (lastHitter.other, lastBounce) : nil
    }

    /// - fromOverhead: 這顆球不久前是否出現在發球員頭頂附近，用來認出掛網的發球。
    public mutating func bounce(_ b: BounceEvent, fromOverhead: Bool = false) -> [RefereeOutput] {
        let hitter = b.hitter
        let side = CourtSide(y: b.position.y)

        switch phase {
        case .awaitingServe:
            if b.time > notBefore, side == server, fromOverhead, abs(b.position.y) < 4 {
                return [.serveStarted] + finish(.fault, .serveNet, nil)
            }
            if b.time > notBefore, hitter == server.other, side == server, b.incoming.length > 8 { returnSeen = b.time }
            guard b.time > notBefore, hitter == server, side != server, looksLikeServe(b) else { return [] }
            let call = judge.judge(b.position, sigma: b.sigma, time: b.time, region: serviceBox)
            if call.verdict == .out, !fromOverhead || b.time - returnSeen < 3 {
                // 先當作比賽仍在進行，之後沒有人回擊才當成失誤；不要在來回中途打斷。
                phase = .rally
                lastHitter = server
                isServe = true
                doubtfulServe = true
                bounced = true
                lastBounce = b.time
                lastActivity = b.time
                closeCall = nil
                return [.serveStarted, .call(call)]
            }
            return [.serveStarted] + judgeServe(b)
        case .serveInFlight:
            lastActivity = b.time
            if side == server {
                // 對手打過來的快球：發球落點漏看了，但比賽已在進行。碰網彈回的球慢得多。
                if hitter == server.other, b.incoming.length > 8 {
                    phase = .rally
                    lastHitter = server
                    return rallyBounce(b, hitter, side)
                }
                return finish(.fault, .serveNet, nil)
            }
            return judgeServe(b)
        case .pending(let p):
            // 還在等確認時球仍被打回來：代表比賽繼續，先前的球視為好球。
            // 同方向的球若隔了 2 秒以上，表示中間漏看了一來一回。
            guard p.reason != .lostBall, let hitter, side != hitter, b.incoming.length > 8,
                  hitter != lastHitter || b.time - lastBounce > 2 else { return [] }
            phase = .rally
            bounced = false
            closeCall = nil
            return [.resumed] + rallyBounce(b, hitter, side)
        case .rally:
            return rallyBounce(b, hitter, side)
        }
    }

    /// 每格呼叫；ballInFlight 表示畫面上仍追到快速移動的球。
    public mutating func tick(time: Double, ballInFlight: Bool) -> [RefereeOutput] {
        switch phase {
        case .awaitingServe:
            return []
        case .serveInFlight(let since):
            guard time - since > 3 else { return [] }
            return askServe(time)
        case .rally:
            // 高吊球可能超過 2.5 秒才落地；只要還看得到就等，但最多 5 秒。
            let idle = time - lastActivity
            guard idle > config.noReturnDelay, !ballInFlight || idle > 5 else { return [] }
            if let c = closeCall { return askLine(c, time) }
            if doubtfulServe, isServe { return askServe(time) }
            if bounced {
                return ask(.noReturn, .point(lastHitter), [.point(lastHitter), .point(lastHitter.other)], nil, time)
            }
            // 最後一拍沒看到落地：多半是掛網或飛出畫面。
            return ask(.lostBall, .point(lastHitter.other), [.point(lastHitter), .point(lastHitter.other)], nil, time)
        case .pending(let p):
            guard let deadline = p.deadline, time >= deadline, let s = p.suggested else { return [] }
            return finish(s, p.reason, p.call, isGuess: p.reason != .noReturn)
        }
    }

    /// 使用者正在看回放：停止倒數，一直等到人工決定。
    public mutating func holdPending() {
        guard case .pending(var p) = phase else { return }
        p.deadline = nil
        phase = .pending(p)
    }

    // MARK: 判決

    private func looksLikeServe(_ b: BounceEvent) -> Bool {
        guard let h = b.heightAtHitterBaseline else { return false }
        return h > 1.7 && h < 4.5 && b.incoming.length > 11
    }

    private mutating func judgeServe(_ b: BounceEvent) -> [RefereeOutput] {
        let call = judge.judge(b.position, sigma: b.sigma, time: b.time, region: serviceBox)
        if call.verdict == .out { return [.call(call)] + finish(.fault, .serveOut, call) }
        phase = .rally
        lastHitter = server
        isServe = true
        startBounce(call)
        return [.call(call)]
    }

    private mutating func startBounce(_ call: LineCall) {
        bounced = true
        lastBounce = call.time
        lastActivity = call.time
        closeCall = call.verdict == .uncertain ? (call, lastHitter, isServe) : nil
    }

    private mutating func rallyBounce(_ b: BounceEvent, _ hitter: CourtSide?, _ side: CourtSide) -> [RefereeOutput] {
        lastActivity = b.time
        if let hitter, hitter != lastHitter {
            if hitter == side {
                // 飛向自己半場外側卻落在自己半場：例如碰網彈回，視同未過網。
                if !bounced { return finish(.point(hitter.other), .net, nil) }
            } else {
                lastHitter = hitter
                bounced = false
                isServe = false
            }
        }
        // 兩次落地間隔太久，中間必定漏看了一來一回。
        if bounced, b.time - lastBounce > 2.0, side != lastHitter, hitter == lastHitter { bounced = false }

        if bounced {
            // 第二次落地。落在擊球方半場表示接球方回球未過網以外的情況，仍由擊球方得分。
            if let c = closeCall { return askLine(c, b.time) }
            if doubtfulServe, isServe { return askServe(b.time) }
            return finish(.point(lastHitter), .doubleBounce, nil)
        }
        if side == lastHitter { return finish(.point(lastHitter.other), .net, nil) }

        let call = judge.judge(b.position, sigma: b.sigma, time: b.time, region: .half(side, format))
        if call.verdict == .out { return [.call(call)] + finish(.point(lastHitter.other), .out, call) }
        startBounce(call)
        return [.call(call)]
    }

    private mutating func askServe(_ time: Double) -> [RefereeOutput] {
        ask(.serveUnclear, .fault, [.fault, .point(server), .point(server.other)], nil, time)
    }

    private mutating func askLine(_ c: (call: LineCall, hitter: CourtSide, isServe: Bool), _ time: Double) -> [RefereeOutput] {
        // 落地後對手若有揮拍等動作，會被當成擊球而改掉 lastHitter；得分要算給打出這顆壓線球的人。
        lastHitter = c.hitter
        isServe = c.isServe
        let call = c.call
        let bad: RallyOutcome = isServe ? .fault : .point(lastHitter.other)
        let good: RallyOutcome = .point(lastHitter)
        return ask(.lineClose, call.bestGuessIn ? good : bad, [good, bad], call, time)
    }

    private mutating func ask(_ reason: DecisionReason, _ suggested: RallyOutcome?, _ options: [RallyOutcome],
                              _ call: LineCall?, _ time: Double) -> [RefereeOutput] {
        // 沒有回擊的情況相當明確，只短暫等待；壓線則給足時間討論。
        var deadline: Double?
        if suggested != nil {
            if reason == .noReturn { deadline = time + 1.5 }
            else if config.autoAcceptDelay > 0 { deadline = time + config.autoAcceptDelay }
        }
        let p = PendingDecision(reason: reason, suggested: suggested, options: options, call: call, deadline: deadline)
        phase = .pending(p)
        return [.pending(p)]
    }

    private mutating func finish(_ outcome: RallyOutcome, _ reason: DecisionReason, _ call: LineCall?, isGuess: Bool = false) -> [RefereeOutput] {
        phase = .awaitingServe
        notBefore = .infinity // 直到 prepareServe 才接受下一次發球
        return [.decision(Decision(outcome: outcome, reason: reason, call: call, isGuess: isGuess))]
    }
}
