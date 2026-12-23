import XCTest
@testable import TennisCore

final class RallyLogTests: XCTestCase {
    private func session(attempts: Int = 2, netReplays: Bool = false, delay: Double = 10, near: Team = .b, seed: UInt64 = 5) throws -> (MatchSession, SimCamera, SeededRandom) {
        var rng = SeededRandom(seed)
        let sim = SimCamera(height: 3, behind: 6.4, x: 1.0)
        let cam = try sim.calibrated(clickError: 0.4, rng: &rng)
        var rules = MatchRules()
        rules.serveAttempts = attempts
        rules.netServeReplays = netReplays
        let match = try MatchEngine(rules: rules, players: Player.defaults(for: .singles), nearTeam: near)
        var c = Referee.Config()
        c.autoAcceptDelay = delay
        return (MatchSession(camera: cam, match: match, config: c), sim, rng)
    }

    /// 遠端發球；long 為發球出界。
    private func farServe(long: Bool) -> RallySimulator {
        RallySimulator(serveFrom: Vec3(-1, 11.9, 2.7),
                       shots: [Shot(side: .far, target: Vec2(2, long ? -8.6 : -5), flight: 0.62, spin: 0.1, end: .dead)])
    }

    /// 發球失誤達設定的次數才結束回合，並判給接發方。
    func testServeFaultLimitEndsThePoint() throws {
        for attempts in 1...4 {
            var (s, sim, rng) = try session(attempts: attempts)
            var offset = 0.0
            for k in 1...attempts {
                let r = farServe(long: true)
                _ = r.run(s, sim, tail: 5, offset: offset, rng: &rng)
                offset += r.end + 5.1
                let rec = try XCTUnwrap(s.log.records.last)
                XCTAssertEqual(s.log.records.count, k)
                XCTAssertEqual([rec.point, rec.attempt], [1, k])
                XCTAssertEqual(rec.decision?.outcome, .fault)
                XCTAssertEqual(rec.winner, k == attempts ? .b : nil, "\(attempts) 次機會的第 \(k) 次")
                XCTAssertEqual(rec.endsPoint, k == attempts)
            }
            XCTAssertEqual(s.match.state.pointsPlayed, 1)
            XCTAssertEqual(s.match.state.points, [0, 1])
            let text = Phrases.result(s.log.records.last!, in: s.match)
            XCTAssertTrue(text.contains("得分"), text)
            if attempts > 1 { XCTAssertTrue(Phrases.result(s.log.records[0], in: s.match).contains("還有 \(attempts - 1) 次機會")) }
        }
    }

    /// 回合因出界結束：片段要完整涵蓋拋球到落地，擊球時間點與實際接近。
    func testRecordsStrokesAndClipRange() throws {
        var found = 0, truth = 0, extra = 0, graded = 0
        for seed in 1...12 {
            var (s, sim, rng) = try session(near: .a, seed: UInt64(seed))
            let r = RallySimulator(serveFrom: Vec3(0.8, -11.9, 2.7), shots: [
                SessionTests.serve(.near, 2, 5), Shot(side: .far, target: Vec2(1, -9), flight: 1.2, end: .afterBounce(0.5)),
                Shot(side: .near, target: Vec2(5.6, 8), flight: 1.1, end: .dead)])
            _ = r.run(s, sim, offset: 100, rng: &rng)
            let requests = s.takeClipRequests()
            guard let rec = s.log.records.first, rec.decision?.reason == .out else { continue }
            graded += 1
            XCTAssertEqual(rec.winner, .b)
            XCTAssertLessThan(rec.start, 100 + r.hits[0].t - 1.4)
            XCTAssertGreaterThan(rec.start, 100 + r.hits[0].t - 3)
            XCTAssertEqual(rec.end, 100 + r.bounces[2].time + 1.5, accuracy: 0.15)
            XCTAssertEqual(requests.last, ClipRequest(id: rec.id, start: rec.start, end: rec.end))
            XCTAssertNil(s.log.holdStart)
            XCTAssertEqual(rec.marks.map(\.time), rec.marks.map(\.time).sorted())
            XCTAssertGreaterThan(rec.trail.count, 60)
            XCTAssertTrue(rec.trail.allSatisfy { $0.time >= rec.start && $0.time <= rec.end })
            let hits = rec.marks.filter { if case .hit = $0.kind { return true } else { return false } }
            truth += r.hits.count
            let ok = r.hits.filter { h in hits.contains { abs($0.time - 100 - h.t) < 0.12 } }.count
            found += ok
            if ProcessInfo.processInfo.environment["VERBOSE"] != nil { print("ROW", seed, r.hits.map { $0.t }, r.bounces.map(\.time), rec.marks.map { m -> String in if case .hit(let t, _) = m.kind { return String(format: "hit %@ %.2f", "\(t)", m.time - 100) } else { return String(format: "b %.2f", m.time - 100) } }) }
            extra += hits.count - ok
        }
        print("ROW strokes found \(found)/\(truth) extra \(extra) graded \(graded)")
        XCTAssertGreaterThanOrEqual(graded, 9)
        XCTAssertGreaterThanOrEqual(Double(found) / Double(truth), 0.7)
        XCTAssertLessThanOrEqual(extra, graded / 2)
    }

