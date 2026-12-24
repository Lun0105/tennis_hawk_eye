import XCTest
@testable import TennisCore

/// 低機位、廣角、每秒 30 格：與實拍練習賽相同的條件，規則也相同。
final class SequenceTests: XCTestCase {
    enum Result { case fault, server, receiver }

    /// 邊模擬邊餵給比賽，時間軸連續。
    private final class Bench {
        let session: MatchSession
        let sim: SimCamera
        var rng: SeededRandom
        var clock = 0.0
        var truth: MatchEngine
        var events: [SessionEvent] = []

        /// wrongServer：設定的先發球員和實際相反。
        init(seed: UInt64, points: Int = 6, wrongServer: Bool = false) throws {
            rng = SeededRandom(seed)
            sim = SimCamera(height: 1.15, behind: 5.6, x: -0.2, fov: 69, aim: 2.6)
            let cam = try sim.calibrated(clickError: 0.3, rng: &rng)
            var rules = MatchRules()
            rules.system = .rally; rules.rally.pointsPerGame = points; rules.serveAttempts = 4; rules.switchEnds = false
            truth = try MatchEngine(rules: rules, players: Player.defaults(for: .singles), nearTeam: .a)
            if wrongServer { rules.serveOrder = [1, 0] }
            session = MatchSession(camera: cam, match: try MatchEngine(rules: rules, players: Player.defaults(for: .singles), nearTeam: .a))
            XCTAssertLessThan(cam.position.z, MatchSession.lowCamera)
        }

        func team(_ s: CourtSide) -> Team { s == .near ? .a : .b }

        /// 依目前真正的比分，由該發球的人在正確的一側發球。
        func play(_ r: Result, watch: ((SessionSnapshot) -> Void)? = nil) {
            let s: CourtSide = truth.servingTeam == .a ? .near : .far, o = s.other, f = o.sign
            let deuce: Double = truth.state.serveCourt == .deuce ? 1 : -1
            let j = Double.random(in: -0.3...0.3, using: &rng)
            func serve(_ y: Double, _ end: Shot.End, net: Bool = false) -> Shot {
                Shot(side: s, target: Vec2(deuce * (2 + j) * s.sign, f * y), flight: 0.7, spin: 0.1, end: end, hitsNet: net)
            }
            let back = Shot(side: o, target: Vec2(1 + j, -f * 8.5), flight: 1.3, end: .afterBounce(0.5))
            let shots: [Shot]
            switch (r, Bool.random(using: &rng)) {
            case (.fault, true): shots = [serve(8.6, .dead)]
            case (.fault, false): shots = [serve(2, .dead, net: true)]
            case (.server, let long): shots = [serve(5, .afterBounce(0.4)), back] + (long
                ? [Shot(side: s, target: Vec2(-1, f * 8), flight: 1.2, end: .afterBounce(0.5)), Shot(side: o, target: Vec2(1, -f), flight: 0.8, end: .dead, hitsNet: true)]
                : [Shot(side: s, target: Vec2(-2.5, f * 7), flight: 1.1, end: .dead)])
            case (.receiver, let short): shots = short
                ? [serve(5, .afterBounce(0.4)), Shot(side: o, target: Vec2(-2.4, -f * 7), flight: 1.2, end: .dead)]
                : [serve(5, .afterBounce(0.4)), back, Shot(side: s, target: Vec2(1, f), flight: 0.8, end: .dead, hitsNet: true)]
            }
            let x = s == .near ? (deuce > 0 ? 0.9 : -0.3) : (deuce > 0 ? -1.1 : 0.25)
            run(RallySimulator(serveFrom: Vec3(x, s.sign * 12, 2.7), shots: shots, fps: 30), watch: watch)
            switch r {
            case .fault: truth.apply(.fault)
            case .server: truth.apply(.pointWon(team(s)))
            case .receiver: truth.apply(.pointWon(team(o)))
            }
        }

        /// 每一球結束後，畫面上看得到的判定。
        var calls: [BallCall] { session.snapshot.calls }

        func run(_ r: RallySimulator, watch: ((SessionSnapshot) -> Void)? = nil) {
            events += r.run(session, sim, noise: 0.5, clutter: 2, tail: 5, offset: clock, watch: watch, rng: &rng)
            clock += r.end + 5.1
        }
    }

