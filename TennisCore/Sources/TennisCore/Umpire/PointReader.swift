import Foundation

/// 由拋球或發球動作認出的一次發球。只有發球才能開始一分，因此撿球、傳球不會被當成比賽。
struct ServeSighting: Sendable {
    /// 拋球（或備援時的發球）弧線或發球動作的識別碼，在重新分析時保持不變。
    var id: Int
    var time: Double
    var side: CourtSide
    /// 拋球的左右位置，用來分辨右區或左區；看不到拋球時為 nil。
    var x: Double?
    /// 發出去的球；被球員擋住而沒看到時為 nil。
    var arc: FlightArc?
    var quality: Double
    /// 落地後有沒有看到球彈起；還來不及判斷時為 nil。
    var rebound: Bool?
}

struct Shot: Sendable {
    var by: CourtSide
    var time: Double
    var arcs: [FlightArc]
    /// 只由前後文推知，沒有看到球。
    var isHidden = false
}

/// 一次發球到死球的判讀：各種結果的可能性，以及最後一拍的細節。
struct RallyReading: Sendable {
    var fault = 0.0
    var replay = 0.0
    var nearWins = 0.0
    var farWins = 0.0
    var shots: [Shot] = []
    /// 最後一拍（發球失誤時即發球）的掛網機率與落點判定。
    var netProbability = 0.0
    var call: LineCall?
    /// 發球本身的掛網機率與落點；沒看到發球時為 nil。
    var serve: (net: Double, call: LineCall)?

    /// 把發球失誤與否往校準過的機率拉近三成。拉得更多，單看一球更準，但整場比分反而變差。
    mutating func lean(toward good: Double, weight: Double = 0.3) {
        let won = nearWins + farWins, total = won + fault
        guard won > 0, total > 0 else { return }
        func logit(_ p: Double) -> Double { log(p / (1 - p)) }
        let own = logit(min(max(won / total, 0.01), 0.99)), other = logit(min(max(good, 0.02), 0.98))
        let q = 1 / (1 + exp(-((1 - weight) * own + weight * other)))
        fault = total * (1 - q)
        nearWins *= total * q / won
        farWins *= total * q / won
    }

    /// 把推論出的結果寫成判決，原因取自與結果相符的證據。
    func decision(_ o: RallyOutcome, confidence: Double) -> Decision {
        var d = Decision(outcome: o, reason: .noReturn, call: nil, isGuess: confidence < 0.8)
        switch o {
        case .fault:
            d.reason = .serveOut
            if let serve {
                if serve.net > 0.5 { d.reason = .serveNet }
                else if serve.call.verdict != .in { d.call = serve.call }
                else { d.isGuess = true }
            }
        case .point(let side):
            if shots.last?.by == side {
                if call?.verdict == .in { d.call = call }
            } else if netProbability > 0.5 {
                d.reason = .net
            } else {
                d.reason = .out
                if let call, call.verdict != .in { d.call = call } else { d.isGuess = true }
            }
        }
        return d
    }
}

/// 從一串三維飛行中找出發球、逐拍還原來回，並估計這一球如何結束。
struct PointReader: Sendable {
    let camera: CameraModel
    let fitter: FlightFitter
    private let format: MatchFormat
    private let judge = LineJudge()
    private let scale: Double
    /// 近端發球的拋球頂點會不會超出畫面上緣（一般鏡頭常見）。
    private let tossLeavesFrame: Bool
    private let contactRow: Double
    private let horizon: Double
    private let minimumFall: Double

    init(camera: CameraModel, format: MatchFormat) {
        self.camera = camera
        self.format = format
        fitter = FlightFitter(camera: camera)
        scale = camera.width / 1920
        let base = -Court.halfLength - 0.3
        tossLeavesFrame = (camera.project(Vec3(0, base, 3.3))?.y ?? -1) < 0
        contactRow = camera.project(Vec3(0, base, 1.35))?.y ?? 0
        horizon = camera.project(Vec3(0, 3000, camera.position.z))?.y ?? 0
        minimumFall = FlightFitter.gravity * camera.focal / max(camera.depth(Vec3(0, Court.halfLength + 5, 0)), 1)
    }

    // MARK: 篩選