    func testCorrectionsStayOnTheSameRecord() throws {
        var (s, sim, rng) = try session()
        let r = farServe(long: false)
        _ = r.run(s, sim, tail: 5, rng: &rng)
        XCTAssertEqual(s.log.records.count, 1)
        let id = s.log.records[0].id, clip = [s.log.records[0].start, s.log.records[0].end]
        XCTAssertEqual(s.log.records[0].winner, .a)
        XCTAssertEqual(s.takeClipRequests().count, 1)

        _ = s.overturnLast()
        XCTAssertEqual(s.log.records.map(\.id), [id])
        XCTAssertEqual(s.log.records[0].winner, .b)
        XCTAssertEqual([s.log.records[0].start, s.log.records[0].end], clip)

        s.adjust(.swapEnds); s.undo() // 復原的是換邊，不是這一球
        XCTAssertEqual(s.log.records[0].status, .decided)
        s.undo()
        XCTAssertEqual(s.log.records[0].status, .revoked)
        XCTAssertNil(s.log.records[0].winner)
        XCTAssertTrue(s.takeClipRequests().isEmpty)
    }

    func testManualPointKeepsRecentVideo() throws {
        let (s, _, _) = try session()
        for t in stride(from: 100.0, to: 120, by: 0.1) { _ = s.process(time: t, candidates: []) }
        _ = s.resolve(.point(.near))
        let rec = try XCTUnwrap(s.log.records.first)
        XCTAssertEqual(rec.end - rec.start, RallyLog.manualLookback, accuracy: 0.2)
        // 連按只是修正比分，不該再產生片段；復原也不會動到前一球。
        _ = s.resolve(.point(.near))
        XCTAssertEqual(s.log.records.count, 1)
        s.undo()
        XCTAssertEqual(s.log.records[0].status, .decided)
    }

    /// 等待確認時就能看回放；看的時候不會自動判決，確認後仍是同一筆。
    func testPendingBallCanBeReviewedBeforeDeciding() throws {
        var (s, sim, rng) = try session(delay: 5)
        // 壓線的回球，之後沒有人再打。
        let r = RallySimulator(serveFrom: Vec3(-1, 11.9, 2.7), shots: [
            Shot(side: .far, target: Vec2(2, -5), flight: 0.62, spin: 0.1, end: .afterBounce(0.4)),
            Shot(side: .near, target: Vec2(1, Court.halfLength + Court.contactRadius), flight: 1.2, end: .dead)])
        for _ in 0..<1 { _ = r.run(s, sim, tail: 3.4, rng: &rng) }
        let rec = try XCTUnwrap(s.log.records.first)
        guard rec.status == .pending else { return XCTFail("應等待確認：\(rec.status) \(String(describing: rec.decision))") }
        let request = s.takeClipRequests()
        XCTAssertEqual(request.count, 1)
        s.holdPending()
        let t0 = s.snapshot.time
        for i in 1...300 { XCTAssertTrue(s.process(time: t0 + Double(i) * 0.1, candidates: []).isEmpty) }
        XCTAssertNil(s.snapshot.pending?.deadline)
        _ = s.resolve(.point(.near))
        XCTAssertEqual(s.log.records.map(\.id), [rec.id])
        XCTAssertEqual(s.log.records[0].status, .decided)
        XCTAssertEqual(s.log.records[0].end, rec.end, "討論時間不應進入片段")
        XCTAssertTrue(s.takeClipRequests().isEmpty)
    }

