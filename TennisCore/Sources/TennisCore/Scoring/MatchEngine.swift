import Foundation

public enum MatchEvent: Codable, Equatable, Sendable {
    case pointWon(Team)
    case fault
    /// 手動指定目前發球員，之後從這位球員繼續輪替。
    case setServer(Int)
    case swapEnds
    /// 換另一個發球區（No-Ad 決勝分由接發方選邊時使用）。
    case toggleServeCourt
}

public enum ServeCourt: String, Codable, Sendable { case deuce, ad }

public struct SetScore: Codable, Equatable, Sendable {
    public var games: [Int]
}

public enum MatchMilestone: Equatable, Sendable {
    case doubleFault(Team)
    case gameWon(Team)
    case setWon(Team)
    case matchWon(Team)
    case tiebreakStarted
    case endsSwitched
}

public struct MatchState: Equatable, Sendable {
    public internal(set) var points = [0, 0]
    /// 目前這盤的局數（總分制則為已贏局數）。
    public internal(set) var games = [0, 0]
    public internal(set) var completedSets: [SetScore] = []
    public internal(set) var setsWon = [0, 0]
    public internal(set) var isTiebreak = false
    public internal(set) var faults = 0
    /// 本場已完成的分數（回合）。
    public internal(set) var pointsPlayed = 0
    public internal(set) var nearTeam: Team
    public internal(set) var winner: Team?
    public internal(set) var serverID = 0
    public internal(set) var serveCourt: ServeCourt = .deuce
    var serveBase = 0
    var courtToggled = false
    /// winnerServes 時，各隊最近一次發球在順序中的位置。
    var lastServeIndex: [Int?] = [nil, nil]
}

/// 事件溯源的計分引擎：狀態永遠由事件重算，所以復原只需移除最後一個事件。
public struct MatchEngine: Sendable {
    public let rules: MatchRules
    public let players: [Player]
    public let initialNearTeam: Team
    public private(set) var events: [MatchEvent] = []
    public private(set) var state: MatchState

    public init(rules: MatchRules, players: [Player], nearTeam: Team) throws {
        try rules.validate(players: players)
        self.rules = rules
        self.players = players
        self.initialNearTeam = nearTeam
        self.state = MatchState(nearTeam: nearTeam)
        refreshServe()
    }

    public func team(of playerID: Int) -> Team { players.first { $0.id == playerID }!.team }
    public var servingTeam: Team { team(of: state.serverID) }
    public var server: Player { players.first { $0.id == state.serverID }! }

    @discardableResult
    public mutating func apply(_ event: MatchEvent) -> [MatchMilestone] {
        guard state.winner == nil else { return [] }
        if case .setServer(let id) = event, !rules.serveOrder.contains(id) { return [] }
        events.append(event)
        return reduce(event)
    }

    @discardableResult
    public mutating func undo() -> MatchEvent? {
        guard let removed = events.popLast() else { return nil }
        state = MatchState(nearTeam: initialNearTeam)
        refreshServe()
        for e in events { _ = reduce(e) }
        return removed
    }

    // MARK: 規則

    private mutating func reduce(_ event: MatchEvent) -> [MatchMilestone] {
        var out: [MatchMilestone] = []
        switch event {
        case .fault:
            state.faults += 1
            if state.faults >= rules.serveAttempts {
                if rules.serveAttempts > 1 { out.append(.doubleFault(servingTeam)) }
                award(servingTeam.other, &out)
            }
        case .pointWon(let team):
            award(team, &out)
        case .setServer(let id):
            let i = rules.serveOrder.firstIndex(of: id)!
            state.serveBase = wrap(i - serveOffset)
            state.faults = 0
        case .swapEnds:
            state.nearTeam = state.nearTeam.other
        case .toggleServeCourt:
            state.courtToggled.toggle()
        }
        refreshServe()
        return out
    }

    private mutating func award(_ team: Team, _ out: inout [MatchMilestone]) {
        state.faults = 0
        state.pointsPlayed += 1
        state.courtToggled = false
        state.points[team.rawValue] += 1
        if rules.system == .rally, case .winnerServes = rules.rally.rotation { passServe(to: team) }

        if gameIsWon(by: team) {
            finishGame(team, &out)
        } else if state.isTiebreak || rules.system == .rally {
            let total = state.points[0] + state.points[1]
            if rules.switchEnds, rules.pointsPerEndSwitch > 0, total % rules.pointsPerEndSwitch == 0 {
                switchEnds(&out)
            }
        }
    }

    private func gameIsWon(by team: Team) -> Bool {
        let mine = state.points[team.rawValue], theirs = state.points[team.other.rawValue]
        switch rules.system {
        case .traditional:
            let r = rules.traditional
            if state.isTiebreak { return mine >= tiebreakTarget && mine - theirs >= 2 }
            return mine >= r.pointsPerGame && (!r.advantage || mine - theirs >= 2)
        case .rally:
            let r = rules.rally
            if r.pointCap > 0, mine >= r.pointCap { return true }
            return mine >= r.pointsPerGame && (!r.winByTwo || mine - theirs >= 2)
        }
    }

