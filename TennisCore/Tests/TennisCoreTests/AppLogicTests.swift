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

    /// 球僮與主審站在網柱旁或後牆前，不能佔走球員的名額。
    func testBystandersDoNotTakePlayerSlots() throws {
        var rng = SeededRandom(2)
        let sim = SimCamera(height: 2.5, behind: 8, x: 0), cam = try sim.calibrated(rng: &rng)
        func box(_ x: Double, _ y: Double) -> ImageRect {
            let foot = cam.project(Vec3(x, y, 0))!, head = cam.project(Vec3(x, y, 1.8))!, w = (foot.y - head.y) * 0.2
            return ImageRect(minX: foot.x - w, minY: head.y, maxX: foot.x + w, maxY: foot.y)
        }
        let staff = [box(7.5, 0.5), box(-7.5, -0.5), box(0, 16.5)]
        var t = PlayerTracker(format: .doubles)
        for i in 0..<5 { t.process(time: Double(i) * 0.1, boxes: staff, camera: cam) }
        XCTAssertTrue(t.players.isEmpty)
        t.process(time: 0.6, boxes: staff + [box(2, 12.5), box(-2, 3)], camera: cam)
        XCTAssertEqual(t.players.filter { $0.side == .far }.count, 2)
    }

    /// 搜尋區塊要是正方形、留在畫面內，並蓋住整個寬度。
    func testPlayerSearchTiles() throws {
        var rng = SeededRandom(3)
        let sim = SimCamera(height: 2.5, behind: 8, x: 0), cam = try sim.calibrated(rng: &rng)
        for far in [false, true] {
            let tiles = PlayerSearch.tiles(camera: cam, far: far)
            XCTAssertTrue((2...5).contains(tiles.count), "\(tiles.count) 塊")
            for r in tiles {
                XCTAssertEqual(r.width, r.height, accuracy: 0.01)
                XCTAssertTrue(r.minX >= 0 && r.minY >= 0 && r.maxX <= cam.width + 0.01 && r.maxY <= cam.height + 0.01)
            }
            for (a, b) in zip(tiles, tiles.dropFirst()) { XCTAssertLessThan(b.minX, a.maxX) }
            if far {
                for x in [-5.0, 0, 5] {
                    let p = cam.project(Vec3(x, 12.5, 1))!
                    XCTAssertTrue(tiles.contains { $0.distance(to: p) == 0 })
                }
            }
        }
    }
}
