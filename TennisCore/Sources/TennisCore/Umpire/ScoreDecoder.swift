import Foundation

/// 依比賽規則推斷每一球的結果。單看一球常無法確定，但下一球由誰發、站哪一邊，
/// 會透露上一分是否結束、比數多少；同時保留多種可能的比分，之後的發球自然會修正前面的誤判。
struct ScoreDecoder: Sendable {
    /// 一次發球的證據。
    struct Evidence: Sendable {
        var id: Int
        /// 發球的時間。
        var time: Double
        var side: CourtSide
        var deuce: Double
        var isTossOnly: Bool
        var reading: RallyReading
    }

    enum Verdict: Equatable, Sendable {
        case outcome(RallyOutcome)
        case replay
        /// 不是真的發球（例如練習拋球）。
        case notServe
    }

    struct Step: Equatable, Sendable {
        /// nil 表示推斷中間漏看的一次發球。
        var id: Int?
        var verdict: Verdict
        /// 對應的計分事件位置；沒有計分事件則為 nil。
        var eventIndex: Int?
        /// 發球的人和規則推算的不同。
        var isWrongServer = false
    }

    struct Hypothesis: Sendable {
        var match: MatchEngine
        var score: Double
        var steps: [Step] = []
        /// 上一次發球的時間；中間漏看過一球就不知道了。
        var lastServe: Double?
        /// 上一次發球結束了一分。
        var endedPoint = false
    }

    private(set) var hypotheses: [Hypothesis]
    private static let width = 60

    /// 發球間隔的常態：失誤後很快再發，一分結束後則要撿球、走位。取自 8 局實拍（中位數約 10 與 24 秒）。
    private static let retry = (mean: log(10.0), sigma: 0.4), nextPoint = (mean: log(24.0), sigma: 0.5)
    /// 間隔只能當旁證；有人打得快，有人中途聊天、撿球，影響設上限。
    private static let timingLimit = 1.5

    /// 對數勝算 z 支持「一分已結束」時，某個推論的得分。
    private static func timing(_ z: Double, endedPoint: Bool) -> Double {
        let z = min(max(z, -timingLimit), timingLimit)
        return (endedPoint ? z : 0) - log(1 + exp(z))
    }

    /// 隔了 gap 秒才發下一球。
    static func intervalCost(_ gap: Double, endedPoint: Bool) -> Double {
        func fit(_ p: (mean: Double, sigma: Double)) -> Double {
            let d = (log(gap) - p.mean) / p.sigma
            return -log(p.sigma) - 0.5 * d * d
        }
        return timing(fit(nextPoint) - fit(retry), endedPoint: endedPoint)
    }

    /// 已經等了 wait 秒還沒有人發球。
    static func silenceCost(_ wait: Double, endedPoint: Bool) -> Double {
        func remaining(_ p: (mean: Double, sigma: Double)) -> Double {
            max(0.5 * erfc((log(wait) - p.mean) / p.sigma / 2.0.squareRoot()), 1e-4)
        }
        return timing(log(remaining(nextPoint) / remaining(retry)), endedPoint: endedPoint)
    }

    /// 整場的最後一分沒有下一次發球可以佐證。等了 limit 秒都沒有人再發球，
    /// 而且「比賽已結束」因此成為最可能的推論時，就採用它。之後若又有人發球，比分會自動修正回來。
    mutating func concludeMatch(now: Double, after limit: Double) -> Bool {
        guard best.match.state.winner == nil, let t = best.lastServe, now - t >= limit else { return false }
        func rank(_ h: Hypothesis) -> Double {
            h.score + (h.lastServe.map { Self.silenceCost(max(now - $0, 1), endedPoint: h.endedPoint) } ?? 0)
        }
        guard let top = hypotheses.indices.max(by: { rank(hypotheses[$0]) < rank(hypotheses[$1]) }),
              hypotheses[top].match.state.winner != nil else { return false }
        hypotheses.insert(hypotheses.remove(at: top), at: 0)
        return true
    }

    init(match: MatchEngine) {
        hypotheses = [Hypothesis(match: match, score: 0)]
        // 開賽前選錯先發球員很常見；保留「其實是對方先發」的可能，否則開頭的發球會全被當成不是發球。
        if match.events.isEmpty, match.state.winner == nil,
           let other = match.players.first(where: { $0.team != match.servingTeam }) {
            var swapped = match
            swapped.apply(.setServer(other.id))
            hypotheses.append(Hypothesis(match: swapped, score: -1.5))
        }
    }

