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

        init(seed: UInt64, points: Int = 6) throws {
            rng = SeededRandom(seed)
            sim = SimCamera(height: 1.15, behind: 5.6, x: -0.2, fov: 69, aim: 2.6)
            let cam = try sim.calibrated(clickError: 0.3, rng: &rng)
            var rules = MatchRules()
            rules.system = .rally; rules.rally.pointsPerGame = points; rules.serveAttempts = 4; rules.switchEnds = false
            truth = try MatchEngine(rules: rules, players: Player.defaults(for: .singles), nearTeam: .a)
            session = MatchSession(camera: cam, match: truth)
            XCTAssertLessThan(cam.position.z, MatchSession.lowCamera)
        }

        func team(_ s: CourtSide) -> Team { s == .near ? .a : .b }

        /// 依目前真正的比分，由該發球的人在正確的一側發球。
        func play(_ r: Result) {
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
            run(RallySimulator(serveFrom: Vec3(x, s.sign * 12, 2.7), shots: shots, fps: 30))
            switch r {
            case .fault: truth.apply(.fault)
            case .server: truth.apply(.pointWon(team(s)))
            case .receiver: truth.apply(.pointWon(team(o)))
            }
        }

        func run(_ r: RallySimulator) {
            events += r.run(session, sim, noise: 0.5, clutter: 2, tail: 5, offset: clock, rng: &rng)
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

    func testStyleFollowsCameraHeight() throws {
        var rng = SeededRandom(1)
        let match = try MatchEngine(rules: MatchRules(), players: Player.defaults(for: .singles), nearTeam: .a)
        for (height, expected) in [(1.2, true), (2.6, false)] {
            let cam = try SimCamera(height: height, behind: 6).calibrated(clickError: 0.2, rng: &rng)
            XCTAssertEqual(MatchSession(camera: cam, match: match).infersFromSequence, expected)
        }
    }
}
