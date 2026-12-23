import XCTest
@testable import TennisCore

final class SessionTests: XCTestCase {
    enum Expect: Equatable { case fault, point(CourtSide) }

    struct Scenario {
        var name: String, server: CourtSide = .near, shots: [Shot], expect: Expect
    }

    /// 發球方在 deuce 區，接發方的發球區在對角。
    static func serve(_ s: CourtSide, _ x: Double, _ y: Double, net: Bool = false, end: Shot.End = .afterBounce(0.4)) -> Shot {
        Shot(side: s, target: Vec2(x * s.sign, -s.sign * y), flight: 0.62, spin: 0.1, end: end, hitsNet: net)
    }

    static let scenarios: [Scenario] = [CourtSide.near, .far].flatMap { s -> [Scenario] in
        let o = s.other, f = o.sign // f：對方半場的 y 符號
        return [
            Scenario(name: "ace", server: s, shots: [serve(s, 2, 5, end: .dead)], expect: .point(s)),
            Scenario(name: "serve long", server: s, shots: [serve(s, 2, 8.2, end: .dead)], expect: .fault),
            Scenario(name: "serve wide", server: s, shots: [serve(s, 5.3, 5, end: .dead)], expect: .fault),
            Scenario(name: "wrong box", server: s, shots: [serve(s, -1.5, 5, end: .dead)], expect: .fault),
            Scenario(name: "serve net", server: s, shots: [serve(s, 2, 2, net: true, end: .dead)], expect: .fault),
            Scenario(name: "return long", server: s, shots: [serve(s, 2, 5), Shot(side: o, target: Vec2(1, -f * 13.0), flight: 1.2, end: .dead)], expect: .point(s)),
            Scenario(name: "return net", server: s, shots: [serve(s, 2, 5), Shot(side: o, target: Vec2(1, -f * 1), flight: 0.8, end: .dead, hitsNet: true)], expect: .point(s)),
            Scenario(name: "rally winner", server: s, shots: [
                serve(s, 2, 5), Shot(side: o, target: Vec2(1, -f * 9), flight: 1.2, end: .afterBounce(0.5)),
                Shot(side: s, target: Vec2(-2, f * 9.5), flight: 1.1, end: .afterBounce(0.5)),
                Shot(side: o, target: Vec2(2.5, -f * 8), flight: 1.1, end: .dead)], expect: .point(o)),
            Scenario(name: "rally wide", server: s, shots: [
                serve(s, 2, 5), Shot(side: o, target: Vec2(1, -f * 9), flight: 1.2, end: .afterBounce(0.5)),
                Shot(side: s, target: Vec2(5.2, f * 8), flight: 1.1, end: .dead)], expect: .point(o)),
            Scenario(name: "volley winner", server: s, shots: [
                serve(s, 2, 5), Shot(side: o, target: Vec2(0.5, -f * 9), flight: 1.2, end: .afterBounce(0.5)),
                Shot(side: s, target: Vec2(1, f * 9), flight: 1.2, end: .volley(0.85)),
                Shot(side: o, target: Vec2(-2, -f * 5), flight: 0.7, end: .dead)], expect: .point(o)),
        ]
    }

    nonisolated(unsafe) static var lastLog: [String] = []

    static func run(_ s: Scenario, seed: UInt64, height: Double = 2.5, width: Double = 1920, fps: Double = 60) throws -> (Expect?, [SessionEvent]) {
        var rng = SeededRandom(seed)
        let sim = SimCamera(height: height, behind: 6.4, x: .random(in: -1.5...1.5, using: &rng), width: width)
        let cam = try sim.calibrated(clickError: 0.4, rng: &rng)
        let match = try MatchEngine(rules: MatchRules(), players: Player.defaults(for: .singles), nearTeam: s.server == .near ? .a : .b)
        let session = MatchSession(camera: cam, match: match, style: ProcessInfo.processInfo.environment["SEQUENCE"] == nil ? .automatic : .sequence)
        var log: [String] = []
        let verbose = ProcessInfo.processInfo.environment["VERBOSE"] != nil
        if verbose { session.debugLog = { log.append($0) } }
        let r = RallySimulator(serveFrom: Vec3(-0.8 * s.server.sign, s.server.sign * 11.9, 2.7), shots: s.shots, fps: fps)
        let ev = r.run(session, sim, rng: &rng)
        lastLog = r.bounces.map { "truth " + String(format: "%.2f (%.1f, %.1f)", $0.time, $0.position.x, $0.position.y) } + log
        for e in ev {
            if case .decision(let d, _) = e {
                switch d.outcome { case .fault: return (.fault, ev); case .point(let p): return (.point(p), ev) }
            }
        }
        return (nil, ev)
    }

