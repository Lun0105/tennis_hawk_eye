import XCTest
@testable import TennisCore

final class ScoringTests: XCTestCase {
    func engine(_ f: MatchFormat = .singles, near: Team = .a, _ edit: (inout MatchRules) -> Void = { _ in }) throws -> MatchEngine {
        var r = MatchRules()
        r.format = f
        r.serveOrder = Array(0..<f.playerCount)
        edit(&r)
        return try MatchEngine(rules: r, players: Player.defaults(for: f), nearTeam: near)
    }
    func points(_ e: inout MatchEngine, _ s: String) { for c in s { e.apply(.pointWon(c == "a" ? .a : .b)) } }
    func games(_ e: inout MatchEngine, _ s: String) { for c in s { points(&e, String(repeating: String(c), count: 4)) } }

    func testDeuceAndAdvantage() throws {
        var e = try engine()
        points(&e, "aaabbb")
        XCTAssertEqual(e.spokenScore, "平分")
        points(&e, "a"); XCTAssertEqual(e.pointText(for: .a), "AD"); XCTAssertEqual(e.pointText(for: .b), "40")
        points(&e, "b"); XCTAssertEqual(e.pointText(for: .a), "40")
        points(&e, "bb"); XCTAssertEqual(e.state.games, [0, 1])
    }

    func testNoAdAndCustomPointsPerGame() throws {
        var e = try engine { $0.traditional.advantage = false }
        points(&e, "aaabbb"); XCTAssertTrue(e.isDecidingPoint)
        points(&e, "b"); XCTAssertEqual(e.state.games, [0, 1])
        var f = try engine { $0.traditional.pointsPerGame = 6 }
        points(&f, "aaaaa"); XCTAssertEqual(f.state.games, [0, 0]); XCTAssertEqual(f.pointText(for: .a), "5")
        points(&f, "a"); XCTAssertEqual(f.state.games, [1, 0])
    }

    func testServeAttempts() throws {
        for n in 1...3 {
            var e = try engine { $0.serveAttempts = n }
            for k in 1..<max(n, 1) + 1 {
                XCTAssertEqual(e.state.points, [0, 0])
                e.apply(.fault)
                XCTAssertEqual(e.state.points[1], k == n ? 1 : 0)
            }
            XCTAssertEqual(e.state.faults, 0)
        }
        var e = try engine()
        e.apply(.fault); points(&e, "a"); XCTAssertEqual(e.state.faults, 0)
        e.apply(.fault); XCTAssertEqual(e.apply(.fault), [.doubleFault(.a)])
    }

    func testServerRotationSetsAndEnds() throws {
        var e = try engine(.doubles)
        XCTAssertEqual(e.state.serverID, 0); XCTAssertEqual(e.state.nearTeam, .a)
        var servers: [Int] = [], ends: [Team] = []
        for _ in 0..<6 { servers.append(e.state.serverID); ends.append(e.state.nearTeam); games(&e, "a") }
        XCTAssertEqual(servers, [0, 1, 2, 3, 0, 1])
        XCTAssertEqual(ends, [.a, .b, .b, .a, .a, .b]) // 第 1、3、5 局後換邊
        XCTAssertEqual(e.state.setsWon, [1, 0]); XCTAssertEqual(e.state.completedSets.first?.games, [6, 0])
        XCTAssertEqual(e.state.nearTeam, .b); games(&e, "a"); XCTAssertEqual(e.state.nearTeam, .a)
        games(&e, "aaaaa"); XCTAssertEqual(e.state.winner, .a)
        XCTAssertEqual(e.apply(.pointWon(.b)), [])
    }

    func testTiebreak() throws {
        var e = try engine()
        games(&e, "abababababab")
        XCTAssertTrue(e.state.isTiebreak); XCTAssertEqual(e.state.serverID, 0)
        let end = e.state.nearTeam
        var servers: [Int] = []
        for i in 0..<12 {
            servers.append(e.state.serverID)
            XCTAssertEqual(e.state.nearTeam, i < 6 ? end : end.other)
            points(&e, i % 2 == 0 ? "a" : "b")
        }
        XCTAssertEqual(servers, [0, 1, 1, 0, 0, 1, 1, 0, 0, 1, 1, 0])
        points(&e, "a"); XCTAssertTrue(e.state.isTiebreak); points(&e, "a")
        XCTAssertEqual(e.state.completedSets.last?.games, [7, 6])
        XCTAssertEqual(e.state.serverID, 1) // 搶七先發者，下一盤先接發
    }

