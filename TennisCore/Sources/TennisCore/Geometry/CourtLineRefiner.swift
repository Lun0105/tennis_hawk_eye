import Foundation

/// 使用者粗略對點後，在影像中尋找實際白線並重新求解相機，把誤差從數像素降到次像素。
public struct CourtLineRefiner {
    public let luma: UnsafePointer<UInt8>
    public let stride: Int, width: Int, height: Int

    public init(luma: UnsafePointer<UInt8>, stride: Int, width: Int, height: Int) {
        self.luma = luma; self.stride = stride; self.width = width; self.height = height
    }

    public struct Result {
        public var camera: CameraModel
        /// 成功貼合的球場線數量（全部為 9 條）。
        public var matchedLines: Int
    }

    /// 影像直線 n·p = d。
    private struct ImageLine { var n: Vec2, d: Double }

    /// 找不到足夠的線、或結果與手動對點差距過大時回傳 nil，沿用手動結果。
    public func refine(_ initial: CameraModel, knownFocal: Double?) -> Result? {
        let s = Double(width) / 1920
        var camera = initial
        var matched = 0
        for radius in [16.0, 9.0, 5.0] {
            var found = Court.lines.map { fit($0, camera, radius * s) }
            guard var next = solve(found, knownFocal) else { return nil }
            // 網帶、廣告或隔壁場的線可能被誤抓：逐條試著剔除，直到其餘的線彼此一致。
            while next.calibrationError > 1.0 * s {
                let trials = found.indices.filter { found[$0] != nil }.compactMap { i -> (Int, CameraModel)? in
                    var f = found
                    f[i] = nil
                    return solve(f, knownFocal).map { (i, $0) }
                }
                guard let best = trials.min(by: { $0.1.calibrationError < $1.1.calibrationError }),
                      best.1.calibrationError < 0.8 * next.calibrationError else { break }
                found[best.0] = nil
                next = best.1
            }
            guard next.calibrationError < 2 * s else { return nil }
            matched = found.compactMap { $0 }.count
            camera = next
        }
        // 防止貼到錯的線：任何角落都不該被移動太多。
        for m in CourtLandmark.required {
            let w = Vec3(m.position.x, m.position.y, 0)
            guard let a = initial.project(w), let b = camera.project(w), (a - b).length < 30 * s else { return nil }
        }
        return Result(camera: camera, matchedLines: matched)
    }

    /// 由各線的交點求相機；至少需要兩條橫線與兩條縱線。
    private func solve(_ found: [ImageLine?], _ knownFocal: Double?) -> CameraModel? {
        let s = Double(width) / 1920
        var points: [CameraModel.Correspondence] = []
        for (i, a) in Court.lines.enumerated() where a.from.y == a.to.y {
            for (j, b) in Court.lines.enumerated() where b.from.x == b.to.x {
                guard let la = found[i], let lb = found[j],
                      abs(b.from.x) <= abs(a.from.x) + 0.01, abs(a.from.y) <= abs(b.from.y) + 0.01 else { continue }
                let det = la.n.x * lb.n.y - la.n.y * lb.n.x
                guard abs(det) > 0.05 else { continue }
                let p = Vec2((la.d * lb.n.y - la.n.y * lb.d) / det, (la.n.x * lb.d - la.d * lb.n.x) / det)
                // 畫面外的交點由線段外插而得，只接受稍微超出者。
                guard p.x > -0.15 * Double(width), p.x < 1.15 * Double(width),
                      p.y > 0, p.y < 1.15 * Double(height) else { continue }
                let w = Court.lineWidth / 2
                points.append(.init(world: Vec2(b.from.x + b.inward.x * w, a.from.y + a.inward.y * w), image: p))
            }
        }
        let ys = Set(points.map { ($0.world.y * 10).rounded() }), xs = Set(points.map { ($0.world.x * 10).rounded() })
        guard points.count >= 6, ys.count >= 2, xs.count >= 2 else { return nil }
        return try? CameraModel(points: points, width: Double(width), height: Double(height),
                                knownFocal: knownFocal, pointSigma: 0.3 * s)
    }

    private func sample(_ p: Vec2) -> Double? {
        let x = p.x - 0.5, y = p.y - 0.5
        let xi = Int(x.rounded(.down)), yi = Int(y.rounded(.down))
        guard xi >= 0, yi >= 0, xi + 1 < width, yi + 1 < height else { return nil }
        let fx = x - Double(xi), fy = y - Double(yi)
        let r = luma + yi * stride + xi, q = r + stride
        return (Double(r[0]) * (1 - fx) + Double(r[1]) * fx) * (1 - fy) + (Double(q[0]) * (1 - fx) + Double(q[1]) * fx) * fy
    }