    /// 每種情境以多組亂數（相機位置、雜訊、漏偵測、雜點）重複；SEED0 可換成沒調校過的種子。
    private func check(_ scenarios: [Scenario]) throws {
        let env = ProcessInfo.processInfo.environment
        let first = Int(env["SEED0"] ?? "1") ?? 1
        var wrong = 0, undecided = 0, total = 0
        for s in scenarios {
            var line = ""
            for seed in first..<(first + 12) {
                let (r, _) = try Self.run(s, seed: UInt64(seed))
                total += 1
                if r == s.expect { line += "." } else if r == nil { undecided += 1; line += "?" } else { wrong += 1; line += "X" }
                if r != s.expect, env["VERBOSE"] != nil {
                    print("DETAIL \(s.name) \(s.server) \(seed)")
                    Self.lastLog.forEach { print("DETAIL    \($0)") }
                }
            }
            print("ROW \(s.name) server=\(s.server): \(line)")
        }
        print("ROW total \(total) wrong \(wrong) undecided \(undecided)")
        XCTAssertLessThanOrEqual(wrong, total / 50, "誤判")
        XCTAssertLessThanOrEqual(undecided, total / 6, "無法判定")
    }

    func testNearServerScenarios() throws { try check(Self.scenarios.filter { $0.server == .near }) }
    func testFarServerScenarios() throws { try check(Self.scenarios.filter { $0.server == .far }) }

    /// 同一場連續多分：分數、發球區、失誤次數都要正確延續。
    func testConsecutivePoints() throws {
        var rng = SeededRandom(5)
        let sim = SimCamera(height: 3, behind: 6.4, x: 1.0)
        let cam = try sim.calibrated(clickError: 0.4, rng: &rng)
        let match = try MatchEngine(rules: MatchRules(), players: Player.defaults(for: .singles), nearTeam: .b)
        let session = MatchSession(camera: cam, match: match)
        // A 在遠端發球；x 為發球落點，deuce 區為正、ad 區為負。
        let plan: [(x: Double, y: Double, points: [Int], faults: Int)] = [
            (2, 5, [1, 0], 0),      // deuce 區 ace
            (-2, 5, [2, 0], 0),     // ad 區 ace
            (2, 8.4, [2, 0], 1),    // 一發出界
            (2, 8.4, [2, 1], 0),    // 二發出界 → 雙誤
            (-2, 5, [3, 1], 0),
        ]
        var offset = 0.0
        for (i, p) in plan.enumerated() {
            let shot = Shot(side: .far, target: Vec2(p.x, -p.y), flight: 0.62, spin: 0.1, end: .dead)
            let r = RallySimulator(serveFrom: Vec3(p.x > 0 ? -1 : 1, 11.9, 2.7), shots: [shot])
            _ = r.run(session, sim, tail: 5, offset: offset, rng: &rng)
            offset += r.end + 5.1
            XCTAssertEqual(session.match.state.points, p.points, "第 \(i + 1) 球")
            XCTAssertEqual(session.match.state.faults, p.faults, "第 \(i + 1) 球")
        }
    }

    // MARK: 裁判邏輯（不經影像）

    private func bounce(_ t: Double, _ x: Double, _ y: Double, vy: Double, height: Double? = nil, sigma: Double = 0.03) -> BounceEvent {
        BounceEvent(time: t, position: Vec2(x, y), sigma: Vec2(0.02, sigma), incoming: Vec3(0, vy, -6), outgoing: Vec3(0, vy * 0.7, 5), heightAtHitterBaseline: height)
    }

    private func served(_ f: MatchFormat = .singles) -> Referee {
        var r = Referee(format: f)
        r.prepareServe(server: .near, court: .deuce, notBefore: 0)
        _ = r.bounce(bounce(1, -2, 5, vy: 25, height: 2.6))
        return r
    }

    private func outcome(_ o: [RefereeOutput]) -> Decision? {
        for case .decision(let d) in o { return d }
        return nil
    }

    func testCloseLineAsksThenAutoAccepts() {
        var r = served()
        _ = r.bounce(bounce(2.2, 1, -11.90, vy: -15, sigma: 0.1)) // 壓線
        XCTAssertEqual(r.phase, .rally)
        let o = r.tick(time: 5, ballInFlight: false)
        guard case .pending(let p)? = o.first else { return XCTFail("應要求確認") }
        XCTAssertEqual(p.reason, .lineClose); XCTAssertEqual(p.suggested, .point(.far))
        XCTAssertEqual(p.options, [.point(.far), .point(.near)])
        XCTAssertTrue(r.tick(time: 14, ballInFlight: false).isEmpty)
        XCTAssertEqual(outcome(r.tick(time: 15.1, ballInFlight: false))?.outcome, .point(.far))
    }

    /// 壓線球落地後，對手的動作被誤認成擊球：建議得分的人不能因此相反。
    func testCloseLineKeepsTheHitterAfterFalseHit() {
        for (y, winner) in [(-11.88, CourtSide.far), (-11.93, .near)] {
            var r = served()
            _ = r.bounce(bounce(2.2, 1, y, vy: -15, sigma: 0.1))
            _ = r.hit(side: .near, overhead: false, time: 2.4)
            guard case .pending(let p)? = r.tick(time: 6, ballInFlight: false).first else { return XCTFail("應要求確認") }
            XCTAssertEqual(p.reason, .lineClose)
            XCTAssertEqual(p.suggested, .point(winner))
            XCTAssertEqual(p.options, [.point(.far), .point(.near)])
        }
    }

