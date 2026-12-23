import Foundation

public enum Team: Int, Codable, CaseIterable, Sendable {
    case a = 0, b = 1
    public var other: Team { self == .a ? .b : .a }
}

public enum MatchFormat: String, Codable, CaseIterable, Sendable {
    case singles, doubles
    public var playerCount: Int { self == .singles ? 2 : 4 }
}

public struct Player: Codable, Hashable, Identifiable, Sendable {
    public var id: Int
    public var name: String
    public var team: Team
    public init(id: Int, name: String, team: Team) {
        self.id = id; self.name = name; self.team = team
    }

    /// 單打：0=A、1=B。雙打：0、2=A，1、3=B，剛好是預設的輪替順序。
    public static func defaults(for format: MatchFormat) -> [Player] {
        (0..<format.playerCount).map {
            Player(id: $0, name: "球員 \($0 + 1)", team: $0 % 2 == 0 ? .a : .b)
        }
    }
}

/// 傳統網球制：局 → 盤 → 比賽。
public struct TraditionalRules: Codable, Equatable, Sendable {
    /// 一局要拿幾分才獲勝，標準為 4（15、30、40、Game）。
    public var pointsPerGame = 4
    /// true：平分後需領先 2 分（Deuce／Ad）；false：平分後一分決勝（No-Ad）。
    public var advantage = true
    public var gamesPerSet = 6
    public var tiebreakEnabled = true
    public var tiebreakPoints = 7
    public var setsToWin = 2
    /// 決勝盤改打一個搶分局（例如搶十）。
    public var finalSetMatchTiebreak = false
    public var matchTiebreakPoints = 10
    public init() {}
}

/// 自訂總分制：每球 1 分，先到指定分數者贏一局。
public struct RallyRules: Codable, Equatable, Sendable {
    public enum ServeRotation: Codable, Hashable, Sendable {
        /// 每 N 分換下一位發球。
        case everyPoints(Int)
        /// 贏球的一方發球。
        case winnerServes
    }
    public var pointsPerGame = 11
    public var winByTwo = true
    /// 分數上限，先到即勝；0 表示不設上限。
    public var pointCap = 0
    public var gamesToWin = 1
    public var rotation: ServeRotation = .everyPoints(2)
    public init() {}
}

public enum ScoringSystem: String, Codable, CaseIterable, Sendable {
    case traditional, rally
}

public struct MatchRules: Codable, Equatable, Sendable {
    public var format: MatchFormat = .singles
    public var system: ScoringSystem = .traditional
    public var traditional = TraditionalRules()
    public var rally = RallyRules()
    /// 每一分有幾次發球機會，標準為 2。
    public var serveAttempts = 2
    /// 發球擦網後仍落在發球區內時重發、不扣機會。以 optional 存檔，讀取舊設定時才不會失敗。
    public var replaysLets: Bool { get { lets ?? true } set { lets = newValue ? nil : false } }
    private var lets: Bool?
    /// 球員 id 的發球順序；雙打必須兩隊交錯。
    public var serveOrder: [Int] = [0, 1]
    /// 是否依規則換邊；業餘練習常不換。
    public var switchEnds = true
    /// 搶七與總分制每幾分換邊；0 表示局中不換。
    public var pointsPerEndSwitch = 6

    public init() {}

    public enum ValidationError: Error, Equatable {
        case playerCount, serveOrder, serveOrderMustAlternate, nonPositiveValue, capBelowTarget
    }

    public func validate(players: [Player]) throws {
        guard players.count == format.playerCount,
              players.filter({ $0.team == .a }).count == format.playerCount / 2
        else { throw ValidationError.playerCount }
        guard serveOrder.sorted() == players.map(\.id).sorted() else { throw ValidationError.serveOrder }
        let teams = serveOrder.compactMap { id in players.first { $0.id == id }?.team }
        for i in teams.indices where teams[i] == teams[(i + 1) % teams.count] {
            throw ValidationError.serveOrderMustAlternate
        }
        var values = [serveAttempts]
        switch system {
        case .traditional:
            values += [traditional.pointsPerGame, traditional.gamesPerSet, traditional.setsToWin,
                       traditional.tiebreakPoints, traditional.matchTiebreakPoints]
        case .rally:
            values += [rally.pointsPerGame, rally.gamesToWin]
            if case .everyPoints(let n) = rally.rotation { values.append(n) }
            if rally.pointCap != 0, rally.pointCap < rally.pointsPerGame { throw ValidationError.capBelowTarget }
        }
        guard values.allSatisfy({ $0 > 0 }), pointsPerEndSwitch >= 0 else { throw ValidationError.nonPositiveValue }
    }
}