    /// 這段弧線像不像一顆球的飛行。
    func isPlausible(_ a: FlightArc) -> Bool {
        guard a.n >= 5.9, a.error < 5 * scale, !(a.depthSigma > 4 && a.n < 12) else { return false }
        // 遠端拋球很小、顏色淡，但動作特殊，可以放寬。
        let farToss = a.p0.y > 9.3 && a.p0.y < 15.5 && a.n >= 11 && abs(a.v0.x) < 1.6 && abs(a.v0.y) < 5 && a.v0.z > 3
        guard a.score >= (farToss ? 0.36 : 0.5) else { return false }
        // 背景車流：在地平線上方幾乎水平移動，沒有重力造成的彎曲。
        let ys = a.samples.map(\.position.y).sorted()
        if a.samples.count > 4, a.score < 0.93, ys[ys.count / 2] < horizon - 77 * scale, ys.last! - ys[0] < 34 * scale,
           abs(ArcTracker.quadratic(a.samples[...], origin: a.end, curved: true).acceleration.y) < 1.02 * minimumFall { return false }
        return true
    }

    private func isFarToss(_ a: FlightArc) -> Bool {
        a.p0.y > 9.3 && a.p0.y < 15.5 && abs(a.v0.x) < 1.6 && abs(a.v0.y) < 5 && a.v0.z > 2.3 && a.v0.z < 7.5
            && a.n >= 11 && a.p0.z > 1.2 && a.p1.z > 1.8 && abs(a.p0.x) < 4.6 + extraWidth
    }

    private func isNearToss(_ a: FlightArc) -> Bool {
        let top = a.samples.map(\.position.y).min()!
        return a.p0.y > -19 && a.p0.y < -9.5 && a.v0.horizontal.length < 5.5 && a.p0.z > 1.35
            && (top < 0.12 * camera.height || a.v0.z > 1.6) && abs(a.p0.x) < 4.6 + extraWidth
    }

    private var extraWidth: Double { Court.halfWidth(format) - Court.singlesHalfWidth }
    private func leftTop(_ a: FlightArc) -> Bool { a.samples.last!.position.y < 0.12 * camera.height }

    // MARK: 發球

    /// 依序找出每一次拋球，以及緊接著發出去的球。motions 是由近端球員的動作認出的發球。
    func serves(in arcs: [FlightArc], motions: [ServeMotion] = []) -> [ServeSighting] {
        var found: [ServeSighting] = []
        for r in arcs {
            if isFarToss(r) {
                let tip = r.samples.last!.position
                let next = arcs.filter { a in
                    a.id != r.id && a.firstTime - r.end > -0.15 && a.firstTime - r.end < 0.6 && a.v0.y < 0
                        && (a.samples[0].position - tip).length < 75 * scale && (a.v0.y < -5 || a.p1.y < 4)
                }.max { $0.n < $1.n }
                found.append(.init(id: r.id, time: next?.start ?? r.end, side: .far, x: r.p0.x, arc: next, quality: next == nil ? 0.6 : 1))
            }
            if isNearToss(r), r.n >= 9 {
                let wait = leftTop(r) ? 1.2 : 0.5
                let next = arcs.filter { a in
                    a.id != r.id && a.firstTime - r.end > -0.1 && a.firstTime - r.end < wait && a.v0.y > 9 && a.n >= 6
                        && a.samples[0].position.y < contactRow
                }.max { $0.n < $1.n }
                found.append(.init(id: r.id, time: next?.start ?? r.end, side: .near, x: r.p0.x, arc: next, quality: next == nil ? 0.6 : 1))
            }
        }
        found += tossLeavesFrame ? servesWithoutToss(arcs) : coveredServes(arcs)
        // 沒看到拋球，但球員做了發球動作：一樣算發球。
        for m in motions where !found.contains(where: { $0.side == .near && $0.time - m.time > -0.8 && $0.time - m.time < 1.5 }) {
            let next = arcs.filter { a in
                a.firstTime - m.time > -0.25 && a.firstTime - m.time < 0.6 && a.v0.y > 9 && a.n >= 6 && a.samples[0].position.y < contactRow
            }.max { $0.n < $1.n }
            found.append(.init(id: m.id, time: next?.start ?? m.time + 0.4, side: .near, x: m.x, arc: next, quality: next == nil ? 0.5 : 0.8))
        }

        var out: [ServeSighting] = []
        for s in found.sorted(by: { $0.time < $1.time }) {
            guard let l = out.last, s.time - l.time < 1.2 else { out.append(s); continue }
            if (s.quality, s.arc?.n ?? 0) > (l.quality, l.arc?.n ?? 0) { out[out.count - 1] = s }
        }
        return out
    }

