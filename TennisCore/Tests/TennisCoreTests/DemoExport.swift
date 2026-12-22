import XCTest
@testable import TennisCore

/// 產生 README 截圖用的示範比賽。平時略過；DEMO_OUT 指定輸出檔時才執行，之後由 Demo/render.py 繪成影片。
final class DemoExport: XCTestCase {
    struct Output: Codable {
        struct Frame: Codable { var t: Double, ball: [Double]?, previous: [Double]?, boxes: [[Double]], feet: [[Double]], swing: [Double] }
        var width: Double, height: Double, focal: Double, position: [Double], target: [Double]
        var landmarks: [String: [Double]]
        var frames: [Frame]
    }

    static let camera = SimCamera(height: 3.2, behind: 6.6, x: 0.6)

    /// A 在近端發球：回合出界、一發失誤、二發 ace、壓線待確認。
    static func rallies() -> [RallySimulator] {
        func deuce(_ y: Double, _ end: Shot.End) -> Shot { Shot(side: .near, target: Vec2(-2, y), flight: 0.62, spin: 0.1, end: end) }
        func ad(_ x: Double, _ y: Double) -> Shot { Shot(side: .near, target: Vec2(x, y), flight: 0.6, spin: 0.1, end: .dead) }
        let right = Vec3(0.8, -11.9, 2.7), left = Vec3(-0.8, -11.9, 2.7)
        return [
            RallySimulator(serveFrom: right, shots: [
                deuce(5, .afterBounce(0.45)), Shot(side: .far, target: Vec2(1.6, -8.6), flight: 1.25, end: .afterBounce(0.5)),
                Shot(side: .near, target: Vec2(-1.5, 8.8), flight: 1.2, end: .afterBounce(0.5)),
                Shot(side: .far, target: Vec2(-2.2, -8.4), flight: 1.25, end: .afterBounce(0.5)),
                Shot(side: .near, target: Vec2(4.55, 7.5), flight: 1.15, end: .dead)]),
            RallySimulator(serveFrom: left, shots: [ad(2, 7.3)]),
            RallySimulator(serveFrom: left, shots: [ad(3.4, 5.4)]),
            RallySimulator(serveFrom: right, shots: [
                deuce(5, .afterBounce(0.45)), Shot(side: .far, target: Vec2(1.2, -8.6), flight: 1.25, end: .afterBounce(0.5)),
                Shot(side: .near, target: Vec2(1.5, Court.halfLength + 0.145), flight: 1.25, end: .dead)]),
        ]
    }

    func testExport() throws {
        guard let path = ProcessInfo.processInfo.environment["DEMO_OUT"] else { throw XCTSkip("只在產生示範影片時執行") }
        let cam = Self.camera, sims = Self.rallies()
        var out = Output(width: cam.width, height: cam.height, focal: cam.focal,
                         position: [cam.position.x, cam.position.y, cam.position.z], target: [cam.target.x, cam.target.y, cam.target.z],
                         landmarks: Dictionary(uniqueKeysWithValues: CourtLandmark.required.map { m in
                             let p = cam.project(Vec3(m.position.x, m.position.y, 0)); return (m.rawValue, [p.x, p.y])
                         }), frames: [])
        var offset = 0.0, n = 0
        for (i, r) in sims.enumerated() {
            // 球落定後等判決與下一次發球；最後一球多留時間等待確認。
            let length = r.end + (i == sims.count - 1 ? 4.0 : 2.4)
            while Double(n) / 60 < offset + length {
                let t = Double(n) / 60 - offset
                n += 1
                func ball(_ t: Double) -> [Double]? { r.position(at: t).map { [$0.x, $0.y, $0.z] } }
                let boxes = [CourtSide.near, .far].map { r.box($0, at: t, cam) }
                out.frames.append(.init(
                    t: offset + t, ball: ball(t), previous: ball(t - 1.0 / 500),
                    boxes: boxes.map { [$0.minX, $0.minY, $0.maxX, $0.maxY] },
                    feet: boxes.map { let g = try! cam.calibratedExactly().groundPoint(Vec2(($0.minX + $0.maxX) / 2, $0.maxY))!; return [g.x, g.y] },
                    // 距離最近一次擊球的時間，用來畫揮拍。
                    swing: [CourtSide.near, .far].map { s in r.hits.filter { $0.side == s }.map { t - $0.t }.min { abs($0) < abs($1) } ?? 99 }))
            }
            offset += length
        }
        try JSONEncoder().encode(out).write(to: URL(fileURLWithPath: path))
    }
}

private extension SimCamera {
    func calibratedExactly() throws -> CameraModel { var g = SeededRandom(1); return try calibrated(rng: &g) }
}
