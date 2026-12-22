import Foundation

/// 畫面與語音用的文字，集中在此以便測試與修改。
public enum Phrases {
    public static func name(of team: Team, in m: MatchEngine) -> String {
        m.players.filter { $0.team == team }.map(\.name).joined(separator: "／")
    }

    public static func outcome(_ o: RallyOutcome, near: Team, in m: MatchEngine) -> String {
        switch o {
        case .fault: return "發球失誤"
        case .point(let s): return "\(name(of: s == .near ? near : near.other, in: m)) 得分"
        }
    }

    public static func reason(_ r: DecisionReason) -> String {
        switch r {
        case .serveOut: return "發球出界"
        case .serveNet: return "發球掛網"
        case .out: return "出界"
        case .net: return "未過網"
        case .doubleBounce: return "兩次落地"
        case .noReturn: return "沒有回擊"
        case .lineClose: return "壓線，請確認"
        case .lostBall: return "沒看清楚，請給分"
        case .serveUnclear: return "沒看清楚這一發"
        case .manual: return "人工判定"
        }
    }

    /// 例如「界外 12 公分」。
    public static func call(_ c: LineCall) -> String {
        let cm = Int((abs(c.margin) * 100).rounded())
        let distance = cm >= 100 ? String(format: "%.1f 公尺", abs(c.margin)) : "\(cm) 公分"
        switch c.verdict {
        case .in: return "界內"
        case .out: return "界外 \(distance)"
        case .uncertain: return c.bestGuessIn ? "壓線，可能界內" : "壓線，可能界外"
        }
    }

    public static func serveStatus(_ m: MatchEngine) -> String {
        let court = m.state.serveCourt == .deuce ? "右區" : "左區"
        let n = m.rules.serveAttempts
        guard n > 1 else { return "\(m.server.name) 發球 · \(court)" }
        let ordinal = ["第一發", "第二發", "第三發"][min(m.state.faults, 2)]
        return "\(m.server.name) \(ordinal) · \(court)"
    }

    /// 語音播報；沒有需要說的則為 nil。match 為事件發生後的狀態。
    public static func speech(for e: SessionEvent, match m: MatchEngine) -> String? {
        switch e {
        case .pending(let p):
            // 沒有回擊會在一兩秒內自動給分，不必打斷。
            return p.reason == .noReturn ? nil : reason(p.reason)
        case .decision(let d, let milestones):
            var parts: [String] = []
            switch d.reason {
            case .serveOut, .serveNet: parts.append(d.outcome == .fault && m.state.faults > 0 ? "失誤" : "雙誤")
            case .out: parts.append("出界")
            default: break
            }
            if m.rules.serveAttempts == 1, d.outcome == .fault { parts = ["失誤"] }
            for x in milestones {
                switch x {
                case .doubleFault: if !parts.contains("雙誤") { parts.append("雙誤") }
                case .gameWon(let t): if m.state.winner == nil { parts.append("\(name(of: t, in: m)) 贏得這一局") }
                case .setWon(let t): if m.state.winner == nil { parts.append("也拿下這一盤，\(name(of: t, in: m)) 盤數 \(m.state.setsWon[t.rawValue]) 比 \(m.state.setsWon[t.other.rawValue])") }
                case .matchWon(let t): parts.append("比賽結束，\(name(of: t, in: m)) 獲勝")
                case .tiebreakStarted: parts.append("搶七開始")
                case .endsSwitched: if m.state.winner == nil { parts.append("換邊") }
                }
            }
            let scored: Bool = { if case .point = d.outcome { return true } else { return m.state.faults == 0 } }()
            if m.state.winner == nil, scored, m.state.points != [0, 0] { parts.append(m.spokenScore) }
            return parts.isEmpty ? nil : parts.joined(separator: "，")
        case .lineCall, .serveStarted, .resumed:
            return nil
        }
    }
}