    private var isDecidingSet: Bool {
        let n = rules.traditional.setsToWin - 1
        return state.setsWon == [n, n]
    }

    private var isMatchTiebreak: Bool {
        rules.system == .traditional && rules.traditional.finalSetMatchTiebreak
            && rules.traditional.setsToWin > 1 && isDecidingSet
    }

    private var tiebreakTarget: Int {
        isMatchTiebreak ? rules.traditional.matchTiebreakPoints : rules.traditional.tiebreakPoints
    }

    private mutating func finishGame(_ team: Team, _ out: inout [MatchMilestone]) {
        out.append(.gameWon(team))
        let t = team.rawValue, o = team.other.rawValue
        let wasTiebreak = state.isTiebreak
        state.games[t] += 1
        state.points = [0, 0]
        state.isTiebreak = false
        if !(rules.system == .rally && rules.rally.rotation == .winnerServes) {
            state.serveBase = wrap(state.serveBase + 1)
        }

        switch rules.system {
        case .rally:
            if state.games[t] >= rules.rally.gamesToWin {
                state.winner = team
                out.append(.matchWon(team))
            } else if rules.switchEnds {
                switchEnds(&out)
            }
        case .traditional:
            let r = rules.traditional
            let shouldSwitch = (state.games[0] + state.games[1]) % 2 == 1
            let setWon = wasTiebreak
                || (state.games[t] >= r.gamesPerSet && state.games[t] - state.games[o] >= 2)
            if setWon {
                state.completedSets.append(SetScore(games: state.games))
                state.games = [0, 0]
                state.setsWon[t] += 1
                out.append(.setWon(team))
                if state.setsWon[t] >= r.setsToWin {
                    state.winner = team
                    out.append(.matchWon(team))
                    return
                }
            }
            if rules.switchEnds, shouldSwitch { switchEnds(&out) }
            if isMatchTiebreak || (r.tiebreakEnabled && state.games == [r.gamesPerSet, r.gamesPerSet]) {
                state.isTiebreak = true
                out.append(.tiebreakStarted)
            }
        }
    }

    private mutating func switchEnds(_ out: inout [MatchMilestone]) {
        state.nearTeam = state.nearTeam.other
        out.append(.endsSwitched)
    }

    private func wrap(_ i: Int) -> Int {
        let n = rules.serveOrder.count
        return ((i % n) + n) % n
    }

    /// 本局內，目前發球者相對於 serveBase 已輪替了幾位。
    private var serveOffset: Int {
        let total = state.points[0] + state.points[1]
        if state.isTiebreak { return (total + 1) / 2 }
        if rules.system == .rally, case .everyPoints(let n) = rules.rally.rotation { return total / n }
        return 0
    }

    private mutating func passServe(to team: Team) {
        let current = wrap(state.serveBase)
        let currentTeam = self.team(of: rules.serveOrder[current])
        state.lastServeIndex[currentTeam.rawValue] = current
        guard currentTeam != team else { return }
        // 該隊上次發球者的下一位隊友；從未發過球則取順序中最先出現的。
        var i = state.lastServeIndex[team.rawValue] ?? current
        repeat { i = wrap(i + 1) } while self.team(of: rules.serveOrder[i]) != team
        state.serveBase = i
    }

    private mutating func refreshServe() {
        state.serverID = rules.serveOrder[wrap(state.serveBase + serveOffset)]
        let even = (state.points[0] + state.points[1]) % 2 == 0
        state.serveCourt = (even != state.courtToggled) ? .deuce : .ad
    }

    // MARK: 顯示

    /// No-Ad 決勝分，或任何下一分即結束本局的平分情況。
    public var isDecidingPoint: Bool {
        rules.system == .traditional && !state.isTiebreak && !rules.traditional.advantage
            && state.points == [rules.traditional.pointsPerGame - 1, rules.traditional.pointsPerGame - 1]
    }

    public func pointText(for team: Team) -> String {
        let mine = state.points[team.rawValue], theirs = state.points[team.other.rawValue]
        guard rules.system == .traditional, !state.isTiebreak, rules.traditional.pointsPerGame == 4 else {
            return "\(mine)"
        }
        if mine >= 3, theirs >= 3 { return mine > theirs ? "AD" : "40" }
        return ["0", "15", "30", "40"][min(mine, 3)]
    }

    /// 給語音播報用，發球方分數在前。
    public var spokenScore: String {
        let s = servingTeam
        let mine = state.points[s.rawValue], theirs = state.points[s.other.rawValue]
        if rules.system == .traditional, !state.isTiebreak {
            let n = rules.traditional.pointsPerGame
            if mine >= n - 1, theirs >= n - 1 {
                if mine == theirs { return rules.traditional.advantage ? "平分" : "決勝分" }
                return mine > theirs ? "發球方佔先" : "接發方佔先"
            }
        }
        if mine == theirs { return "\(pointText(for: s)) 平" }
        return "\(pointText(for: s)) 比 \(pointText(for: s.other))"
    }
}