    private func fit(_ line: Court.Line, _ camera: CameraModel, _ radius: Double) -> ImageLine? {
        let length = (line.to - line.from).length, half = line.inward * (Court.lineWidth / 2)
        let direction = (line.to - line.from) * (1 / length)
        var points: [Vec2] = []
        var visible = 0
        for k in 0..<120 {
            let c = line.from + direction * (length * (Double(k) + 0.5) / 120) + half
            let ahead = c + direction * 0.05
            guard let p = camera.project(Vec3(c.x, c.y, 0)), let q = camera.project(Vec3(ahead.x, ahead.y, 0)),
                  p.x > 4, p.y > 4, p.x < Double(width) - 4, p.y < Double(height) - 4, (q - p).length > 1e-6 else { continue }
            visible += 1
            let t = (q - p) * (1 / (q - p).length), n = Vec2(-t.y, t.x)
            // 白線在法線方向的影像寬度。
            let across = Vec2(-direction.y, direction.x) * (Court.lineWidth / 2)
            guard let e = camera.project(Vec3(c.x + across.x, c.y + across.y, 0)) else { continue }
            let w = max(2 * abs((e - p).dot(n)), 1.2)
            if let o = ridge(p, n, w, radius) { points.append(p + n * o) }
        }
        guard points.count >= 10, points.count * 5 >= visible * 2 else { return nil }
        return robustLine(points, tolerance: 1.5 * Double(width) / 1920)
    }

    /// 沿法線尋找「中間亮、兩側暗」的脊線，回傳次像素偏移。
    private func ridge(_ p: Vec2, _ n: Vec2, _ w: Double, _ radius: Double) -> Double? {
        let step = 0.5, pad = 1.5 * w + 2
        let count = Int((radius + pad) / step)
        var profile: [Double] = []
        for k in -count...count {
            guard let v = sample(p + n * (Double(k) * step)) else { return nil }
            profile.append(v)
        }
        let halfWidth = max(Int(w / 2 / step), 0), gap = Int((w + 1.5) / step)
        var best = 0.0, at = -1
        for c in (gap)..<(profile.count - gap) where abs(Double(c - count) * step) <= radius {
            var m = 0.0
            for i in (c - halfWidth)...(c + halfWidth) { m += profile[i] }
            let r = m / Double(2 * halfWidth + 1) - max(profile[c - gap], profile[c + gap])
            if r > best { best = r; at = c }
        }
        guard best > 12 else { return nil }
        let base = max(profile[at - gap], profile[at + gap])
        var sw = 0.0, sx = 0.0
        for i in (at - gap)...(at + gap) {
            let v = max(profile[i] - base, 0)
            sw += v; sx += v * Double(i - count) * step
        }
        return sw > 0 ? sx / sw : nil
    }

    /// 迭代剔除離群點的總體最小平方直線。
    private func robustLine(_ input: [Vec2], tolerance: Double) -> ImageLine? {
        var best: [Vec2] = []
        // 決定性的 RANSAC：固定間隔取點對，避免結果隨機變動。
        let n = input.count
        for gap in [n / 2, n / 3, 2 * n / 3] where gap > 0 {
            for i in Swift.stride(from: 0, to: n - gap, by: max(1, n / 25)) {
                let d = input[i + gap] - input[i]
                guard d.length > 1 else { continue }
                let nn = Vec2(-d.y, d.x) * (1 / d.length), c = nn.dot(input[i])
                let inliers = input.filter { abs(nn.dot($0) - c) < tolerance }
                if inliers.count > best.count { best = inliers }
            }
        }
        guard best.count >= 8, best.count * 2 >= n else { return nil }
        let m = best.reduce(Vec2(0, 0), +) * (1 / Double(best.count))
        var sxx = 0.0, sxy = 0.0, syy = 0.0
        for p in best { let d = p - m; sxx += d.x * d.x; sxy += d.x * d.y; syy += d.y * d.y }
        let a = 0.5 * atan2(2 * sxy, sxx - syy)
        let normal = Vec2(-sin(a), cos(a))
        return ImageLine(n: normal, d: normal.dot(m))
    }
}