    /// 兩個時間點太近時不能讓搜尋範圍反轉。
    func testInferringHitBetweenCloseMarks() {
        var log = RallyLog()
        let m = try! MatchEngine(rules: MatchRules(), players: Player.defaults(for: .singles), nearTeam: .a)
        log.begin(at: 10, match: m)
        log.add(RallyMark(time: 10, kind: .hit(.a, isServe: true)))
        log.observe((0..<60).map { BallObservation(time: 10 + Double($0) / 60, position: Vec2(Double($0), 0)) }, now: 11)
        log.inferHit(by: .b, isServe: false, beforeBounce: 10.15, imageWidth: 1920)
        log.inferHit(by: .a, isServe: false, beforeBounce: 10.2, imageWidth: 1920)
        XCTAssertTrue(log.isOpen)
    }

    func testReplayedBallIsKeptWithoutScore() {
        var log = RallyLog()
        let m = try! MatchEngine(rules: MatchRules(), players: Player.defaults(for: .singles), nearTeam: .a)
        log.begin(at: 10, match: m)
        log.add(RallyMark(time: 9.2, kind: .hit(.a, isServe: true)))
        log.add(RallyMark(time: 10, kind: .hit(.a, isServe: true))) // 真正的發球取代拋球
        log.add(RallyMark(time: 10.6, kind: .bounce(nil)))
        XCTAssertEqual(log.holdStart, 8)
        log.markReplayed(now: 13)
        XCTAssertEqual(log.records.map(\.status), [.replayed])
        XCTAssertEqual(log.records[0].strokes, 1)
        XCTAssertEqual(log.takeRequests(), [ClipRequest(id: 1, start: 8, end: 13)])
        XCTAssertEqual(log.records[0].mark(after: 10)?.time, 10.6)
        XCTAssertEqual(log.records[0].mark(before: 10.6)?.time, 10)
    }

    /// 發球掛網：依規則重發時不扣機會、不計分，並可接著發下一球；關閉時算失誤。
    func testNetServeReplayKeepsTheAttempt() throws {
        var replayed = 0
        for replays in [true, false] {
            for seed in 1...6 {
                var (s, sim, rng) = try session(netReplays: replays, seed: UInt64(seed))
                let net = RallySimulator(serveFrom: Vec3(-1, 11.9, 2.7),
                                         shots: [Shot(side: .far, target: Vec2(2, -2), flight: 0.75, spin: 0.1, end: .dead, hitsNet: true)])
                let events = net.run(s, sim, tail: 5, rng: &rng)
                if replays {
                    XCTAssertEqual(s.match.state.faults, 0)
                    XCTAssertEqual(s.match.state.points, [0, 0])
                    guard events.contains(.serveReplayed) else { continue }
                    replayed += 1
                    XCTAssertEqual(s.log.records.last?.status, .replayed)
                    XCTAssertEqual(Phrases.result(s.log.records.last!, in: s.match), Phrases.netServeReplay)
                    _ = farServe(long: true).run(s, sim, tail: 5, offset: net.end + 5.1, rng: &rng)
                    XCTAssertEqual(s.match.state.faults, 1)
                } else {
                    XCTAssertFalse(events.contains(.serveReplayed))
                }
            }
        }
        XCTAssertGreaterThanOrEqual(replayed, 5, "掛網的發球應該大多認得出來")
    }
}
