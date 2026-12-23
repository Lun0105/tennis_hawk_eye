import XCTest
import Foundation
@testable import TennisCore

/// 產生 420v 影格：球場、網子、雜訊、移動中的球員與具動態模糊的球。
final class FrameRenderer {
    let cam: SimCamera, w: Int, h: Int
    var luma: [UInt8], chroma: [UInt8]
    private var base: [UInt8], baseC: [UInt8]
    private var noise: [Int8]
    private var rng = SeededRandom(99)
    private let shutter = 1.0 / 500

    init(_ cam: SimCamera) {
        self.cam = cam
        w = Int(cam.width); h = Int(cam.height)
        base = Array(repeating: 0, count: w * h)
        baseC = Array(repeating: 128, count: w * (h / 2))
        // 反投影每個像素到地面決定顏色（2×2 超取樣）。
        let f = cam.forward
        var r = f.cross(Vec3(0, 0, 1)); r = r * (1 / r.length)
        let d = f.cross(r)
        func shade(_ u: Double, _ v: Double) -> Double {
            let dir = f + r * ((u - cam.width / 2) / cam.focal) + d * ((v - cam.height / 2) / cam.focal)
            // 網子平面 y=0：白帶與半透明網目。
            var net = 1.0, tape = false
            let sn = -cam.position.y / dir.y
            if sn > 0 {
                let p = cam.position + dir * sn
                let top = 0.914 + 0.156 * pow(min(abs(p.x) / 6.4, 1), 2)
                if abs(p.x) < 6.4, p.z > 0, p.z < top { net = 0.8; tape = p.z > top - 0.06 }
            }
            if tape { return 215 }
            guard dir.z < -1e-5 else { return 95 }
            let g = cam.position + dir * (-cam.position.z / dir.z)
            let onLine = Court.lines.contains { l in
                let lw = Court.lineWidth
                let cx0 = min(l.from.x, l.to.x), cx1 = max(l.from.x, l.to.x), cy0 = min(l.from.y, l.to.y), cy1 = max(l.from.y, l.to.y)
                if l.inward == Vec2(0, 0) { return abs(g.x) < lw / 2 && g.y > cy0 && g.y < cy1 }
                if l.inward.x != 0 { let q = (g.x - l.from.x) * l.inward.x; return q > 0 && q < lw && g.y > cy0 && g.y < cy1 }
                let q = (g.y - l.from.y) * l.inward.y
                return q > 0 && q < lw && g.x > cx0 && g.x < cx1
            }
            let inside = abs(g.x) < 5.485 && abs(g.y) < 11.885
            return (onLine ? 205 : inside ? 85 : 100) * net
        }
        for y in 0..<h { for x in 0..<w {
            var s = 0.0
            for (a, b) in [(0.25, 0.25), (0.75, 0.25), (0.25, 0.75), (0.75, 0.75)] { s += shade(Double(x) + a, Double(y) + b) }
            base[y * w + x] = UInt8(s / 4)
        } }
        // 藍色硬地：Cb 偏高。
        for i in Swift.stride(from: 0, to: baseC.count, by: 2) { baseC[i] = 145; baseC[i + 1] = 115 }
        luma = base; chroma = baseC
        noise = (0..<(1 << 20)).map { _ in 0 }
        for i in noise.indices { noise[i] = Int8(max(-12, min(12, (rng.gauss() * 2.5).rounded()))) }
    }

    func render(_ sim: RallySimulator, _ t: Double) {
        luma = base; chroma = baseC
        for side in [CourtSide.far, .near] {
            // 人形：頭、軀幹、擺動的四肢，亮度各異。
            let b = sim.box(side, at: t, cam), bw = b.width, bh = b.height
            let swing = sin(t * 7) * 0.12
            rect(b.minX + bw * 0.38, b.minY, bw * 0.24, bh * 0.13, 150, 120, 140)
            rect(b.minX + bw * 0.28, b.minY + bh * 0.14, bw * 0.44, bh * 0.36, 225, 128, 128)
            rect(b.minX + bw * (0.3 - swing), b.minY + bh * 0.5, bw * 0.17, bh * 0.5, 50, 125, 130)
            rect(b.minX + bw * (0.53 + swing), b.minY + bh * 0.5, bw * 0.17, bh * 0.5, 50, 125, 130)
            rect(b.minX + bw * (0.1 + swing), b.minY + bh * (0.2 + swing), bw * 0.14, bh * 0.25, 150, 120, 140)
        }
        if let p = sim.position(at: t), let q = sim.position(at: t - shutter) {
            let a = cam.project(p), b = cam.project(q)
            ball(a, b, cam.focal * Court.ballRadius / cam.depth(p))
        }
        let shift = Int.random(in: 0..<(1 << 19), using: &rng)
        let mask = (1 << 20) - 1
        luma.withUnsafeMutableBufferPointer { l in noise.withUnsafeBufferPointer { n in
            for i in 0..<l.count { l[i] = UInt8(max(0, min(255, Int(l[i]) + Int(n[(i &* 7 &+ shift) & mask])))) }
        } }
    }

