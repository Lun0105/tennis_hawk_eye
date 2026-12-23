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

    /// 以 1920 寬為基準的像素尺度。低解析度時線條邊緣的模糊仍有約 1 像素，容許誤差不能跟著等比例縮小。
    private var scale: Double { max(Double(width) / 1920, 0.6) }

    /// 影像直線 n·p = d。
    private struct ImageLine {
        var n: Vec2, d: Double
        /// 這條球場線在畫面中可見範圍的兩端（世界座標、線中心）。
        var from = Vec2(0, 0), to = Vec2(0, 0)
    }

    /// 找不到足夠的線、或結果與手動對點差距過大時回傳 nil，沿用手動結果。
    ///
    /// 網帶離遠端底線只有幾像素而且更亮，單看一條線很容易抓錯；因此每條線保留數個候選，
    /// 選出能讓所有線同時吻合的組合。
    public func refine(_ initial: CameraModel, knownFocal: Double?) -> Result? {
        let s = scale
        // 手動對點以很低的權重保留，避免少數幾條線不足以固定的方向任意滑動。
        let anchors = CourtLandmark.required.compactMap { m in
            initial.project(Vec3(m.position.x, m.position.y, 0)).map {
                CameraModel.Correspondence(world: m.position, image: $0, weight: 0.03)
            }
        }
        var camera = initial
        var found: [ImageLine?] = []
        for radius in [16.0, 12.0, 7.0] {
            let candidates = Court.lines.map { l in
                // 近端底線不在手動對點之內，是外插出來的，對點誤差在此會放大數倍。
                fit(l, camera, radius * s * (l.from.y == l.to.y && l.from.y == -Court.halfLength ? 2.5 : 1))
            }
            guard let next = consistent(candidates, camera, anchors, knownFocal) else { return nil }
            camera = next.camera
            found = next.found
        }
        let matched = found.compactMap { $0 }.count
        guard matched >= 6, camera.calibrationError < s else { return nil }
        // 防止貼到錯的線：任何角落都不該被移動太多。
        for m in CourtLandmark.required {
            let w = Vec3(m.position.x, m.position.y, 0)
            guard let a = initial.project(w), let b = camera.project(w), (a - b).length < 30 * s else { return nil }
        }
        return Result(camera: camera, matchedLines: matched)
    }

    /// 橫線的候選逐一組合（前後位置由它們決定），縱線則取最接近目前估計的；反覆指派直到穩定。
    private func consistent(_ candidates: [[ImageLine]], _ start: CameraModel, _ anchors: [CameraModel.Correspondence],
                            _ knownFocal: Double?) -> (camera: CameraModel, found: [ImageLine?])? {
        let limit = 1.2 * scale
        func distance(_ l: ImageLine, _ c: CameraModel) -> Double {
            [l.from, l.to].map { w in c.project(Vec3(w.x, w.y, 0)).map { abs(l.n.dot($0) - l.d) } ?? .infinity }.max()!
        }
        func nearest(_ i: Int, _ c: CameraModel) -> ImageLine? { candidates[i].min { distance($0, c) < distance($1, c) } }

        let across = Court.lines.indices.filter { Court.lines[$0].from.y == Court.lines[$0].to.y }
        var seeds: [[ImageLine?]] = [Court.lines.indices.map { across.contains($0) ? nil : nearest($0, start) }]
        for i in across where !candidates[i].isEmpty {
            seeds = seeds.flatMap { s in (candidates[i] as [ImageLine?] + [nil]).map { c in var t = s; t[i] = c; return t } }
        }
        var best: (camera: CameraModel, found: [ImageLine?])?, bestCost = Double.infinity
        for seed in seeds {
            var found = seed
            guard var c = solve(found, from: start, anchors, knownFocal) else { continue }
            for _ in 0..<2 {
                found = candidates.indices.map { i in nearest(i, c).flatMap { distance($0, c) < limit ? $0 : nil } }
                guard let next = solve(found, from: c, anchors, knownFocal) else { break }
                c = next
            }
            let cost = candidates.indices.reduce(0.0) { sum, i in
                let d = min((nearest(i, c).map { distance($0, c) } ?? limit) / limit, 1)
                // 近端的線又寬又清楚，沒對上多半代表整體貼錯；遠端橫線細到不足 1 像素，看不到很正常。
                return sum + d * d * (Court.lines[i].to.y > 0 && across.contains(i) ? 1 : 3)
            }
            if cost < bestCost { bestCost = cost; best = (c, found) }
        }
        return best
    }

    /// 直接以「球場線要落在影像直線上」求解。若改用兩線交點，夾角小的交點會把 1 像素的誤差放大數倍。
    /// 至少需要兩條橫線與兩條縱線。
    private func solve(_ found: [ImageLine?], from camera: CameraModel,
                       _ anchors: [CameraModel.Correspondence], _ knownFocal: Double?) -> CameraModel? {
        var constraints: [CameraModel.Correspondence] = []
        var across = 0, along = 0
        for (i, l) in Court.lines.enumerated() {
            guard let f = found[i] else { continue }
            if l.from.y == l.to.y { across += 1 } else { along += 1 }
            for w in [f.from, f.to] { constraints.append(.init(world: w, image: f.n * f.d, normal: f.n)) }
        }
        guard across >= 2, along >= 2 else { return nil }
        return try? camera.refitted(to: constraints + anchors, knownFocal: knownFocal, pointSigma: 0.3 * scale)
    }

    private func sample(_ p: Vec2) -> Double? {
        let x = p.x - 0.5, y = p.y - 0.5
        let xi = Int(x.rounded(.down)), yi = Int(y.rounded(.down))
        guard xi >= 0, yi >= 0, xi + 1 < width, yi + 1 < height else { return nil }
        let fx = x - Double(xi), fy = y - Double(yi)
        let r = luma + yi * stride + xi, q = r + stride
        return (Double(r[0]) * (1 - fx) + Double(r[1]) * fx) * (1 - fy) + (Double(q[0]) * (1 - fx) + Double(q[1]) * fx) * fy
    }

    private func fit(_ line: Court.Line, _ camera: CameraModel, _ radius: Double) -> [ImageLine] {
        let length = (line.to - line.from).length, half = line.inward * (Court.lineWidth / 2)
        let direction = (line.to - line.from) * (1 / length)
        var points: [Vec2] = []
        var visible = 0, first: Vec2?, last = line.to
        for k in 0..<120 {
            let c = line.from + direction * (length * (Double(k) + 0.5) / 120) + half
            let ahead = c + direction * 0.05
            guard let p = camera.project(Vec3(c.x, c.y, 0)), let q = camera.project(Vec3(ahead.x, ahead.y, 0)),
                  p.x > 4, p.y > 4, p.x < Double(width) - 4, p.y < Double(height) - 4, (q - p).length > 1e-6 else { continue }
            visible += 1
            if first == nil { first = c }
            last = c
            let t = (q - p) * (1 / (q - p).length), n = Vec2(-t.y, t.x)
            // 白線在法線方向的影像寬度。
            let across = Vec2(-direction.y, direction.x) * (Court.lineWidth / 2)
            guard let e = camera.project(Vec3(c.x + across.x, c.y + across.y, 0)) else { continue }
            let w = max(2 * abs((e - p).dot(n)), 1.2)
            for o in ridges(p, n, w, radius) { points.append(p + n * o) }
        }
        guard let first, visible >= 10 else { return [] }
        var out: [ImageLine] = []
        while out.count < 3, points.count >= 10, let r = robustLine(points, tolerance: 1.5 * scale, atLeast: max(8, visible * 2 / 5)) {
            var l = r.line
            l.from = first; l.to = last
            out.append(l)
            points = r.rest
        }
        return out
    }

    /// 沿法線尋找「中間亮、兩側暗」的脊線，回傳最明顯的幾個次像素偏移。
    private func ridges(_ p: Vec2, _ n: Vec2, _ w: Double, _ radius: Double) -> [Double] {
        let step = 0.5, pad = 1.5 * w + 2
        let count = Int((radius + pad) / step)
        var profile: [Double] = []
        for k in -count...count {
            // 畫面外以全白代替，線不會被認在那裡，畫面內的部分仍可搜尋。
            profile.append(sample(p + n * (Double(k) * step)) ?? 255)
        }
        let halfWidth = max(Int(w / 2 / step), 0), gap = Int((w + 1.5) / step)
        var response = [Double](repeating: 0, count: profile.count)
        for c in gap..<(profile.count - gap) where abs(Double(c - count) * step) <= radius && profile[c] < 255 {
            var m = 0.0
            for i in (c - halfWidth)...(c + halfWidth) { m += profile[i] }
            response[c] = m / Double(2 * halfWidth + 1) - max(profile[c - gap], profile[c + gap])
        }
        var out: [Double] = []
        while out.count < 3 {
            guard let at = response.indices.max(by: { response[$0] < response[$1] }), response[at] > 12 else { break }
            let base = max(profile[at - gap], profile[at + gap])
            var sw = 0.0, sx = 0.0
            for i in (at - gap)...(at + gap) {
                let v = max(profile[i] - base, 0)
                sw += v; sx += v * Double(i - count) * step
            }
            if sw > 0 { out.append(sx / sw) }
            for i in max(0, at - gap)...min(response.count - 1, at + gap) { response[i] = 0 }
        }
        return out
    }

    /// 決定性的 RANSAC 後以總體最小平方擬合；rest 為不屬於這條線的點。
    private func robustLine(_ input: [Vec2], tolerance: Double, atLeast: Int) -> (line: ImageLine, rest: [Vec2])? {
        var best = 0, model = (n: Vec2(0, 0), d: 0.0)
        // 固定間隔取點對，避免結果隨機變動。
        let n = input.count
        for gap in [n / 2, n / 3, 2 * n / 3] {
            for i in Swift.stride(from: 0, to: n - gap, by: max(1, n / 60)) where gap > 0 {
                for j in [i + gap, i + gap + 1] where j < n {
                    let d = input[j] - input[i]
                    guard d.length > 1 else { continue }
                    let nn = Vec2(-d.y, d.x) * (1 / d.length), c = nn.dot(input[i])
                    let count = input.reduce(0) { $0 + (abs(nn.dot($1) - c) < tolerance ? 1 : 0) }
                    if count > best { best = count; model = (nn, c) }
                }
            }
        }
        guard best >= atLeast else { return nil }
        let inliers = input.filter { abs(model.n.dot($0) - model.d) < tolerance }
        let m = inliers.reduce(Vec2(0, 0), +) * (1 / Double(inliers.count))
        var sxx = 0.0, sxy = 0.0, syy = 0.0
        for p in inliers { let d = p - m; sxx += d.x * d.x; sxy += d.x * d.y; syy += d.y * d.y }
        let a = 0.5 * atan2(2 * sxy, sxx - syy)
        let normal = Vec2(-sin(a), cos(a))
        return (ImageLine(n: normal, d: normal.dot(m)), input.filter { abs(model.n.dot($0) - model.d) >= tolerance })
    }
}
