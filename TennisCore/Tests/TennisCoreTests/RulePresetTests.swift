import XCTest
@testable import TennisCore

final class RulePresetTests: XCTestCase {
    func testApplyingKeepsPlayersAndServeOrder() throws {
        var s = MatchSetup()
        s.format = .doubles
        s.players[1].name = "小華"
        s.firstServer = 1
        let order = s.rules.serveOrder
        for p in RulePresets.builtIn {
            s.ruleSet = p.rules
            XCTAssertEqual(s.ruleSet, p.rules)
            XCTAssertEqual(s.rules.serveOrder, order); XCTAssertEqual(s.players[1].name, "小華"); XCTAssertEqual(s.format, .doubles)
            XCTAssertNoThrow(try s.makeMatch())
        }
    }

    func testAppliesCappedRulesExactly() {
        var r = RuleSet(), s = MatchSetup()
        r.system = .rally; r.rally.pointsPerGame = 9; r.rally.pointCap = 13
        s.rally.pointsPerGame = 21; s.rally.pointCap = 30
        s.ruleSet = r
        XCTAssertEqual(s.ruleSet, r)
    }

    func testSaveUpdateRemovePersist() throws {
        var p = RulePresets(), r = RuleSet()
        XCTAssertEqual(p.matching(r)?.name, "標準三盤兩勝")
        r.serveAttempts = 1
        XCTAssertNil(p.matching(r))
        XCTAssertEqual(p.save(r, as: " 週末練習 ").name, "週末練習")
        XCTAssertEqual(p.matching(r)?.name, "週末練習")
        r.traditional.gamesPerSet = 4
        p.save(r, as: "週末練習")
        XCTAssertEqual(p.saved.count, 1); XCTAssertEqual(p.saved[0].rules, r)
        XCTAssertEqual(p.save(r, as: "  ").name, "我的規則 1"); XCTAssertEqual(p.save(r, as: "").name, "我的規則 2")
        XCTAssertEqual(p.save(r, as: "搶 11 分").name, "搶 11 分（自訂）")
        p.remove("我的規則 1")
        XCTAssertEqual(p.saved.map(\.name), ["週末練習", "我的規則 2", "搶 11 分（自訂）"])
        XCTAssertEqual(try JSONDecoder().decode(RulePresets.self, from: JSONEncoder().encode(p)), p)
    }

    func testUnusedSystemIsIgnoredWhenMatching() {
        var r = RuleSet()
        r.rally.pointsPerGame = 21
        XCTAssertEqual(RulePresets().matching(r)?.name, "標準三盤兩勝")
        r.system = .rally
        XCTAssertNil(RulePresets().matching(r))
    }

    func testSummaries() {
        XCTAssertEqual(RulePresets.builtIn.map { Phrases.scoring($0.rules) },
                       ["三盤兩勝 · 6 局一盤 · 4 分一局 · Deuce · 搶七", "一盤 · 6 局一盤 · 4 分一局 · Deuce · 搶七", "一局 11 分 · 領先 2 分 · 每 2 分換發球"])
    }

    /// 掛網重發要跟著組合儲存與套用，沒有這個欄位的舊存檔也要讀得出來。
    func testNetServeReplayIsStoredAndOldArchivesStillLoad() throws {
        var s = MatchSetup()
        s.netServeReplays = true
        let r = s.ruleSet
        XCTAssertNil(RulePresets().matching(r))
        var t = MatchSetup()
        t.ruleSet = r
        XCTAssertTrue(t.netServeReplays)
        t.ruleSet = RuleSet()
        XCTAssertFalse(t.netServeReplays)
        XCTAssertEqual(RulePresets().matching(t.ruleSet)?.name, "標準三盤兩勝")
        let old = try JSONEncoder().encode(MatchRules())
        XCTAssertFalse(String(decoding: old, as: UTF8.self).contains("netServeReplays"))
        XCTAssertNil(try JSONDecoder().decode(MatchRules.self, from: old).netServeReplays)
    }
}
