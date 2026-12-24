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
        case .netCord: return "發球擦網"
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

    /// 單一拍的判定，例如「第一發 失誤 · 掛網」「界外約 40 公分（推測）」。
    public static func ballCall(_ c: BallCall) -> String {
        c.isServe ? "\(c.attempt.map(ordinal) ?? "發球") \(verdict(c))" : verdict(c)
    }

    /// 只有結果，不含第幾發。
    static func verdict(_ c: BallCall) -> String {
        var s: String
        switch c.kind {
        case .good: s = "界內"
        case .net: s = "掛網"
        case .netCord: s = "擦網重發"
        case .out:
            s = c.point == nil ? "沒看到落點" : "界外"
            if let l = c.landing, l.verdict == .out, l.margin < 0 {
                s += l.margin <= -1 ? String(format: "約 %.1f 公尺", -l.margin) : "約 \(max(Int((-l.margin * 10).rounded()) * 10, 10)) 公分"
            }
        }
        if c.isServe, c.kind == .out || c.kind == .net { s = "失誤 · \(s)" }
        return s + (c.isGuess ? "（推測）" : "")
    }

    /// 誰的第幾發，例如「小明 第一發」。
    public static func server(_ s: ServeStatus) -> String { "\(s.name) \(ordinal(s.attempt))" }

    public static func stage(_ s: ServeStatus) -> String {
        switch s.stage {
        case .waiting: return "等待發球"
        case .inFlight: return "發球中"
        case .called(let c): return verdict(c)
        }
    }

    public static func serveStatus(_ m: MatchEngine) -> String {
        let court = m.state.serveCourt == .deuce ? "右區" : "左區"
        let n = m.rules.serveAttempts
        guard n > 1 else { return "\(m.server.name) 發球 · \(court)" }
        return "\(m.server.name) \(ordinal(m.state.faults + 1)) · \(court)"
    }

    /// 第幾發；一分可設定的發球機會最多 5 次。
    private static func ordinal(_ n: Int) -> String { "第\(["一", "二", "三", "四", "五"][min(max(n, 1), 5) - 1])發" }

    /// 發球機會用完時的說法。
    static func faultLimit(_ m: MatchEngine) -> String {
        switch m.rules.serveAttempts {
        case 1: return "失誤"
        case 2: return "雙誤"
        case let n: return "發球失誤達 \(n) 次"
        }
    }

    // MARK: 逐球紀錄

    public static func title(_ r: RallyRecord, in m: MatchEngine) -> String {
        let n = m.rules.serveAttempts
        return "第 \(r.point) 分" + (n > 1 ? " · " + ordinal(r.attempt) : "")
    }

    /// 這一球如何結束；回合有結束時一定會寫出得分的隊伍。
    public static func result(_ r: RallyRecord, in m: MatchEngine) -> String {
        switch r.status {
        case .pending: return "等待確認"
        case .replayed: return r.decision?.reason == .netCord ? letReplay : "重打，不計分"
        case .revoked: return "判決已復原"
        case .decided: break
        }
        guard let d = r.decision else { return "" }
        let guess = d.isGuess ? "推測 · " : ""
        var why = d.call.map { $0.verdict == .uncertain ? reason(d.reason) : call($0) } ?? reason(d.reason)
        if d.reason == .lineClose { why = "壓線" }
        if let w = r.winner {
            let limit = d.outcome == .fault && m.rules.serveAttempts > 1 ? "\(faultLimit(m)) · " : ""
            return "\(guess)\(limit)\(why) · \(name(of: w, in: m)) 得分"
        }
        return "\(guess)發球失誤 · \(why) · 還有 \(m.rules.serveAttempts - r.attempt) 次機會"
    }

    /// 判決當下的橫幅；一分結束時明確寫出「回合結束」。match 為判決後的狀態。
    public static func banner(_ d: Decision, near: Team, match m: MatchEngine) -> String {
        let why = d.call.flatMap { $0.verdict == .out ? call($0) : nil } ?? reason(d.reason)
        let guess = d.isGuess ? "推測 · " : ""
        guard d.outcome == .fault else { return "\(guess)回合結束 · \(why) · \(outcome(d.outcome, near: near, in: m))" }
        let left = m.rules.serveAttempts - m.state.faults
        return guess + (m.state.faults > 0 ? "發球失誤 · \(why) · 還有 \(left) 次機會" : "回合結束 · \(why) · \(faultLimit(m))")
    }

    public static func serverInferred(_ t: Team, in m: MatchEngine) -> String { "改由 \(name(of: t, in: m)) 先發球" }

    public static let letReplay = "發球擦網 · 重發，不扣機會"

    public static func mark(_ k: RallyMark, in m: MatchEngine) -> String {
        switch k.kind {
        case .hit(let t, let isServe): return "\(name(of: t, in: m)) \(isServe ? "發球" : "擊球")"
        case .bounce(let c): return c.map { "落地 · \(call($0))" } ?? "落地"
        }
    }

    /// 語音播報；沒有需要說的則為 nil。match 為事件發生後的狀態。
    public static func speech(for e: SessionEvent, match m: MatchEngine) -> String? {
        switch e {
        case .serverInferred(let t): return serverInferred(t, in: m)
        case .serveReplayed: return "擦網，重發"
        case .corrected(let score): return score ? "更正比分，\(m.spokenScore)" : "更正前面的判決"
        case .pending(let p):
            // 沒有回擊會在一兩秒內自動給分，不必打斷。
            return p.reason == .noReturn ? nil : reason(p.reason)
        case .decision(let d, let milestones):
            var parts: [String] = []
            switch d.reason {
            case .serveOut, .serveNet: parts.append(d.outcome == .fault && m.state.faults > 0 ? "失誤" : faultLimit(m))
            case .out: parts.append("出界")
            default: break
            }
            if m.rules.serveAttempts == 1, d.outcome == .fault { parts = ["失誤"] }
            for x in milestones {
                switch x {
                case .doubleFault: if !parts.contains(faultLimit(m)) { parts.append(faultLimit(m)) }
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
