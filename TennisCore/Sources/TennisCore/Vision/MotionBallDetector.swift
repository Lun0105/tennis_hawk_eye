import Foundation

public struct BallCandidate: Equatable, Sendable {
    public var position: Vec2
    public var area: Int
    /// 0…1，越像網球（黃綠色、亮於背景）越高。
    public var score: Double
    public init(position: Vec2, area: Int, score: Double) {
        self.position = position; self.area = area; self.score = score
    }
}

/// 固定機位的小型移動物偵測：背景相減 → 連通區塊 → 依大小、長寬比、顏色篩選。
/// 直接處理相機輸出的 YCbCr 420 影格，不需要任何訓練模型。
public final class MotionBallDetector {
    public let width: Int, height: Int
    private var background: [UInt8]
    private var mask: [UInt8]
    private var primed = false
    private var rowRange: Range<Int>
    private var colRange: Range<Int>
    private var minDiameter: Double, maxDiameter: Double

    private struct Run { var x0: Int32, x1: Int32, y: Int32, parent: Int32 }
    private struct Blob { var x0: Int32, x1: Int32, y0: Int32, y1: Int32, area: Int32 }
    private var runs: [Run] = []

    public init(width: Int, height: Int) {
        self.width = width; self.height = height
        background = Array(repeating: 0, count: width * height)
        mask = Array(repeating: 0, count: width * height)
        rowRange = 0..<height; colRange = 0..<width
        let s = Double(width) / 1920
        minDiameter = 2 * s; maxDiameter = 40 * s
    }

    /// 依相機模型限制搜尋範圍與球的合理大小。
    public func configure(camera: CameraModel) {
        var x0 = Double(width), x1 = 0.0, y0 = Double(height), y1 = 0.0
        for y in stride(from: -Court.halfLength - 5, through: Court.halfLength + 5, by: 1) {
            for x in [-Court.doublesHalfWidth - 3, Court.doublesHalfWidth + 3] {
                for z in [0.0, 6.0] {
                    guard let p = camera.project(Vec3(x, y, z)) else { continue }
                    x0 = min(x0, p.x); x1 = max(x1, p.x); y0 = min(y0, p.y); y1 = max(y1, p.y)
                }
            }
        }
        func clamp(_ v: Double, _ hi: Int) -> Int { Int(min(max(v, 0), Double(hi))) }
        let rows = clamp(y0, height)..<max(clamp(y1, height), clamp(y0, height))
        let cols = clamp(x0, width)..<max(clamp(x1, width), clamp(x0, width))
        if rows.count > 16, cols.count > 16 { rowRange = rows; colRange = cols }
        minDiameter = max(1.5, 0.6 * camera.ballDiameter(at: Vec3(0, Court.halfLength + 2, 0)))
        // 近端最大只到相機前 3 公尺，更近的球速度太快也無法追蹤。
        maxDiameter = max(12, camera.focal * 2 * Court.ballRadius / 3)
    }

    public func reset() { primed = false }

    /// - chroma: 半解析度交錯的 Cb、Cr（iOS 的 420v/420f 第二平面）。
    public func process(luma: UnsafePointer<UInt8>, lumaStride: Int,
                        chroma: UnsafePointer<UInt8>, chromaStride: Int) -> [BallCandidate] {
        guard primed else {
            background.withUnsafeMutableBufferPointer { bg in
                for y in 0..<height { (bg.baseAddress! + y * width).update(from: luma + y * lumaStride, count: width) }
            }
            primed = true
            return []
        }
        let threshold = subtractBackground(luma, lumaStride)
        let blobs = connectedBlobs()
        // 大量區塊代表手機被碰動或曝光突變：重建背景，這一格不輸出。
        if blobs.count > 4000 { primed = false; return [] }
        return blobs.compactMap { candidate($0, luma, lumaStride, chroma, chromaStride, threshold) }
    }

    /// 更新 sigma-delta 背景並產生遮罩；迴圈寫成可自動向量化的形式。
    private func subtractBackground(_ luma: UnsafePointer<UInt8>, _ stride: Int) -> UInt8 {
        var sum = 0, count = 0
        let cols = colRange, w = width
        return background.withUnsafeMutableBufferPointer { bg in
            mask.withUnsafeMutableBufferPointer { m in
                for y in Swift.stride(from: rowRange.lowerBound, to: rowRange.upperBound, by: 16) {
                    for x in Swift.stride(from: cols.lowerBound, to: cols.upperBound, by: 16) {
                        sum += min(abs(Int(luma[y * stride + x]) - Int(bg[y * w + x])), 20)
                        count += 1
                    }
                }
                let noise = Double(sum) / Double(max(count, 1))
                let threshold = UInt8(min(max(10 + 3 * noise, 14), 40))
                let n = cols.count
                nonisolated(unsafe) let bgBase = bg.baseAddress!, maskBase = m.baseAddress!, source = luma
                let rows = rowRange, strips = 4
                // 4K 60fps 每格有 830 萬像素，分成 4 條並行處理；各條寫入的列互不重疊。
                DispatchQueue.concurrentPerform(iterations: strips) { k in
                    for y in (rows.lowerBound + rows.count * k / strips)..<(rows.lowerBound + rows.count * (k + 1) / strips) {
                        let src = source + y * stride + cols.lowerBound
                        let b = bgBase + y * w + cols.lowerBound
                        let o = maskBase + y * w + cols.lowerBound
                        for i in 0..<n {
                            let s = src[i], g = b[i]
                            let hi = max(s, g), lo = min(s, g)
                            // 飽和相減後非零即為超過門檻；此形式可對應到 SIMD 位元組指令。
                            o[i] = min(max(hi &- lo, threshold) &- threshold, 1)
                            b[i] = g &+ min(max(s, g) &- g, 1) &- min(g &- min(s, g), 1)
                        }
                    }
                }
                return threshold
            }
        }
    }

