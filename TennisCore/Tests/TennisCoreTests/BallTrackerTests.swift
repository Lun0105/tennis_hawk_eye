import XCTest
@testable import TennisCore

/// 真實球場常見、會騙過追蹤的情況。
final class BallTrackerTests: XCTestCase {
    /// 滾到場邊停住的球不能佔住追蹤，讓下一顆發球被忽略。
    func testLeavesStillObjectForTheNextBall() {
        var t = BallTracker(imageWidth: 1920)
        for i in 0..<200 {
            let time = Double(i) / 60
            var c = [BallCandidate(position: Vec2(400 + 6 * Double(min(i, 20)), 950), area: 8, score: 0.6)]
            if i >= 90 { let k = Double(i - 90); c.append(BallCandidate(position: Vec2(900 + 4 * k, 600 - 8 * k + 0.05 * k * k), area: 9, score: 0.9)) }
            t.process(time: time, candidates: c)
            if i == 80 { XCTAssertLessThan(t.velocity.length, 60) }
            if i >= 105 {
                let k = Double(i - 90)
                XCTAssertLessThan(((t.current?.position ?? Vec2(0, 0)) - Vec2(900 + 4 * k, 600 - 8 * k + 0.05 * k * k)).length, 5, "第 \(i) 格")
            }
        }
    }

    /// 落地瞬間球與影子重疊；反彈後要跟著球，不是影子。
    func testFollowsBallNotItsShadow() {
        var t = BallTracker(imageWidth: 1920)
        func ball(_ i: Int) -> Vec2 {
            let k = Double(i) - 40
            return Vec2(1000 + 5 * Double(i), 700 - (k < 0 ? -9 * k : 7 * k - 0.12 * k * k))
        }
        for i in 0..<70 {
            let shadow = Vec2(1000 + 5 * Double(i), 704)
            var c = [BallCandidate(position: shadow, area: 7, score: 0.1)]
            if abs(i - 40) > 1 { c.append(BallCandidate(position: ball(i), area: 9, score: 0.95)) }
            t.process(time: Double(i) / 60, candidates: c)
        }
        XCTAssertLessThan((t.current!.position - ball(69)).length, 2)
        let wrong = t.path.filter { o in let i = Int((o.time * 60).rounded()); return abs(i - 40) > 2 && (o.position - ball(i)).length > 6 }
        XCTAssertTrue(wrong.isEmpty, "\(wrong.count) 個觀測跟到影子")
    }

    /// 彈起時跟丟 0.2 秒，接回來後落點仍要算得出來。
    func testFindsBounceInsideRelinkedGap() throws {
        var rng = SeededRandom(5)
        let sim = SimCamera(height: 3, behind: 8, x: 0.5), cam = try sim.calibrated(rng: &rng)
        let r = RallySimulator(serveFrom: Vec3(1, -11.5, 1), shots: [Shot(side: .near, target: Vec2(2, 9), flight: 1.2, spin: 0.1, end: .afterBounce(0.6))], start: 0.2, fps: 60, toss: false)
        let truth = r.bounces[0]
        var analyzer = FlightAnalyzer(camera: cam), path: [BallObservation] = [], held: [BallObservation] = [], found: [BounceEvent] = []
        for i in 0..<Int(r.end * 60) {
            let t = Double(i) / 60
            guard let p = r.position(at: t) else { continue }
            held.append(BallObservation(time: t, position: sim.project(p)))
            if t > truth.time, t < truth.time + 0.22 { continue } // 期間沒有主軌跡
            path += held
            held = []
            if case .bounce(let b)? = analyzer.analyze(path: path, pathID: 0) { found.append(b) }
        }
        XCTAssertEqual(found.count, 1)
        XCTAssertLessThan(((found.first?.position ?? Vec2(0, 0)) - truth.position).length, 0.1)
    }
}
