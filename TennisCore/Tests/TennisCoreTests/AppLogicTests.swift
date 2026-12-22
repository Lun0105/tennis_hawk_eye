import XCTest
@testable import TennisCore

final class AppLogicTests: XCTestCase {
    func testEveryServeOrderChoiceIsValid() throws {
        var s = MatchSetup()
        s.format = .doubles
        for f in 0..<4 {
            s.firstServer = f
            for second in s.secondServerChoices {
                s.secondServer = second.id
                XCTAssertEqual(Array(s.rules.serveOrder.prefix(2)), [f, second.id])
                XCTAssertNoThrow(try s.makeMatch())
            }
        }
        s.format = .singles
        s.firstServer = 1
        XCTAssertEqual(s.rules.serveOrder, [1, 0]); XCTAssertNoThrow(try s.makeMatch())
    }

    func testFormatChangeKeepsNamesAndPersists() throws {
        var s = MatchSetup()
        s.players[0].name = "小明"; s.players[1].name = "  "
        s.format = .doubles
        XCTAssertEqual(s.players[0].name, "小明"); XCTAssertEqual(s.players.count, 4)
        XCTAssertEqual(try s.makeMatch().players[1].name, "球員 2")
        s.rally.rotation = .winnerServes
        XCTAssertEqual(try JSONDecoder().decode(MatchSetup.self, from: JSONEncoder().encode(s)), s)
        s.rally.pointCap = 15; s.rally.pointsPerGame = 21
        XCTAssertEqual(s.rally.pointCap, 21)
        s.rally.pointCap -= 1
        XCTAssertEqual(s.rally.pointCap, 0, "往下調要能關閉封頂")
        s.rally.pointCap += 1
        XCTAssertEqual(s.rally.pointCap, 21)
    }

    func testSpeech() throws {
        var m = try MatchSetup().makeMatch()
        func say(_ o: RallyOutcome, _ r: DecisionReason, _ e: MatchEvent) -> String? {
            let ms = m.apply(e)
            return Phrases.speech(for: .decision(Decision(outcome: o, reason: r, call: nil), milestones: ms), match: m)
        }
        XCTAssertEqual(say(.fault, .serveOut, .fault), "失誤")
        XCTAssertEqual(say(.fault, .serveNet, .fault), "雙誤，0 比 15")
        XCTAssertEqual(say(.point(.near), .doubleBounce, .pointWon(.a)), "15 平")
        XCTAssertEqual(say(.point(.near), .out, .pointWon(.a)), "出界，30 比 15")
        _ = m.apply(.pointWon(.a))
        XCTAssertEqual(say(.point(.near), .out, .pointWon(.a)), "出界，球員 1 贏得這一局，換邊")
    }
}