    private func find(_ i: Int32) -> Int32 {
        var r = i
        while runs[Int(r)].parent != r {
            runs[Int(r)].parent = runs[Int(runs[Int(r)].parent)].parent
            r = runs[Int(r)].parent
        }
        return r
    }

    /// 以列行程（run-length）＋併查集做 8 連通標記，允許列內 1 像素斷裂。
    private func connectedBlobs() -> [Blob] {
        runs.removeAll(keepingCapacity: true)
        var previous = 0..<0
        let w = width
        mask.withUnsafeBufferPointer { m in
            for y in rowRange {
                let row = m.baseAddress! + y * w
                let start = runs.count
                var x = colRange.lowerBound
                let end = colRange.upperBound
                while x < end {
                    if row[x] == 0 {
                        // 一次跳過 8 個空像素。
                        if x + 8 <= end, UnsafeRawPointer(row + x).loadUnaligned(as: UInt64.self) == 0 { x += 8 } else { x += 1 }
                        continue
                    }
                    let x0 = x
                    while x < end, row[x] != 0 || (x + 1 < end && row[x + 1] != 0) { x += 1 }
                    runs.append(Run(x0: Int32(x0), x1: Int32(x - 1), y: Int32(y), parent: Int32(runs.count)))
                }
                var p = previous.lowerBound
                for c in start..<runs.count {
                    while p < previous.upperBound, runs[p].x1 + 1 < runs[c].x0 { p += 1 }
                    var q = p
                    while q < previous.upperBound, runs[q].x0 <= runs[c].x1 + 1 {
                        let a = find(Int32(q)), b = find(Int32(c))
                        if a != b { runs[Int(max(a, b))].parent = min(a, b) }
                        q += 1
                    }
                }
                previous = start..<runs.count
            }
        }
        var slot = [Int32](repeating: -1, count: runs.count)
        var blobs: [Blob] = []
        for i in runs.indices {
            let r = Int(find(Int32(i))), run = runs[i]
            if slot[r] < 0 {
                slot[r] = Int32(blobs.count)
                blobs.append(Blob(x0: run.x0, x1: run.x1, y0: run.y, y1: run.y, area: 0))
            }
            let k = Int(slot[r])
            blobs[k].x0 = min(blobs[k].x0, run.x0); blobs[k].x1 = max(blobs[k].x1, run.x1)
            blobs[k].y1 = max(blobs[k].y1, run.y)
            blobs[k].area += run.x1 - run.x0 + 1
        }
        return blobs
    }

    private func candidate(_ b: Blob, _ luma: UnsafePointer<UInt8>, _ ls: Int,
                           _ chroma: UnsafePointer<UInt8>, _ cs: Int, _ threshold: UInt8) -> BallCandidate? {
        let w = Double(b.x1 - b.x0 + 1), h = Double(b.y1 - b.y0 + 1)
        let short = min(w, h), long = max(w, h), area = Double(b.area)
        guard short >= minDiameter * 0.7, short <= maxDiameter,
              long <= max(maxDiameter, short * 5),
              area >= max(3, 0.5 * minDiameter * minDiameter),
              area >= 0.35 * short * long * (long > 2.5 * short ? 0.6 : 1)
        else { return nil }

        var sw = 0.0, sx = 0.0, sy = 0.0, brighter = 0.0, yellow = 0.0
        for y in Int(b.y0)...Int(b.y1) {
            for x in Int(b.x0)...Int(b.x1) {
                let d = Double(luma[y * ls + x]) - Double(background[y * width + x])
                guard abs(d) > Double(threshold) / 2 else { continue }
                let weight = abs(d)
                sw += weight; sx += weight * Double(x); sy += weight * Double(y)
                if d > 0 { brighter += weight }
                yellow += weight * (128 - Double(chroma[(y / 2) * cs + (x / 2) * 2]))
            }
        }
        guard sw > 0 else { return nil }
        let y = min(max(yellow / sw / 30, 0), 1)
        return BallCandidate(position: Vec2(sx / sw + 0.5, sy / sw + 0.5), area: Int(b.area),
                             score: 0.1 + 0.3 * brighter / sw + 0.6 * y)
    }
}