    private func rect(_ x: Double, _ y: Double, _ rw: Double, _ rh: Double, _ l: UInt8, _ cb: UInt8, _ cr: UInt8) {
        let x0 = max(0, Int(x)), x1 = min(w, Int(x + rw)), y0 = max(0, Int(y)), y1 = min(h, Int(y + rh))
        guard x0 < x1, y0 < y1 else { return }
        for j in y0..<y1 { for i in x0..<x1 {
            luma[j * w + i] = l
            if i % 2 == 0, j % 2 == 0 { chroma[(j / 2) * w + i] = cb; chroma[(j / 2) * w + i + 1] = cr }
        } }
    }

    private func ball(_ a: Vec2, _ b: Vec2, _ r: Double) {
        let steps = max(1, Int((a - b).length / max(r * 0.5, 0.5)))
        let x0 = max(0, Int(min(a.x, b.x) - r - 1)), x1 = min(w - 1, Int(max(a.x, b.x) + r + 1))
        let y0 = max(0, Int(min(a.y, b.y) - r - 1)), y1 = min(h - 1, Int(max(a.y, b.y) + r + 1))
        guard x0 <= x1, y0 <= y1, x1 - x0 < 400, y1 - y0 < 400 else { return }
        var ca: [Int: Double] = [:]
        for j in y0...y1 { for i in x0...x1 {
            var cover = 0.0
            for k in 0...steps {
                let c = b + (a - b) * (Double(k) / Double(steps))
                for (u, v) in [(0.25, 0.25), (0.75, 0.25), (0.25, 0.75), (0.75, 0.75)] {
                    if (Vec2(Double(i) + u, Double(j) + v) - c).length < r { cover += 0.25 }
                }
            }
            cover /= Double(steps + 1)
            guard cover > 0 else { continue }
            luma[j * w + i] = UInt8(Double(luma[j * w + i]) * (1 - cover) + 205 * cover)
            ca[(j / 2) * w + (i / 2) * 2, default: 0] += cover / 4
        } }
        for (i, c) in ca { chroma[i] = UInt8(Double(chroma[i]) * (1 - c) + 55 * c) }
    }
}

final class PixelTests: XCTestCase {
    private func setup(_ width: Double, seed: UInt64) throws -> (SimCamera, FrameRenderer, CameraModel, CameraModel) {
        var rng = SeededRandom(seed)
        let sim = SimCamera(height: 2.5, behind: 6.4, x: 0.8, width: width)
        let r = FrameRenderer(sim)
        // 使用者手指對點約有 4 像素誤差。
        let rough = try sim.calibrated(clickError: 4 * width / 1920, rng: &rng)
        let refined = try XCTUnwrap(r.luma.withUnsafeBufferPointer {
            CourtLineRefiner(luma: $0.baseAddress!, stride: r.w, width: r.w, height: r.h).refine(rough, knownFocal: sim.focal)
        })
        func error(_ m: CameraModel, _ p: Vec2) -> Double { ((m.groundPoint(sim.project(Vec3(p.x, p.y, 0))) ?? Vec2(99, 99)) - p).length * 100 }
        let far = Vec2(4, 11.8), near = Vec2(-4, -11.8)
        print(String(format: "ROW 貼線 %.0f seed %d：%d 條，遠端 %.1f → %.1f cm，近端 %.1f → %.1f cm (sigma %.1f)", width, Int(seed), refined.matchedLines,
                     error(rough, far), error(refined.camera, far), error(rough, near), error(refined.camera, near), refined.camera.groundSigma(at: far).y * 100))
        XCTAssertLessThan(error(refined.camera, far), 12)
        XCTAssertLessThan(error(refined.camera, near), 3)
        return (sim, r, rough, refined.camera)
    }