    private static let plan: [Result] = [.server, .receiver, .fault, .server, .server, .receiver, .fault, .fault, .server, .server, .receiver, .server, .server, .receiver]

    /// 整局的比分要對，而且過程中從不停下來等人。
    func testWholeGamesFromALowCamera() throws {
        var points = 0, wrong = 0, faults = 0
        for seed in 1...6 {
            let b = try Bench(seed: UInt64(seed))
            for r in Self.plan where b.truth.state.winner == nil { b.play(r) }
            b.events += b.session.finish()
            let got = b.session.match.state, want = b.truth.state
            print("ROW seed \(seed) 得到 \(got.points) \(got.games) 失誤 \(got.faults) 應為 \(want.points) \(want.games) \(want.faults)，更正 \(b.events.filter { if case .corrected = $0 { return true } else { return false } }.count) 次")
            points += want.pointsPlayed
            wrong += abs(got.points[0] - want.points[0]) + abs(got.points[1] - want.points[1]) + (got.winner == want.winner ? 0 : 1)
            faults += got.faults == want.faults ? 0 : 1
            XCTAssertFalse(b.events.contains { if case .pending = $0 { return true } else { return false } })
        }
        XCTAssertLessThanOrEqual(wrong, points / 10)
    }

    /// 每一球都有紀錄，得分方與計分事件一致，擊球依時間排列。
    func testLogMatchesTheScore() throws {
        let b = try Bench(seed: 2)
        for r in Self.plan.prefix(9) { b.play(r) }
        let m = b.session.match, log = b.session.log
        for t in [Team.a, .b] { XCTAssertEqual(log.records.filter { $0.winner == t }.count, m.state.points[t.rawValue]) }
        XCTAssertEqual(log.records.map(\.point), log.records.map(\.point).sorted())
        for r in log.records {
            XCTAssertEqual(r.marks.map(\.time), r.marks.map(\.time).sorted())
            XCTAssertLessThan(r.start, r.end)
            XCTAssertFalse(r.trail.isEmpty)
            XCTAssertFalse(Phrases.result(r, in: m).isEmpty)
        }
        XCTAssertEqual(Set(b.session.takeClipRequests().map(\.id)), Set(log.records.map(\.id)))
    }

    /// 人工改判後以人的判定為準，接下來的推論從新的比分繼續，不會把它改回去。
    func testManualCorrectionsAreFinal() throws {
        let b = try Bench(seed: 3)
        b.play(.server); b.play(.server)
        XCTAssertEqual(b.session.match.state.points, [2, 0])
        XCTAssertNotNil(b.session.overturnLast())
        XCTAssertEqual(b.session.match.state.points, [1, 1])
        XCTAssertEqual(b.session.log.records.last?.winner, .b)
        b.truth.undo(); b.truth.apply(.pointWon(.b))
        b.play(.server)
        XCTAssertEqual(b.session.match.state.points, [1, 2])
        b.session.undo()
        XCTAssertEqual(b.session.match.state.points, [1, 1])
        XCTAssertEqual(b.session.log.records.last?.status, .revoked)
        b.truth.undo()
        b.play(.receiver)
        XCTAssertEqual(b.session.match.state.points, [2, 1])
        XCTAssertNotNil(b.session.resolve(.point(.far)))
        XCTAssertEqual(b.session.match.state.points, [2, 2])
    }

    /// 沒有拋球的來球（撿球、傳球給對手）不能算分，也不能算失誤。
    func testFeedsBetweenPointsAreIgnored() throws {
        let b = try Bench(seed: 4)
        b.play(.server)
        let before = b.session.match.state
        for side in [CourtSide.near, .far, .near] {
            b.run(RallySimulator(serveFrom: Vec3(1, side.sign * 9, 1), shots: [Shot(side: side, target: Vec2(-1, -side.sign * 7), flight: 1.4, end: .dead)], fps: 30, toss: false))
        }
        XCTAssertEqual(b.session.match.state, before)
        b.play(.receiver)
        XCTAssertEqual(b.session.match.state.points, b.truth.state.points)
    }

