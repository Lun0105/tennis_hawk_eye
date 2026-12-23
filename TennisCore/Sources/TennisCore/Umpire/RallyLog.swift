import Foundation

/// 一球之中的時間點：擊球或落地。
public struct RallyMark: Equatable, Sendable {
    public enum Kind: Equatable, Sendable {
        case hit(Team, isServe: Bool)
        /// 沒有判線的落地（掛網、第二次落地）為 nil。
        case bounce(LineCall?)
    }
    public var time: Double
    public var kind: Kind
    /// 影像座標；無法投影時為 nil。
    public var imagePosition: Vec2?
}

/// 一球的紀錄：從發球到判決。發球失誤與重打也各自成為一筆。
public struct RallyRecord: Equatable, Identifiable, Sendable {
    public enum Status: Equatable, Sendable {
        /// 還在等人確認。
        case pending
        case decided
        /// 重打，不計分。
        case replayed
        /// 判決已被復原。
        case revoked
    }

    public var id: Int
    /// 本場第幾分、這一分的第幾次發球。
    public var point: Int
    public var attempt: Int
    public var serverID: Int
    /// 發球前的比分（A、B）。
    public var points: [String]
    public var games: [Int]
    /// 回放範圍，與影格同一個時間軸。
    public var start: Double
    public var end: Double
    public var status = Status.pending
    public var decision: Decision?
    /// 這一球讓哪一隊得分；發球失誤但還有機會時為 nil。
    public var winner: Team?
    public var marks: [RallyMark] = []
    public var trail: [BallObservation] = []

    /// 這一球是否結束了一分。
    public var endsPoint: Bool { winner != nil }
    public var strokes: Int { marks.filter { if case .hit = $0.kind { return true } else { return false } }.count }

    /// 某一刻的球軌跡，供疊圖使用。
    public func trail(at t: Double, length: Double = 0.6) -> ArraySlice<BallObservation> {
        let lo = trail.partitioningIndex { $0.time >= t - length }
        let hi = trail.partitioningIndex { $0.time > t }
        return trail[lo..<max(lo, hi)]
    }

    /// 前一個／後一個時間點；給「上一拍、下一拍」使用。
    public func mark(after t: Double) -> RallyMark? { marks.first { $0.time > t + 0.02 } }
    public func mark(before t: Double) -> RallyMark? { marks.last { $0.time < t - 0.02 } }
}

/// 需要保存的影像片段；同一個 id 再次出現時以新的為準。
public struct ClipRequest: Equatable, Sendable {
    public var id: Int
    public var start: Double
    public var end: Double
}

/// 逐球紀錄。與計分事件對應，因此改判與復原會反映在同一筆紀錄上。
public struct RallyLog: Sendable {
    /// 發球前保留的秒數，涵蓋拋球。
    static let lead = 2.0
    /// 沒看到發球、直接人工給分時，往回保留的秒數。
    static let manualLookback = 12.0

    public private(set) var records: [RallyRecord] = []
    /// records 每次變動就加一。
    public private(set) var revision = 0

    private var open: RallyRecord?
    private var nextID = 1
    private var requests: [ClipRequest] = []
    private var requested: [Int: ClipRequest] = [:]
    /// 計分事件的位置 → 產生它的紀錄。
    private var owners: [Int: Int] = [:]
    private var buffer: [BallObservation] = []
    /// 判決後還要補上結尾軌跡的紀錄。
    private var unfinished: Int?

    public init() {}

    /// 正在進行的一球從何時起需要影像。
    public var holdStart: Double? { open?.start }
    var isOpen: Bool { open != nil }

    public mutating func takeRequests() -> [ClipRequest] {
        defer { requests = [] }
        return requests
    }

    // MARK: 影格

    mutating func observe(_ path: [BallObservation], now: Double) {
        let last = buffer.last?.time ?? -.infinity
        if let newest = path.last, newest.time > last {
            buffer.append(contentsOf: path[path.partitioningIndex { $0.time > last }...])
        }
        let keep = min(open?.start ?? .infinity, now - Self.manualLookback - Self.lead)
        // 累積一些再清，避免每格搬移陣列。
        if let first = buffer.first, first.time < keep - 5 { buffer.removeAll { $0.time < keep } }
        if let id = unfinished, let i = index(id), now > records[i].end {
            records[i].trail = trail(for: records[i])
            unfinished = nil
            revision += 1
        }
    }

    // MARK: 一球的過程

    mutating func begin(at time: Double, match m: MatchEngine) {
        open = make(start: time - Self.lead, match: m)
    }