    /// 拋球超出畫面時，只能靠片段的拋球或又快又高的球來推測，可靠度較低。
    private func servesWithoutToss(_ arcs: [FlightArc]) -> [ServeSighting] {
        arcs.compactMap { r in
            if r.v0.y > 13, r.n >= 7, r.p0.y > -22, r.p0.y < -0.5, r.p0.z > 0.6 {
                guard let t = arcs.first(where: { isNearToss($0) && r.firstTime - $0.end > -0.1 && r.firstTime - $0.end < (leftTop($0) ? 1.5 : 0.45) })
                else { return nil }
                return .init(id: r.id, time: r.start, side: .near, x: t.p0.x, arc: r, quality: 0.9)
            }
            if r.v0.y < -18, r.n >= 9, r.p0.y > 6, r.p0.y < 18, r.p0.z > 1.7, r.v0.z < 3,
               !arcs.contains(where: { $0.start > r.start - 4 && $0.start < r.start - 0.1 && $0.score > 0.6 && ($0.speed > 8 && $0.n > 9 || isFarToss($0)) }) {
                return .init(id: r.id, time: r.start, side: .far, x: nil, arc: r, quality: 0.5)
            }
            return nil
        }
    }

    /// 遠端的拋球被近端球員擋住時的備援：場上安靜了幾秒後，遠端打來一顆快球。
    private func coveredServes(_ arcs: [FlightArc]) -> [ServeSighting] {
        arcs.compactMap { r in
            guard r.v0.y < -16, r.n >= 8, r.depthSigma < 3, r.score > 0.6, r.p0.z > 0.8, r.v0.z < 3, abs(r.p0.x) < 5,
                  !arcs.contains(where: { $0.id != r.id && $0.start > r.start - 4 && $0.start < r.start - 0.1 && $0.score > 0.6 && $0.n > 8 && ($0.speed > 8 || isFarToss($0)) })
            else { return nil }
            return .init(id: r.id, time: r.start - max(0, 12 - r.p0.y) / 25, side: .far, x: nil, arc: r, quality: 0.5)
        }
    }

    // MARK: 逐拍還原

    /// 一拍可能被拆成好幾段（過網、彈地後），取證據最充分、最能代表擊出方向的一段。
    func primary(_ s: Shot) -> FlightArc {
        let early = s.arcs.filter { $0.start < s.arcs[0].start + 1 }
        func quality(_ a: FlightArc) -> Double { min(a.n, 20) * a.score / (1 + a.depthSigma) }
        let top = early.map(quality).max()!
        var a = early.first { quality($0) >= 0.4 * top }!
        for b in s.arcs where a.start < b.start && b.start < a.landingTime - 0.05 {
            if b.depthSigma <= a.depthSigma + 0.5, b.n >= 8, !a.bounceSeen, b.p0.z > 0.5, b.v0.z < a.v1.z + 2.5 { a = b }
        }
        return a
    }