    func testCloseLineIsInWhenPlayContinues() {
        var r = served()
        _ = r.bounce(bounce(2.2, 1, -11.90, vy: -15, sigma: 0.1))
        _ = r.bounce(bounce(3.6, 1, 8, vy: 15)) // 對手照打回來
        XCTAssertEqual(outcome(r.bounce(bounce(4.6, 1, 10, vy: 8)))?.outcome, .point(.near))
    }

    func testConfirmationWithoutAutoAcceptWaitsForever() {
        var r = Referee(format: .singles)
        r.config.autoAcceptDelay = 0
        r.prepareServe(server: .near, court: .deuce, notBefore: 0)
        _ = r.bounce(bounce(1, -2, 6.42, vy: 25, height: 2.6, sigma: 0.1))
        guard case .pending(let p)? = r.tick(time: 4, ballInFlight: false).first else { return XCTFail() }
        XCTAssertEqual(p.options, [.point(.near), .fault]) // 發球壓線：ace 或失誤
        XCTAssertTrue(r.tick(time: 500, ballInFlight: false).isEmpty)
    }

    func testDoublesAlleyIsInOnlyForDoubles() {
        for f in MatchFormat.allCases {
            var r = served(f)
            let d = outcome(r.bounce(bounce(2.2, 5.0, -8, vy: -15)))
            XCTAssertEqual(d?.outcome, f == .singles ? .point(.near) : nil)
            // 雙打時發球區仍以單打邊線為準。
            var s = Referee(format: f)
            s.prepareServe(server: .near, court: .deuce, notBefore: 0)
            XCTAssertEqual(outcome(s.bounce(bounce(1, -5, 5, vy: 25, height: 2.6), fromOverhead: true))?.outcome, .fault)
        }
    }

    /// 漏看發球、只看到之後的來回球時，落在發球區外不能逕判發球失誤。
    /// 沒看到發球、第一個落點在發球區外：可能只是漏看了發球。來回還在打時不打斷，沒人回擊才推測為失誤。
    func testUnseenServeOutsideBoxDoesNotInterruptPlay() {
        func start() -> Referee {
            var r = Referee(format: .doubles)
            r.prepareServe(server: .near, court: .deuce, notBefore: 0)
            XCTAssertNil(outcome(r.bounce(bounce(1, -2, 9.8, vy: 18, height: 2.5))))
            XCTAssertEqual(r.phase, .rally)
            return r
        }
        var r = start()
        XCTAssertNil(outcome(r.bounce(bounce(2.6, 1, -9, vy: -18))))
        XCTAssertEqual(r.phase, .rally); XCTAssertEqual(r.lastHitter, .far)

        r = start()
        guard case .pending(let p)? = r.tick(time: 4, ballInFlight: false).first else { return XCTFail() }
        XCTAssertEqual(p.suggested, .fault); XCTAssertEqual(p.options.count, 3)
        let d = outcome(r.tick(time: 14.1, ballInFlight: false))
        XCTAssertEqual(d?.outcome, .fault); XCTAssertEqual(d?.isGuess, true)
    }

    func testIgnoresBallsThatAreNotServes() {
        var r = Referee(format: .singles)
        r.prepareServe(server: .near, court: .deuce, notBefore: 0)
        XCTAssertTrue(r.bounce(bounce(1, -2, 5, vy: 12, height: 0.8)).isEmpty) // 撿球丟回去
        XCTAssertTrue(r.bounce(bounce(2, -2, -5, vy: -20, height: 2.5)).isEmpty) // 對面的球
        XCTAssertEqual(r.phase, .awaitingServe)
    }

    func testManualCorrections() throws {
        var rng = SeededRandom(1)
        let cam = try SimCamera(height: 3, behind: 6).calibrated(rng: &rng)
        let match = try MatchEngine(rules: MatchRules(), players: Player.defaults(for: .singles), nearTeam: .a)
        let s = MatchSession(camera: cam, match: match)
        _ = s.resolve(.point(.near)); XCTAssertEqual(s.match.state.points, [1, 0])
        _ = s.overturnLast(); XCTAssertEqual(s.match.state.points, [0, 1])
        s.undo(); XCTAssertEqual(s.match.state.points, [0, 0])
        _ = s.resolve(.fault); s.replay(); XCTAssertEqual(s.match.state.faults, 1)
        _ = s.overturnLast(); XCTAssertEqual(s.match.state.faults, 0)
        // 換邊的那一局結束後改判，半場對應要跟著還原。
        for _ in 0..<4 { _ = s.resolve(.point(.near)) }
        XCTAssertEqual(s.match.state.nearTeam, .b)
        _ = s.overturnLast()
        XCTAssertEqual(s.match.state.points, [3, 1]); XCTAssertEqual(s.match.state.nearTeam, .a)
    }
}