    func testMatchTiebreak() throws {
        var e = try engine { $0.traditional.finalSetMatchTiebreak = true }
        games(&e, "aaaaaabbbbbb"); XCTAssertTrue(e.state.isTiebreak)
        points(&e, "aaaaaaaaa"); XCTAssertNil(e.state.winner); points(&e, "a"); XCTAssertEqual(e.state.winner, .a)
    }

    func testRallyScoring() throws {
        var e = try engine { $0.system = .rally; $0.rally.pointsPerGame = 21; $0.switchEnds = false; $0.rally.rotation = .everyPoints(5) }
        points(&e, "aaaaa"); XCTAssertEqual(e.state.serverID, 1)
        points(&e, String(repeating: "ab", count: 15) + "bbbbb"); XCTAssertEqual(e.state.points, [20, 20])
        points(&e, "a"); XCTAssertNil(e.state.winner); points(&e, "a"); XCTAssertEqual(e.state.winner, .a)

        var c = try engine { $0.system = .rally; $0.rally.pointsPerGame = 3; $0.rally.pointCap = 4 }
        points(&c, "abab" + "ab"); XCTAssertNil(c.state.winner); points(&c, "b"); XCTAssertEqual(c.state.winner, .b)
        var g = try engine { $0.system = .rally; $0.rally.pointsPerGame = 3; $0.rally.gamesToWin = 2 }
        points(&g, "aaa"); XCTAssertEqual(g.state.serverID, 1); XCTAssertEqual(g.state.nearTeam, .b)
    }

    func testWinnerServesRotatesWithinTeam() throws {
        var e = try engine(.doubles) { $0.system = .rally; $0.rally.rotation = .winnerServes }
        XCTAssertEqual(e.state.serverID, 0)
        points(&e, "a"); XCTAssertEqual(e.state.serverID, 0)
        points(&e, "b"); XCTAssertEqual(e.state.serverID, 1)
        points(&e, "a"); XCTAssertEqual(e.state.serverID, 2)
        points(&e, "b"); XCTAssertEqual(e.state.serverID, 3)
        points(&e, "a"); XCTAssertEqual(e.state.serverID, 0)
    }

    func testCustomOrderOverrideAndUndo() throws {
        var e = try engine(.doubles) { $0.serveOrder = [3, 2, 1, 0] }
        XCTAssertEqual(e.state.serverID, 3)
        games(&e, "a"); XCTAssertEqual(e.state.serverID, 2)
        e.apply(.setServer(0)); XCTAssertEqual(e.state.serverID, 0)
        let before = e.state
        e.apply(.fault); e.apply(.fault); XCTAssertNotEqual(e.state, before)
        e.undo(); e.undo(); XCTAssertEqual(e.state, before)
        games(&e, "a"); XCTAssertEqual(e.state.serverID, 3)
        XCTAssertThrowsError(try engine(.doubles) { $0.serveOrder = [0, 2, 1, 3] })
        XCTAssertThrowsError(try engine { $0.serveAttempts = 0 })
    }

    func testServeCourt() throws {
        var e = try engine()
        XCTAssertEqual(e.state.serveCourt, .deuce); points(&e, "a"); XCTAssertEqual(e.state.serveCourt, .ad)
        e.apply(.toggleServeCourt); XCTAssertEqual(e.state.serveCourt, .deuce)
        points(&e, "a"); XCTAssertEqual(e.state.serveCourt, .deuce)
    }

    /// 練習賽規則：一局 6 分、平分後領先 2 分、每 2 分換發球、每分 4 次機會。
    func testPracticeGame() throws {
        var e = try engine { $0.system = .rally; $0.rally.pointsPerGame = 6; $0.serveAttempts = 4; $0.switchEnds = false }
        for _ in 0..<3 { e.apply(.fault) }
        XCTAssertEqual(e.state.points, [0, 0]); XCTAssertEqual(e.state.faults, 3)
        XCTAssertTrue(Phrases.serveStatus(e).contains("第四發"))
        e.apply(.fault); XCTAssertEqual(e.state.points, [0, 1]); XCTAssertEqual(e.state.serverID, 0)
        points(&e, "a"); XCTAssertEqual(e.state.serverID, 1)
        points(&e, "abababab"); XCTAssertEqual(e.state.points, [5, 5]); XCTAssertNil(e.state.winner)
        points(&e, "a"); XCTAssertNil(e.state.winner)
        points(&e, "a"); XCTAssertEqual(e.state.winner, .a)
    }
}