    func shots(of s: ServeSighting, in arcs: [FlightArc], until limit: Double) -> [Shot] {
        guard let serve = s.arc else {
            // 發球被擋住：找對手的第一個回球，找不到就是資訊不足。
            let hidden = Shot(by: s.side, time: s.time, arcs: [], isHidden: true), d = s.side.other
            guard let r = arcs.first(where: { a in
                a.start > s.time + 0.5 && a.start < min(limit, s.time + 3) && a.hitter == d && a.speed > 7 && a.n >= 8 && isFromBackcourt(a, d, 3)
            }) else { return [hidden] }
            var q = s
            q.arc = r; q.side = d; q.time = r.start
            return [hidden] + shots(of: q, in: arcs, until: limit)
        }
        var out = [Shot(by: s.side, time: s.time, arcs: [serve])]
        for r in arcs where r.start > serve.start && r.start < limit && r.id != serve.id {
            let cur = out[out.count - 1], last = primary(cur), d = r.hitter
            let seen = r.start - last.landingTime < 1.5 ? cur.arcs.map(\.end).max()! : 0
            if r.start > max(last.landingTime, seen) + (d != cur.by ? 1.8 : 3.2) {
                if r.start > last.landingTime + 3.2 || r.n >= 15 && r.speed > 8 && d != cur.by { break }
                continue
            }
            if d == cur.by {
                let again = r.speed > max(8, 2.2 * r.depthSigma) && r.n >= 8 && isFromBackcourt(r, d, 3) && r.score > 0.6 && r.depthSigma < 3
                if again, r.start > last.landingTime + 0.5 {
                    // 同一人不會連打兩拍，中間必有一拍沒看到。
                    out.append(Shot(by: d.other, time: r.start - 1, arcs: [], isHidden: true))
                    out.append(Shot(by: d, time: r.start, arcs: [r]))
                } else {
                    out[out.count - 1].arcs.append(r)
                }
                continue
            }
            // 回球沒過網、落在自己半場。
            let along = -d.sign
            let own = r.landing.y * along < -0.8 || r.bounceSeen && r.landing.y * along < 0
            if own, r.n >= 14, r.speed > 2.5, r.depthSigma < 1, isFromBackcourt(r, d, 2.5), r.p0.z > 0.8, r.p0.z < 3,
               r.start > last.landingTime - 0.1, r.start < last.landingTime + 1.6, last.landing.y * -cur.by.sign > 1 {
                out.append(Shot(by: d, time: r.start, arcs: [r]))
                break
            }
            if r.speed > max(6, 1.9 * r.depthSigma), r.n >= 8, isFromBackcourt(r, d, 1.5), r.start > cur.time + 0.45 {
                out.append(Shot(by: d, time: r.start, arcs: [r]))
            }
        }
        return out
    }

    private func isFromBackcourt(_ a: FlightArc, _ side: CourtSide, _ net: Double) -> Bool {
        let depth = a.p0.y * side.sign
        return depth > net && depth < 16 && abs(a.p0.x) < 9
    }

    // MARK: 結果

    private struct Assessment {
        var net: Double, inside: Double, call: LineCall, netHeight: Double?
        /// 依實拍發球校準過的界內機率；不是發球時為 nil。
        var serveIn: Double?
    }

    /// 由掛網機率、落點界內機率與是否看到彈起，推算發球界內的機率。
    /// 只看落點會過度自信：以為看到落地的發球裡，實際約只有一半是好球。係數取自 8 局實拍的 122 次發球。
    static func calibratedServe(net: Double, inside: Double, isFar: Bool, rebound: Bool?) -> Double {
        func logit(_ p: Double) -> Double { log(p / (1 - p)) }
        let n = logit(min(max(net, 0.02), 0.97)), i = logit(min(max(inside, 0.02), 0.98))
        let z: Double
        if let rebound {
            let seen = rebound ? (isFar ? 0.98 : 1.14) : 0
            z = -1.62 + (isFar ? 0.54 : 0) - 0.28 * n + 0.29 * i + seen
        } else {
            z = -1.34 + (isFar ? 0.39 : 0) - 0.36 * n + 0.32 * i
        }
        return 1 / (1 + exp(-z))
    }

    private static func normal(_ z: Double) -> Double { 0.5 * erfc(-z / 2.0.squareRoot()) }