    /// 幾乎每一球都要標出判定，而且計入的判定要和計分結果一致。
    func testNearlyEveryBallIsCalled() throws {
        var played = 0, called = 0, decided = 0
        for seed in 21...26 {
            let b = try Bench(seed: UInt64(seed))
            for r in [Result.server, .fault, .receiver, .server, .fault, .receiver] {
                let begin = b.clock, n = b.events.count
                b.play(r)
                played += 1
                let calls = b.calls.filter { $0.time > begin }
                if !calls.isEmpty { called += 1 }
                guard case .decision(let d, _)? = b.events[n...].last(where: { if case .decision = $0 { return true } else { return false } }) else { continue }
                decided += 1
                guard let serve = calls.last(where: { $0.isServe && $0.counts }) else { continue }
                XCTAssertEqual(d.outcome == .fault, serve.kind == .out || serve.kind == .net)
                XCTAssertEqual(Phrases.ballCall(serve).contains("失誤"), d.outcome == .fault)
            }
        }
        print("ROW 模擬 \(played) 球，有標示 \(called)，有判決 \(decided)")
        XCTAssertGreaterThan(Double(called), 0.85 * Double(played))
        XCTAssertGreaterThan(Double(decided), 0.85 * Double(played))
    }

    /// 球落地後很快就標出來，不必等到死球才一起出現。
    func testCallsAppearBeforeThePointEnds() throws {
        let b = try Bench(seed: 6)
        let r = RallySimulator(serveFrom: Vec3(0.9, -12, 2.7), shots: [
            Shot(side: .near, target: Vec2(-2, 5), flight: 0.7, spin: 0.1, end: .afterBounce(0.4)),
            Shot(side: .far, target: Vec2(1, -8.5), flight: 1.3, end: .afterBounce(0.5)),
            Shot(side: .near, target: Vec2(-1, 8), flight: 1.2, end: .afterBounce(0.1))], fps: 30)
        b.events += r.run(b.session, b.sim, noise: 0.5, clutter: 2, tail: 0.3, rng: &b.rng)
        XCTAssertTrue(b.calls.contains { $0.isServe && $0.kind == .good })
        XCTAssertTrue(b.calls.contains { $0.hitter == .far && $0.kind == .good })
        XCTAssertFalse(b.events.contains { if case .decision = $0 { return true } else { return false } })
    }

    /// 每次發球都要依序顯示「等待 → 發球中 → 判定」，並標出是誰的第幾發。
    func testServeStatusIsShownForEveryServe() throws {
        let b = try Bench(seed: 6)
        XCTAssertEqual(b.session.snapshot.serve, nil == b.session.match.state.winner ? ServeStatus(name: "球員 1", attempt: 1, stage: .waiting) : nil)
        for (attempt, r) in [(1, Result.fault), (2, .fault), (3, .server)] {
            let before = b.clock
            var stages: [String] = [], named = Set<String>()
            b.play(r) { s in
                guard let v = s.serve, s.time < before + 4 else { return }
                if stages.last != Phrases.stage(v) { stages.append(Phrases.stage(v)); named.insert(Phrases.server(v)) }
            }
            print("ROW 發球狀況", attempt, stages, named)
            XCTAssertEqual(named, ["\(b.session.match.players[0].name) 第\(["一", "二", "三"][attempt - 1])發"])
            XCTAssertTrue(stages.contains("發球中"))
            XCTAssertTrue(stages.contains { r == .fault ? $0.contains("失誤") : $0.contains("界內") })
        }
    }

    /// 打完致勝的一球後，最後一發的判定仍要顯示，之後才消失。
    func testLastServeOfTheMatchIsShown() throws {
        var finished = 0
        for seed in 1...8 as ClosedRange<UInt64> {
            let b = try Bench(seed: seed, points: 2)
            var afterWin = Set<String>()
            while b.truth.state.winner == nil {
                b.play(b.truth.servingTeam == .a ? .server : .receiver) { s in
                    if s.match.state.winner != nil, let v = s.serve { afterWin.insert(Phrases.stage(v)) }
                }
            }
            // 致勝分沒有下一次發球可以佐證，可能判錯而沒有結束比賽；這裡只檢查有結束的。
            guard b.session.match.state.winner != nil else { continue }
            finished += 1
            XCTAssertTrue(afterWin.contains { $0.contains("界內") }, "\(afterWin)")
            XCTAssertFalse(afterWin.contains("等待發球"))
            XCTAssertNil(b.session.snapshot.serve)
        }
        XCTAssertGreaterThanOrEqual(finished, 3)
    }