    func testLineRefinement() throws { for s in 1...4 { _ = try setup(1920, seed: UInt64(s)) } }

    private func play(_ name: String, _ server: CourtSide, width: Double) throws {
        let (sim, frames, _, cam) = try setup(width, seed: 7)
        let s = SessionTests.scenarios.first { $0.name == name && $0.server == server }!
        let match = try MatchEngine(rules: MatchRules(), players: Player.defaults(for: .singles), nearTeam: server == .near ? .a : .b)
        let session = MatchSession(camera: cam, match: match)
        let verbose = ProcessInfo.processInfo.environment["VERBOSE"] != nil
        if verbose { session.debugLog = { print("DETAIL ev \($0)") } }
        let r = RallySimulator(serveFrom: Vec3(-0.8 * server.sign, server.sign * 11.9, 2.7), shots: s.shots, start: 0.4, fps: 60)
        let det = MotionBallDetector(width: frames.w, height: frames.h)
        det.configure(camera: cam)
        var t = 0.0, n = 0, seen = 0, visible = 0, errs: [Double] = [], cost = 0.0, cands = 0
        var result: SessionTests.Expect?
        while t < r.end + 4.2, result == nil {
            t += 1 / 60.0; n += 1
            var c: [BallCandidate] = []
            if t < r.end + 0.3 {
                frames.render(r, t)
                let t0 = DispatchTime.now().uptimeNanoseconds
                c = frames.luma.withUnsafeBufferPointer { l in frames.chroma.withUnsafeBufferPointer { ch in
                    det.process(luma: l.baseAddress!, lumaStride: frames.w, chroma: ch.baseAddress!, chromaStride: frames.w) ?? []
                } }
                cost += Double(DispatchTime.now().uptimeNanoseconds - t0) / 1e6; cands += c.count
                if let p = r.position(at: t - 0.001) {
                    let q = sim.project(p)
                    if q.x > 0, q.x < sim.width, q.y > 0, q.y < sim.height {
                        visible += 1
                        if let e = c.map({ ($0.position - q).length }).min(), e < 6 * width / 1920 { seen += 1; errs.append(e) }
                    }
                }
            }
            if n % 5 == 1 { session.updatePlayers(time: t, boxes: [r.box(.near, at: t, sim), r.box(.far, at: t, sim)]) }
            let events = session.process(time: t, candidates: c)
            if verbose, let p = r.position(at: t - 0.001) {
                let q = sim.project(p), tr = session.debugTracker
                print(String(format: "DETAIL @%.2f true(%.0f,%.0f) y%.1f z%.1f err %@ id %d n %d v %.0f near %@", t, q.x, q.y, p.y, p.z,
                             tr.current.map { $0.time == t ? String(format: "%.1f", ($0.position - q).length) : "-" } ?? "none", tr.pathID, tr.path.count, tr.velocity.length,
                             c.filter { ($0.position - q).length < 40 }.map { String(format: "%.0f/%.2f", ($0.position - q).length, $0.score) }.joined(separator: " ")))
            }
            for e in events {
                if case .decision(let d, _) = e {
                    switch d.outcome { case .fault: result = .fault; case .point(let p): result = .point(p) }
                }
            }
        }
        print(String(format: "ROW 像素 %.0f \(name) \(server): 看見球 %d/%d 誤差RMS %.2f px，候選/格 %.1f，偵測 %.2f ms/格 → %@", width, seen, visible,
                     AccuracyTests.rms(errs), Double(cands) / Double(n), cost / Double(n), "\(String(describing: result))"))
        XCTAssertEqual(result, s.expect, name)
    }

    func testPixelsAceNear() throws { try play("ace", .near, width: 1920) }
    func testPixelsRallyWideFar() throws { try play("rally wide", .far, width: 1920) }
    func testPixelsReturnLong4K() throws { try play("return long", .near, width: 3840) }
    func testPixelsServeLongFar() throws { try play("serve long", .far, width: 1920) }
}