    private func assess(_ s: Shot, isServe: Bool, deuce: Double = 0, rebound: Bool? = nil) -> Assessment {
        let a = primary(s), h = -s.by.sign, y = a.landing.y * h, reached = a.p1.y * h
        // 過網前後又看到同一方向的球，表示確實過網了。
        let continued = s.arcs.contains { $0.start > a.start + 0.05 && $0.start < a.landingTime + 0.35 && $0.p0.y * h > -1.5 && $0.p1.y * h > 0.8 }
        var net: Double
        if a.bounceSeen {
            net = y > 0.2 ? 0.03 : 0.97
        } else if y < 0.3 {
            net = 0.95
        } else {
            let z = a.netHeight ?? 2.5
            net = 1 - Self.normal((z - 0.93) / (0.12 + 0.05 * min(a.depthSigma, 4) + (reached > 0 ? 0 : 0.25)))
            if reached > -2, reached < 1.6, a.landingTime - a.end > 0.12, !continued {
                // 球在網子附近突然消失。發球時幾乎都是掛網；來回中則常只是沒追到。
                net = max(net, z >= 1.35 ? 0.35 : isServe ? 0.75 : 0.5)
            } else if reached > 2.5 || continued {
                net = min(net, 0.08)
            }
        }
        // 外推越久越不準；遠端每像素對應的距離也大得多。
        let ahead = a.bounceSeen ? 0 : max(0, a.landingTime - a.end), far = s.by == .near
        let sigma = Vec2((far ? 0.35 : 0.2) + 0.8 * ahead, (far ? 0.9 : 0.35) + 2.2 * ahead)
        let half = isServe ? Court.singlesHalfWidth : Court.halfWidth(format), length = isServe ? Court.serviceLine : Court.halfLength
        var inside = Self.normal((length - y) / sigma.y) * Self.normal((half - abs(a.landing.x)) / sigma.x)
        let serveIn = isServe ? Self.calibratedServe(net: net, inside: inside, isFar: far, rebound: rebound) : nil
        // 發球必須落在斜對角的發球區；拋球位置只是推測左右區，所以不完全採信。
        if isServe, abs(deuce) > 2 { inside *= 0.1 + 0.9 * Self.normal((deuce > 0 ? -1 : 1) * a.landing.x * h / sigma.x) }
        // 發球過網落地後，多半看得到它彈起；掛網的球則很少有吻合的軌跡。比例取自 8 局實拍的 122 次發球。
        // 只用在發球：來回球的彈起常和下一拍混在一起，加進來反而變差。
        if isServe, !a.bounceSeen, let rebound {
            let (landed, netted) = far ? (0.43, 0.07) : (0.79, 0.15)
            let n = min(max(net, 0.02), 0.97), i = min(max(inside, 0.02), 0.98)
            let good = (1 - n) * i * (rebound ? landed : 1 - landed)
            let long = (1 - n) * (1 - i) * (rebound ? 0.7 * landed : 1 - 0.7 * landed)
            let stopped = n * (rebound ? netted : 1 - netted)
            net = stopped / (good + long + stopped)
            inside = good / (good + long)
        }
        let region = CourtRegion(minX: -half, maxX: half, minY: h > 0 ? 0 : -length, maxY: h > 0 ? length : 0)
        return Assessment(net: net, inside: inside, call: judge.judge(a.landing.horizontal, sigma: sigma, time: a.landingTime, region: region),
                          netHeight: a.netHeight, serveIn: serveIn)
    }

    // MARK: 逐拍判定

    /// 判定來回中已經落地的每一拍；now 之後才會落地的先不判。
    func calls(_ shots: [Shot], serve s: ServeSighting, now: Double) -> [BallCall] {
        var out: [BallCall] = []
        for (i, shot) in shots.enumerated() where !shot.isHidden {
            let returned = i + 1 < shots.count
            if let c = call(shot, id: i == 0 ? s.id : shot.arcs[0].id, isServe: i == 0, deuce: i == 0 ? deuceEvidence(s) : 0,
                            rebound: i == 0 ? s.rebound : nil, returned: returned, now: now, counts: true) { out.append(c) }
        }
        // 只看到拋球，但來回已經打起來：這一發應該是界內。
        if shots.count > 1, !out.contains(where: \.isServe) {
            out.insert(BallCall(id: s.id, time: s.time, hitter: s.side, isServe: true, kind: .good, point: nil, landing: nil, isGuess: true, counts: true), at: 0)
        }
        return out
    }

    /// 沒有認出發球時，單獨一段像是用力擊出的球。撿球、拋接球速度慢，不算。
    func looseCall(_ a: FlightArc, now: Double) -> BallCall? {
        guard a.speed > max(9, 2.2 * a.depthSigma), a.n >= 8, a.score > 0.6, a.depthSigma < 3,
              isFromBackcourt(a, a.hitter, 3) || a.speed > 14 else { return nil }
        return call(Shot(by: a.hitter, time: a.start, arcs: [a]), id: a.id, isServe: false, deuce: 0, rebound: nil, returned: false, now: now, counts: false)
    }

