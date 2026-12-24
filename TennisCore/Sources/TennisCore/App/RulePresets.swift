import Foundation

/// 可以存成組合重複使用的規則；不含球員、發球順序與單雙打，那些每場不同。
public struct RuleSet: Codable, Equatable, Sendable {
    public var system: ScoringSystem = .traditional
    public var traditional = TraditionalRules()
    public var rally = RallyRules()
    public var serveAttempts = 2
    public var replaysLets: Bool { get { lets ?? true } set { lets = newValue ? nil : false } }
    private var lets: Bool?
    public var switchEnds = true
    public var pointsPerEndSwitch = 6
    public init() {}

    /// 打起來是否相同；沒有用到的那種計分方式不比較。
    public func playsLike(_ o: RuleSet) -> Bool {
        system == o.system && (system == .traditional ? traditional == o.traditional : rally == o.rally)
            && serveAttempts == o.serveAttempts && replaysLets == o.replaysLets
            && switchEnds == o.switchEnds
            && (!switchEnds || pointsPerEndSwitch == o.pointsPerEndSwitch)
    }
}

public struct RulePreset: Codable, Equatable, Identifiable, Sendable {
    /// 名稱不重複，直接作為識別。
    public var id: String { name }
    public var name: String
    public var rules: RuleSet
    public init(name: String, rules: RuleSet) { self.name = name; self.rules = rules }
}

/// 內建與使用者儲存的規則組合。日後若新增欄位必須是 optional，否則舊的存檔會讀不出來。
public struct RulePresets: Codable, Equatable, Sendable {
    public private(set) var saved: [RulePreset] = []
    public init() {}

    public static let builtIn: [RulePreset] = {
        var oneSet = RuleSet(), eleven = RuleSet(), practice = RuleSet()
        oneSet.traditional.setsToWin = 1
        eleven.system = .rally
        practice.system = .rally
        practice.rally.pointsPerGame = 6
        practice.serveAttempts = 4
        practice.switchEnds = false
        return [RulePreset(name: "標準三盤兩勝", rules: RuleSet()), RulePreset(name: "一盤決勝", rules: oneSet),
                RulePreset(name: "搶 11 分", rules: eleven), RulePreset(name: "練習賽 6 分（4 次發球）", rules: practice)]
    }()

    /// 與目前規則相同的組合；使用者自己存的優先。
    public func matching(_ r: RuleSet) -> RulePreset? { (saved + Self.builtIn).first { $0.rules.playsLike(r) } }

    /// 同名則更新。名稱空白時自動編號，與內建同名時加註，避免分不清楚。
    @discardableResult
    public mutating func save(_ rules: RuleSet, as name: String) -> RulePreset {
        var n = name.trimmingCharacters(in: .whitespacesAndNewlines)
        if n.isEmpty {
            var i = 1
            while saved.contains(where: { $0.name == "我的規則 \(i)" }) { i += 1 }
            n = "我的規則 \(i)"
        }
        if Self.builtIn.contains(where: { $0.name == n }) { n += "（自訂）" }
        let p = RulePreset(name: n, rules: rules)
        if let i = saved.firstIndex(where: { $0.name == n }) { saved[i] = p } else { saved.append(p) }
        return p
    }

    public mutating func remove(_ name: String) { saved.removeAll { $0.name == name } }
}

extension MatchSetup {
    public var ruleSet: RuleSet {
        get {
            var r = RuleSet()
            r.system = system; r.traditional = traditional; r.rally = rally
            r.serveAttempts = serveAttempts; r.replaysLets = replaysLets; r.switchEnds = switchEnds; r.pointsPerEndSwitch = pointsPerEndSwitch
            return r
        }
        set {
            system = newValue.system; traditional = newValue.traditional; rally = newValue.rally
            serveAttempts = newValue.serveAttempts; replaysLets = newValue.replaysLets; switchEnds = newValue.switchEnds
            pointsPerEndSwitch = newValue.pointsPerEndSwitch
        }
    }
}

extension Phrases {
    /// 收合時顯示的計分摘要。
    public static func scoring(_ r: RuleSet) -> String {
        if r.system == .traditional {
            let t = r.traditional
            let sets = [1: "一盤", 2: "三盤兩勝", 3: "五盤三勝"][t.setsToWin] ?? "先贏 \(t.setsToWin) 盤"
            var parts = [sets, "\(t.gamesPerSet) 局一盤", "\(t.pointsPerGame) 分一局", t.advantage ? "Deuce" : "No-Ad"]
            if t.tiebreakEnabled { parts.append("搶\(t.tiebreakPoints == 7 ? "七" : " \(t.tiebreakPoints)")") }
            if t.setsToWin > 1, t.finalSetMatchTiebreak { parts.append("決勝盤搶\(t.matchTiebreakPoints == 10 ? "十" : " \(t.matchTiebreakPoints)")") }
            return parts.joined(separator: " · ")
        }
        var parts = ["一局 \(r.rally.pointsPerGame) 分"]
        if r.rally.winByTwo { parts.append("領先 2 分" + (r.rally.pointCap > 0 ? "，\(r.rally.pointCap) 分封頂" : "")) }
        if r.rally.gamesToWin > 1 { parts.append("先贏 \(r.rally.gamesToWin) 局") }
        switch r.rally.rotation {
        case .everyPoints(let n): parts.append(n == 1 ? "每分換發球" : "每 \(n) 分換發球")
        case .winnerServes: parts.append("贏球者發球")
        }
        return parts.joined(separator: " · ")
    }

    public static func ends(_ r: RuleSet) -> String {
        guard r.switchEnds else { return "不換邊" }
        return r.pointsPerEndSwitch == 0 ? "依規則換邊，局中不換" : "依規則換邊，搶分時每 \(r.pointsPerEndSwitch) 分"
    }
}