    mutating func add(_ mark: RallyMark) {
        guard var r = open else { return }
        if case .hit(let team, let isServe) = mark.kind,
           let i = r.marks.lastIndex(where: { if case .hit = $0.kind { return true } else { return false } }),
           case .hit(let lastTeam, let lastServe) = r.marks[i].kind, lastTeam == team {
            // 拋球可能先被當成發球，以最後一次為準；其他情況同一人不會連打兩拍。
            if isServe, lastServe { r.marks[i] = mark; r.start = mark.time - Self.lead; open = r; return }
            if mark.time - r.marks[i].time < 1.0 { return }
        }
        if case .hit(_, isServe: true) = mark.kind { r.start = mark.time - Self.lead }
        let at = r.marks.firstIndex { $0.time > mark.time } ?? r.marks.endIndex
        r.marks.insert(mark, at: at)
        open = r
    }

    /// 裁判只需要落點與方向，常沒看到擊球瞬間。由落地往回找軌跡轉折最大的一刻，補上這一拍。
    mutating func inferHit(by team: Team, isServe: Bool, beforeBounce time: Double, imageWidth: Double) {
        guard let r = open else { return }
        let previous = r.marks.last { $0.time < time - 0.05 }
        if case .hit(let t, _)? = previous?.kind, t == team { return fillOpponentHit(before: previous!, imageWidth) }
        let from = max(previous.map { $0.time + 0.12 } ?? r.start, isServe ? time - 1.4 : time - 2.5)
        guard let (t, p) = sharpestTurn(from: from, to: time - 0.12, minimum: 0.12 * imageWidth) else { return }
        let mark = RallyMark(time: t, kind: .hit(team, isServe: isServe), imagePosition: p)
        add(mark)
        fillOpponentHit(before: mark, imageWidth)
    }

    /// 兩隊必定輪流擊球；同一隊連續兩拍之間一定漏了對手的一拍。
    private mutating func fillOpponentHit(before mark: RallyMark, _ imageWidth: Double) {
        guard let r = open, case .hit(let team, false) = mark.kind,
              let previous = r.marks.last(where: { $0.time < mark.time }),
              let lastHit = r.marks.last(where: { m in
                  if case .hit = m.kind { return m.time < mark.time } else { return false }
              }), case .hit(team, _) = lastHit.kind,
              // 落地後一秒左右必須擊球，否則會再次落地。遠端的球在畫面上移動慢，門檻要低一些。
              let (t, p) = sharpestTurn(from: previous.time + 0.12, to: min(previous.time + 1.1, mark.time - 0.25), minimum: 0.05 * imageWidth) else { return }
        add(RallyMark(time: t, kind: .hit(team.other, isServe: false), imagePosition: p))
    }

    /// 前後各 0.1 秒的影像速度差最大之處；擊球時球常被球員擋住，因此允許中間有空缺。
    private func sharpestTurn(from: Double, to: Double, minimum: Double) -> (Double, Vec2)? {
        guard from < to else { return nil }
        let s = buffer[buffer.partitioningIndex { $0.time >= from }..<buffer.partitioningIndex { $0.time > to }]
        guard s.count >= 6 else { return nil }
        func velocity(_ o: ArraySlice<BallObservation>) -> Vec2? {
            guard o.count >= 3 else { return nil }
            let n = Double(o.count), mt = o.reduce(0) { $0 + $1.time } / n
            var stt = 0.0, sx = 0.0, sy = 0.0
            for q in o { let d = q.time - mt; stt += d * d; sx += d * q.position.x; sy += d * q.position.y }
            return stt > 0 ? Vec2(sx / stt, sy / stt) : nil
        }
        var best: (Double, Vec2)?, bestTurn = minimum
        for i in s.indices.dropFirst() {
            let a = s[i - 1], b = s[i]
            guard b.time - a.time < 0.6,
                  let before = velocity(s[s.partitioningIndex { $0.time >= a.time - 0.1 }..<i]),
                  let after = velocity(s[i..<s.partitioningIndex { $0.time > b.time + 0.1 }]) else { continue }
            let turn = (after - before).length
            if turn > bestTurn { bestTurn = turn; best = ((a.time + b.time) / 2, (a.position + b.position) * 0.5) }
        }
        return best
    }

    /// 等人確認時就先提供回放。
    mutating func markPending(_ p: PendingDecision, now: Double) {
        guard var r = open else { return }
        r.end = endTime(r, p.reason, now)
        r.status = .pending
        publish(r)
    }

