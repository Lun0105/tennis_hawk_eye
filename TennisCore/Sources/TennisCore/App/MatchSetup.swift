import Foundation

/// 使用者在設定頁決定的一切；整包存檔，下次開啟時沿用。
public struct MatchSetup: Codable, Equatable, Sendable {
    public enum Resolution: String, Codable, CaseIterable, Sendable { case hd, uhd }
    /// medium 為 0.8x：拋球能完整入鏡，遠端的球又不會太小。
    public enum Lens: String, Codable, CaseIterable, Sendable {
        case medium, wide, ultraWide
        /// 水平視角的目標（度）；nil 表示用鏡頭原本的視角。
        public var fieldOfView: Double? { self == .medium ? 69 : nil }
    }

    public private(set) var rules = MatchRules()
    public var players = Player.defaults(for: .singles)
    /// 開賽時站在靠近手機這一側的隊伍。
    public var nearTeam: Team = .a
    public var resolution: Resolution = .uhd
    public var lens: Lens = .medium
    public var speaks = true
    /// 錄下每一球供回放。以 optional 存檔，讀取舊設定時才不會失敗。
    public var recordsReplay: Bool { get { replay ?? true } set { replay = newValue } }
    private var replay: Bool?
    /// 壓線待確認時，幾秒後自動採用最佳判斷；0 為一定等人確認。
    public var autoAcceptDelay = 10.0

    public init() {}

    public var format: MatchFormat {
        get { rules.format }
        set {
            guard newValue != rules.format else { return }
            rules.format = newValue
            // 保留已輸入的名字。
            let names = players.map(\.name)
            players = Player.defaults(for: newValue)
            for i in players.indices where i < names.count { players[i].name = names[i] }
            rules.serveOrder = players.map(\.id)
        }
    }

    public var system: ScoringSystem { get { rules.system } set { rules.system = newValue } }
    public var traditional: TraditionalRules { get { rules.traditional } set { rules.traditional = newValue } }
    public var rally: RallyRules {
        get { rules.rally }
        set {
            let old = rules.rally.pointCap
            rules.rally = newValue
            // 封頂低於目標分數沒有意義：往上調時跳到目標分數，往下調時關閉封頂。
            if newValue.pointCap != 0, newValue.pointCap < newValue.pointsPerGame {
                rules.rally.pointCap = newValue.pointCap < old ? 0 : newValue.pointsPerGame
            }
        }
    }
    public var serveAttempts: Int { get { rules.serveAttempts } set { rules.serveAttempts = newValue } }
    public var replaysLets: Bool { get { rules.replaysLets } set { rules.replaysLets = newValue } }
    public var switchEnds: Bool { get { rules.switchEnds } set { rules.switchEnds = newValue } }
    public var pointsPerEndSwitch: Int { get { rules.pointsPerEndSwitch } set { rules.pointsPerEndSwitch = newValue } }

    /// 第一位發球員。雙打時其餘順序由前兩位決定（兩隊必須交錯），因此選兩個人就涵蓋所有合法順序。
    public var firstServer: Int {
        get { rules.serveOrder[0] }
        set { setOrder(first: newValue, second: rules.serveOrder[1]) }
    }

    public var secondServer: Int {
        get { rules.serveOrder[1] }
        set { setOrder(first: rules.serveOrder[0], second: newValue) }
    }

    /// 第二位發球員的合法人選：第一位的對手。
    public var secondServerChoices: [Player] {
        let team = players.first { $0.id == firstServer }?.team
        return players.filter { $0.team != team }
    }

    private mutating func setOrder(first: Int, second: Int) {
        guard let f = players.first(where: { $0.id == first }) else { return }
        let opponents = players.filter { $0.team != f.team }
        let s = opponents.first { $0.id == second } ?? opponents[0]
        let partners = [f, s].map { p in players.first { $0.team == p.team && $0.id != p.id } }
        rules.serveOrder = ([f, s] + partners.compactMap { $0 }).map(\.id)
    }

    public func makeMatch() throws -> MatchEngine {
        var named = players
        for i in named.indices {
            let n = named[i].name.trimmingCharacters(in: .whitespacesAndNewlines)
            named[i].name = n.isEmpty ? "球員 \(named[i].id + 1)" : n
        }
        return try MatchEngine(rules: rules, players: named, nearTeam: nearTeam)
    }

    public var refereeConfig: Referee.Config {
        var c = Referee.Config()
        c.autoAcceptDelay = autoAcceptDelay
        return c
    }
}