    private func call(_ shot: Shot, id: Int, isServe: Bool, deuce: Double, rebound: Bool?, returned: Bool, now: Double, counts: Bool) -> BallCall? {
        let a = primary(shot)
        guard returned || a.bounceSeen || now > a.landingTime + 0.15 else { return nil }
        let e = assess(shot, isServe: isServe, deuce: deuce, rebound: rebound)
        var p = [(1 - e.net) * e.inside, (1 - e.net) * (1 - e.inside), e.net]
        if returned {
            // 對手打回來了，多半是好球；發球失誤後順手打回來的情形較常見。
            let k = isServe ? 0.4 : 0.12
            p[1] *= k; p[2] *= k
        }
        var i = p.indices.max { p[$0] < p[$1] }!
        var isGuess = p[i] < 0.75 * p.reduce(0, +)
        if let good = e.serveIn {
            // 發球先用校準過的機率決定界內或失誤，再看失誤是掛網還是出界。
            let bad = (1 - good) * (returned ? 0.4 : 1), sure = good / (good + bad)
            i = sure >= 0.5 ? 0 : p[1] >= p[2] ? 1 : 2
            isGuess = max(sure, 1 - sure) < 0.7
        }
        let point = i == 2 ? Vec3(min(max(a.landing.x, -Court.doublesHalfWidth), Court.doublesHalfWidth), 0, 0.9) : Vec3(a.landing.x, a.landing.y, 0)
        return BallCall(id: id, time: a.landingTime, hitter: shot.by, isServe: isServe, kind: [.good, .out, .net][i],
                        point: point, landing: i == 2 ? nil : e.call, isGuess: isGuess, counts: counts)
    }

    func read(_ shots: [Shot], serve sighting: ServeSighting) -> RallyReading {
        let serve = shots[0].isHidden ? nil : assess(shots[0], isServe: true, deuce: deuceEvidence(sighting), rebound: sighting.rebound)
        var good = serve.map { (1 - $0.net) * $0.inside } ?? 0.7 * 0.7
        var r = RallyReading(shots: shots)
        r.serve = serve.map { ($0.net, $0.call) }
        // 過網高度貼近網帶，較可能擦網。
        r.replay = serve?.netHeight.map { abs($0 - 0.95) < 0.12 } == true ? 0.12 : 0.03
        // 對手有沒有回擊也是證據：好球通常會被打回來，失誤多半就停在這裡。
        // 比例取自實拍練習賽；上下限留給落點推算本身的誤差。
        let g = min(max(good, 0.05), 0.9)
        switch shots.count {
        case 1: good = 0.2 * g / (0.2 * g + 0.7 * (1 - g))
        case 2: good = 0.8 * g / (0.8 * g + 0.3 * (1 - g))
        default: good = 1 - (1 - good) * 0.12
        }
        r.fault = (1 - good) * (1 - r.replay)

        let last = shots[shots.count - 1]
        let end = shots.count == 1 ? serve : last.isHidden ? nil : assess(last, isServe: false)
        r.netProbability = end?.net ?? 0
        r.call = end?.call
        // 最後擊球的人得分的機率：球好就得分，掛網或出界就失分。
        let win = shots.count == 1
            ? 0.5 + 0.38 * (serve.map { (1 - $0.net) * $0.inside } ?? 0.3)
            : 0.12 + 0.76 * (end.map { (1 - $0.net) * $0.inside } ?? 0.5)
        r.nearWins = good * (last.by == .near ? win : 1 - win)
        r.farWins = good * (last.by == .far ? win : 1 - win)
        if let p = serve?.serveIn { r.lean(toward: p) }
        return r
    }

    /// 拋球位置支持「從右區發球」的對數勝算；負值表示左區。
    func deuceEvidence(_ s: ServeSighting) -> Double {
        let f = -s.side.sign
        var z = 0.0
        if let x = s.x { z = s.side == .near ? (x * f - 0.3) * 8 : (x * f - 0.62) * 12 }
        else if let a = s.arc { z = (-a.v0.x * f - 1) * 0.9 }
        return min(max(z, -5), 5)
    }

    /// 這一球最後的動靜；過了一段時間沒有新的來回，就視為死球。
    func quietTime(_ shots: [Shot], _ s: ServeSighting) -> Double {
        let last = shots[shots.count - 1]
        guard !last.arcs.isEmpty else { return last.time + (shots.count == 1 ? 1.4 : 0.8) }
        return primary(last).landingTime
    }
}
