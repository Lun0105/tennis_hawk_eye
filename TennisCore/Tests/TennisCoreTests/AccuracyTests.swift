import XCTest
@testable import TennisCore

final class AccuracyTests: XCTestCase {
    func testCalibrationRecoversCamera() throws {
        var rng = SeededRandom(1)
        for h in [1.5, 2.5, 4.0] {
            for x in [-3.0, 0.0, 2.0] {
                for known in [true, false] {
                    let sim = SimCamera(height: h, behind: 6.4, x: x)
                    let m = try sim.calibrated(focalKnown: known, rng: &rng)
                    XCTAssertLessThan((m.position - sim.position).length, 0.02, "h=\(h) x=\(x) known=\(known)")
                    XCTAssertEqual(m.focal, sim.focal, accuracy: sim.focal * 0.003)
                    for p in [Vec3(3, 9, 1), Vec3(-4, -8, 2)] {
                        XCTAssertLessThan((m.project(p)! - sim.project(p)).length, 0.3)
                    }
                    let g = m.groundPoint(sim.project(Vec3(2, 7, 0)))!
                    XCTAssertLessThan((g - Vec2(2, 7)).length, 0.01)
                }
            }
        }
    }

    func testCalibrationRejectsBadInput() {
        let line = (0..<4).map { CameraModel.Correspondence(world: Vec2(Double($0), 0), image: Vec2(Double($0) * 10, 5)) }
        XCTAssertThrowsError(try CameraModel(points: line, width: 1920, height: 1080))
        XCTAssertThrowsError(try CameraModel(points: Array(line.prefix(3)), width: 1920, height: 1080))
    }

    func testServiceBoxes() {
        let judge = LineJudge(), s = Vec2(0.02, 0.02)
        func v(_ p: Vec2, _ side: CourtSide, _ c: ServeCourt) -> LineVerdict {
            judge.judge(p, sigma: s, time: 0, region: .serviceBox(server: side, court: c)).verdict
        }
        XCTAssertEqual(v(Vec2(-2, 5), .near, .deuce), .in); XCTAssertEqual(v(Vec2(2, 5), .near, .deuce), .out)
        XCTAssertEqual(v(Vec2(2, 5), .near, .ad), .in); XCTAssertEqual(v(Vec2(2, -5), .far, .deuce), .in)
        XCTAssertEqual(v(Vec2(-2, -5), .far, .ad), .in); XCTAssertEqual(v(Vec2(-2, 6.6), .near, .deuce), .out)
        XCTAssertEqual(v(Vec2(-2, 6.42), .near, .deuce), .uncertain)
    }

    struct Stats {
        var found = 0, total = 0, extra = 0, ex: [Double] = [], ey: [Double] = [], z: [Double] = [], sy: [Double] = []
        var kinks = 0
    }

    static func measure(height: Double, width: Double, fps: Double, side: CourtSide, click: Double, seeds: Range<UInt64>) throws -> Stats {
        var st = Stats()
        for seed in seeds {
            var rng = SeededRandom(seed)
            let sim = SimCamera(height: height, behind: 6.4, x: .random(in: -2...2, using: &rng), width: width)
            let cam = try sim.calibrated(clickError: click, rng: &rng)
            let from = Vec3(.random(in: -3...3, using: &rng), -side.sign * 12, .random(in: 0.6...1.1, using: &rng))
            let target = Vec2(.random(in: -4.5...4.5, using: &rng), side.sign * .random(in: 9.5...12.6, using: &rng))
            let r = RallySimulator(serveFrom: from, shots: [Shot(side: side.other, target: target, flight: .random(in: 0.9...1.5, using: &rng), spin: .random(in: 0...0.25, using: &rng), end: .afterBounce(0.35))], start: 0.5, fps: fps, toss: false)
            let landing = sim.project(Vec3(r.bounces[0].position.x, r.bounces[0].position.y, 0))
            guard landing.x > 20, landing.x < width - 20, landing.y < sim.height - 40 else { continue }
            var an = FlightAnalyzer(camera: cam)
            var path: [BallObservation] = []
            var events: [FlightEvent] = []
            var t = 0.0
            while t < r.end {
                t += 1 / fps
                guard let p = r.position(at: t), Double.random(in: 0...1, using: &rng) > 0.05 else { continue }
                let q = sim.project(p)
                guard q.x > 0, q.x < sim.width, q.y > 0, q.y < sim.height else { continue }
                path.append(BallObservation(time: t, position: q + Vec2(rng.gauss(), rng.gauss()) * 0.7))
                if let e = an.analyze(path: path, pathID: 0) { events.append(e) }
            }
            if let e = an.analyze(path: path, pathID: 0, flush: true) { events.append(e) }
            st.total += 1
            let truth = r.bounces[0]
            var hit = false
            for e in events {
                if case .bounce(let b) = e, abs(b.time - truth.time) < 0.05, !hit {
                    hit = true
                    let d = b.position - truth.position
                    st.ex.append(d.x); st.ey.append(d.y); st.z.append(d.y / b.sigma.y); st.sy.append(b.sigma.y)
                } else if case .kink = e { st.kinks += 1 } else { st.extra += 1 }
            }
            if hit { st.found += 1 }
        }
        return st
    }

    static func rms(_ v: [Double]) -> Double { (v.reduce(0) { $0 + $1 * $1 } / Double(max(v.count, 1))).squareRoot() }

    /// 不同架設條件下的落點誤差；TABLE=1 時以較多樣本列出完整表格。
    func testBounceAccuracy() throws {
        let full = ProcessInfo.processInfo.environment["TABLE"] != nil
        let first = UInt64(ProcessInfo.processInfo.environment["SEED0"] ?? "1") ?? 1
        let seeds = first..<(first + (full ? 100 : 30))
        print("ROW 高度/對點誤差px | 解析度 | fps | 半場 | 偵測率 | 誤報 | 左右 cm | 前後 cm | 標準化誤差")
        let setups = full ? [(1.5, 0.3), (2.5, 0.3), (2.5, 1.5), (4.0, 0.3)] : [(2.5, 0.3)]
        let formats = full ? [(1920.0, 30.0), (1920, 60), (3840, 60)] : [(1920.0, 60.0), (3840, 60)]
        for side in [CourtSide.far, .near] {
            for (h, click) in setups {
                for (w, fps) in formats {
                    let s = try Self.measure(height: h, width: w, fps: fps, side: side, click: click, seeds: seeds)
                    print(String(format: "ROW %.1f/%.1f | %.0f | %.0f | \(side.rawValue) | %d/%d | %d | %.1f | %.1f | %.2f",
                                 h, click, w, fps, s.found, s.total, s.extra, Self.rms(s.ex) * 100, Self.rms(s.ey) * 100, Self.rms(s.z)))
                    if fps >= 60, h == 2.5, click < 1 {
                        XCTAssertGreaterThanOrEqual(Double(s.found), 0.85 * Double(s.total))
                        XCTAssertLessThan(Self.rms(s.ey), side == .far ? 0.20 : 0.06)
                        XCTAssertLessThan(Self.rms(s.z), 1.8, "回報的不確定度必須可信")
                    }
                }
            }
        }
    }
}