    /// 判決成立。eventIndex 為對應的計分事件位置。
    mutating func settle(_ d: Decision, winner: Team?, eventIndex: Int, before m: MatchEngine, now: Double) {
        var r: RallyRecord
        if let o = open {
            r = o
            // 等待確認時已定好範圍，人工確認不應把討論時間也錄進去。
            let known = index(o.id).map { records[$0] }
            r.end = known?.marks == o.marks ? known!.end : endTime(o, d.reason, now)
        } else {
            let start = max(now - Self.manualLookback, records.last?.end ?? 0)
            guard now - start >= 3 else { owners[eventIndex] = nil; return }
            r = make(start: start, match: m)
            r.end = now
        }
        open = nil
        r.status = .decided
        r.decision = d
        r.winner = winner
        owners[eventIndex] = r.id
        publish(r)
    }

    /// 目前進行中的紀錄編號。
    var openID: Int? { open?.id }

    /// 一球判讀完畢，補上逐拍的時間點並公開；結果由 revise 填入。
    mutating func close(marks: [RallyMark], reason: DecisionReason, now: Double) {
        guard var r = open else { return }
        open = nil
        r.marks = marks.sorted { $0.time < $1.time }
        if let first = r.marks.first { r.start = first.time - Self.lead }
        r.end = max(endTime(r, reason, now), r.start + Self.lead + 1)
        publish(r)
    }

    /// 依最新的推論改寫一筆紀錄；before 為這一球開始前的比賽狀態。
    mutating func revise(_ id: Int, status: RallyRecord.Status, decision: Decision?, winner: Team?, eventIndex: Int?, before m: MatchEngine) {
        guard let i = index(id) else { return }
        for (k, v) in owners where v == id { owners[k] = nil }
        if let eventIndex { owners[eventIndex] = id }
        var r = records[i]
        r.status = status; r.decision = decision; r.winner = winner
        r.point = m.state.pointsPlayed + 1; r.attempt = m.state.faults + 1; r.serverID = m.state.serverID
        r.points = [Team.a, .b].map(m.pointText); r.games = m.state.games
        guard r != records[i] else { return }
        records[i] = r
        revision += 1
    }

    /// 改判：沿用原本的紀錄，只換結果。
    mutating func overturn(_ d: Decision, winner: Team?, eventIndex: Int) {
        open = nil
        guard let id = owners[eventIndex], let i = index(id) else { return }
        records[i].decision = d
        records[i].winner = winner
        revision += 1
    }

    mutating func markReplayed(_ d: Decision? = nil, now: Double) {
        guard var r = open else { return }
        open = nil
        r.end = endTime(r, d?.reason ?? .manual, now)
        r.decision = d
        r.status = .replayed
        publish(r)
    }

    /// 復原計分事件；進行中的一球作廢。
    mutating func undo(eventIndex: Int) {
        discardOpen()
        guard let id = owners.removeValue(forKey: eventIndex), let i = index(id) else { return }
        records[i].status = .revoked
        records[i].winner = nil
        revision += 1
    }

    mutating func discardOpen() {
        guard let r = open else { return }
        open = nil
        // 等待確認時可能已經公開。
        if let i = index(r.id) { records.remove(at: i); revision += 1 }
        requests.removeAll { $0.id == r.id }
    }

    // MARK: 內部

    private func index(_ id: Int) -> Int? { records.lastIndex { $0.id == id } }

    private mutating func make(start: Double, match m: MatchEngine) -> RallyRecord {
        defer { nextID += 1 }
        return RallyRecord(id: nextID, point: m.state.pointsPlayed + 1, attempt: m.state.faults + 1, serverID: m.state.serverID,
                           points: [Team.a, .b].map(m.pointText), games: m.state.games, start: start, end: start)
    }

    private func endTime(_ r: RallyRecord, _ reason: DecisionReason, _ now: Double) -> Double {
        let last = r.marks.last?.time ?? r.start + Self.lead + 1
        switch reason {
        case .manual: return max(last + 1.5, min(now, last + 10))
        case .noReturn, .lostBall, .serveUnclear: return last + 2.5
        default: return last + 1.5
        }
    }

    private func trail(for r: RallyRecord) -> [BallObservation] {
        buffer.filter { $0.time >= r.start && $0.time <= r.end }
    }

    private mutating func publish(_ record: RallyRecord) {
        var r = record
        r.trail = trail(for: r)
        if let i = index(r.id) { records[i] = r } else { records.append(r) }
        unfinished = r.id
        revision += 1
        let request = ClipRequest(id: r.id, start: r.start, end: r.end)
        if requested[r.id] != request {
            requested[r.id] = request
            requests.append(request)
        }
    }
}

extension RandomAccessCollection where Index == Int {
    /// 已依條件分成前後兩段時，後段的起點。
    func partitioningIndex(where belongsInSecond: (Element) -> Bool) -> Int {
        var lo = startIndex, hi = endIndex
        while lo < hi {
            let mid = lo + (hi - lo) / 2
            if belongsInSecond(self[mid]) { hi = mid } else { lo = mid + 1 }
        }
        return lo
    }
}