    var best: Hypothesis { hypotheses[0] }

    /// 最近 6 次發球裡，有 3 次以上不是規則推算的人發的：多半是規則或發球順序設錯。
    var disagreesWithRules: Bool { best.steps.suffix(6).filter(\.isWrongServer).count >= 3 }

    /// 最佳推論中，某一球的判決有多少把握（0…1）。
    func confidence(of id: Int) -> Double {
        guard let v = best.steps.last(where: { $0.id == id })?.verdict else { return 0 }
        var agree = 0.0, total = 0.0
        for h in hypotheses {
            let w = exp(h.score - best.score)
            total += w
            if h.steps.last(where: { $0.id == id })?.verdict == v { agree += w }
        }
        return agree / total
    }

    /// 合併的依據：對之後有影響的比賽狀態。
    private struct Key: Hashable { var numbers: [Int], near: Team, winner: Team?, court: ServeCourt, tiebreak: Bool }

    private static func key(_ s: MatchState) -> Key {
        Key(numbers: s.points + s.games + s.setsWon + [s.faults, s.serverID], near: s.nearTeam, winner: s.winner, court: s.serveCourt, tiebreak: s.isTiebreak)
    }

    mutating func add(_ e: Evidence, replaysLets: Bool) {
        var next: [Key: Hypothesis] = [:]
        func put(_ h: Hypothesis) {
            let k = Self.key(h.match.state)
            if let old = next[k], old.score >= h.score { return }
            next[k] = h
        }
        func team(_ side: CourtSide, _ m: MatchEngine) -> Team { side == .near ? m.state.nearTeam : m.state.nearTeam.other }
        func advance(_ h: Hypothesis, _ v: Verdict, _ cost: Double, id: Int?, wrong: Bool = false) -> Hypothesis {
            var q = h
            q.score += cost
            var index: Int?
            if case .outcome(let o) = v {
                index = q.match.events.count
                switch o {
                case .fault: q.match.apply(.fault)
                case .point(let s): q.match.apply(.pointWon(team(s, q.match)))
                }
            }
            if v != .notServe {
                q.lastServe = id == nil ? nil : e.time
                q.endedPoint = q.match.state.pointsPlayed > h.match.state.pointsPlayed
            }
            q.steps.append(Step(id: id, verdict: v, eventIndex: index, isWrongServer: wrong))
            return q
        }

        // 看得到發出去的球時，寧可給出判決也不要默默略過；規則設錯時才不會變成整場都不判。
        // 前面可能完全漏看了一次發球或一分。
        var start = hypotheses
        for h in hypotheses where h.match.state.winner == nil {
            for s in [CourtSide.near, .far] { start.append(advance(h, .outcome(.point(s)), -5.5, id: nil)) }
            if h.match.state.faults + 1 < h.match.rules.serveAttempts { start.append(advance(h, .outcome(.fault), -3, id: nil)) }
        }
        let r = e.reading
        for h in start {
            // 第一球之前的拋球常是熱身。
            let idle = !h.steps.contains { $0.verdict != .notServe }
            put(advance(h, .notServe, e.isTossOnly ? (idle ? -2.5 : -3.5) : -9, id: e.id))
            guard h.match.state.winner == nil else { continue }
            let wrong = team(e.side, h.match) != h.match.servingTeam
            var c = wrong ? -6.0 : 0
            c -= log(1 + exp(h.match.state.serveCourt == .deuce ? -e.deuce : e.deuce))
            if let t = h.lastServe, e.time - t > 1 { c += Self.intervalCost(e.time - t, endedPoint: h.endedPoint) }
            func cost(_ p: Double) -> Double { c + log(max(p, 1e-3)) }
            if replaysLets { put(advance(h, .replay, cost(r.replay), id: e.id, wrong: wrong)) }
            put(advance(h, .outcome(.fault), cost(r.fault), id: e.id, wrong: wrong))
            put(advance(h, .outcome(.point(.near)), cost(r.nearWins), id: e.id, wrong: wrong))
            put(advance(h, .outcome(.point(.far)), cost(r.farWins), id: e.id, wrong: wrong))
        }
        hypotheses = Array(next.values.sorted { $0.score > $1.score }.prefix(Self.width))
    }
}