    /// 先發球員選錯時要自動更正，結果和一開始就選對相同。
    func testWrongFirstServerIsCorrected() throws {
        let right = try Bench(seed: 7), wrong = try Bench(seed: 7, wrongServer: true)
        for r in Self.plan.prefix(6) { right.play(r); wrong.play(r) }
        XCTAssertEqual(wrong.events.filter { $0 == .serverInferred(.a) }.count, 1)
        XCTAssertFalse(right.events.contains(.serverInferred(.b)))
        XCTAssertGreaterThan(right.session.match.state.pointsPlayed, 2)
        XCTAssertEqual(wrong.session.match.state.points, right.session.match.state.points)
        XCTAssertEqual(wrong.session.match.servingTeam, right.session.match.servingTeam)
        for t in [Team.a, .b] { XCTAssertEqual(wrong.session.log.records.filter { $0.winner == t }.count, wrong.session.match.state.points[t.rawValue]) }
    }

    /// 遠端的拋球被近端球員擋住，仍要認得出這次發球。
    func testServeWithCoveredTossIsJudged() throws {
        let b = try Bench(seed: 8)
        b.run(RallySimulator(serveFrom: Vec3(0.25, 12, 2.7), shots: [Shot(side: .far, target: Vec2(-2, -8.6), flight: 0.7, spin: 0.1, end: .dead)], fps: 30, toss: false))
        XCTAssertTrue(b.events.contains { if case .decision(let d, _) = $0 { return d.outcome == .fault } else { return false } })
        XCTAssertEqual(b.calls.last(where: \.isServe)?.kind, .out)
    }

    /// 很快又發球像是剛才失誤；隔很久才發球，或一直沒人發球，像是一分已結束。
    func testServeIntervalHintsWhetherThePointEnded() {
        XCTAssertGreaterThan(ScoreDecoder.intervalCost(8, endedPoint: false), ScoreDecoder.intervalCost(8, endedPoint: true))
        XCTAssertGreaterThan(ScoreDecoder.intervalCost(25, endedPoint: true), ScoreDecoder.intervalCost(25, endedPoint: false))
        XCTAssertGreaterThan(ScoreDecoder.silenceCost(30, endedPoint: true), ScoreDecoder.silenceCost(30, endedPoint: false))
        // 影響有上限，休息再久也不會壓過看得清楚的球。
        XCTAssertLessThan(ScoreDecoder.intervalCost(600, endedPoint: true) - ScoreDecoder.intervalCost(600, endedPoint: false), 1.51)
    }

    /// 看到球彈起比較像界內；只憑落點不能有十足把握。
    func testCalibratedServeIsNotOverconfident() {
        for far in [true, false] {
            let seen = PointReader.calibratedServe(net: 0.03, inside: 0.98, isFar: far, rebound: true)
            let unseen = PointReader.calibratedServe(net: 0.03, inside: 0.98, isFar: far, rebound: false)
            XCTAssertGreaterThan(seen, 0.7); XCTAssertLessThan(seen, 0.92)
            XCTAssertLessThan(unseen, seen)
            XCTAssertLessThan(PointReader.calibratedServe(net: 0.95, inside: 0.5, isFar: far, rebound: false), 0.3)
        }
    }

    func testStyleFollowsCameraHeight() throws {
        var rng = SeededRandom(1)
        let match = try MatchEngine(rules: MatchRules(), players: Player.defaults(for: .singles), nearTeam: .a)
        for (height, expected) in [(1.2, true), (2.6, false)] {
            let cam = try SimCamera(height: height, behind: 6).calibrated(clickError: 0.2, rng: &rng)
            XCTAssertEqual(MatchSession(camera: cam, match: match).infersFromSequence, expected)
        }
    }
}
