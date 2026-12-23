import Foundation

public struct ImageRect: Equatable, Sendable {
    public var minX: Double, minY: Double, maxX: Double, maxY: Double
    public init(minX: Double, minY: Double, maxX: Double, maxY: Double) {
        self.minX = minX; self.minY = minY; self.maxX = maxX; self.maxY = maxY
    }
    public var width: Double { maxX - minX }
    public var height: Double { maxY - minY }
    public var foot: Vec2 { Vec2((minX + maxX) / 2, maxY) }

    /// 點到矩形的距離，矩形內為 0。
    public func distance(to p: Vec2) -> Double {
        Vec2(max(minX - p.x, 0, p.x - maxX), max(minY - p.y, 0, p.y - maxY)).length
    }

    func iou(_ o: ImageRect) -> Double {
        let w = min(maxX, o.maxX) - max(minX, o.minX), h = min(maxY, o.maxY) - max(minY, o.minY)
        guard w > 0, h > 0 else { return 0 }
        return w * h / (width * height + o.width * o.height - w * h)
    }

    func blended(_ o: ImageRect, _ k: Double) -> ImageRect {
        ImageRect(minX: minX + (o.minX - minX) * k, minY: minY + (o.minY - minY) * k,
                  maxX: maxX + (o.maxX - maxX) * k, maxY: maxY + (o.maxY - maxY) * k)
    }
}

public struct TrackedPlayer: Equatable, Identifiable, Sendable {
    public var id: Int
    public var side: CourtSide
    public var box: ImageRect
    public var courtPosition: Vec2
    public var lastSeen: Double
}

/// 把人形偵測框對應到球場上的球員：每個半場最多 1（單打）或 2（雙打）人，
/// 以腳的位置排除場外觀眾與隔壁場的人。
public struct PlayerTracker: Sendable {
    private let perSide: Int
    public private(set) var players: [TrackedPlayer] = []
    private var nextID = 0

    public init(format: MatchFormat) { perSide = format == .singles ? 1 : 2 }

    public mutating func process(time: Double, boxes: [ImageRect], camera: CameraModel) {
        var detections: [(box: ImageRect, pos: Vec2)] = []
        for b in boxes {
            guard let p = camera.groundPoint(b.foot),
                  abs(p.x) < Court.doublesHalfWidth + 4, abs(p.y) < Court.halfLength + 6 else { continue }
            // 依深度估算身高，濾掉過小或過大的誤判。
            let h = b.height * camera.depth(Vec3(p.x, p.y, 0.9)) / camera.focal
            guard h > 0.9, h < 3.0 else { continue }
            if detections.contains(where: { $0.box.iou(b) > 0.5 }) { continue }
            detections.append((b, p))
        }
        for side in [CourtSide.near, .far] { update(side, detections.filter { CourtSide(y: $0.pos.y) == side }, time) }
        players.removeAll { time - $0.lastSeen > 1.5 }
    }

    private mutating func update(_ side: CourtSide, _ found: [(box: ImageRect, pos: Vec2)], _ time: Double) {
        var pairs: [(Double, Int, Int)] = []
        for (i, p) in players.enumerated() where p.side == side {
            for (j, d) in found.enumerated() {
                let dist = (d.pos - p.courtPosition).length
                // 人最快約 8 m/s，另加上腳點量測誤差；遠端深度誤差較大。
                if dist < 2.0 + 8 * (time - p.lastSeen) { pairs.append((dist, i, j)) }
            }
        }
        var usedP = Set<Int>(), usedD = Set<Int>()
        for (_, i, j) in pairs.sorted(by: { $0.0 < $1.0 }) where !usedP.contains(i) && !usedD.contains(j) {
            usedP.insert(i); usedD.insert(j)
            players[i].box = players[i].box.blended(found[j].box, 0.6)
            players[i].courtPosition = found[j].pos
            players[i].lastSeen = time
        }
        let free = found.indices.filter { !usedD.contains($0) && canStart(found[$0].pos) }.sorted { cost(found[$0].pos) < cost(found[$1].pos) }
        for j in free {
            let current = players.filter { $0.side == side }
            if current.count >= perSide {
                // 名額已滿：原球員消失一陣子，或其實是場邊的人（位置遠不如新框合理）才取代。
                let mine = players.indices.filter { players[$0].side == side }
                let gone = mine.filter { time - players[$0].lastSeen > 0.6 }.min { players[$0].lastSeen < players[$1].lastSeen }
                let bystander = mine.max { cost(players[$0].courtPosition) < cost(players[$1].courtPosition) }
                    .flatMap { cost(players[$0].courtPosition) > cost(found[j].pos) + 2 ? $0 : nil }
                guard let k = gone ?? bystander else { break }
                players.remove(at: k)
            }
            players.append(TrackedPlayer(id: nextID, side: side, box: found[j].box, courtPosition: found[j].pos, lastSeen: time))
            nextID += 1
        }
    }

    /// 球僮、線審與主審站在網柱旁或後牆前；球員可以跑到那裡，但不會從那裡開始出現。
    private func canStart(_ p: Vec2) -> Bool {
        abs(p.x) < Court.doublesHalfWidth + (abs(p.y) > 6 ? 3 : 0.8) && abs(p.y) < Court.halfLength + 3.5
    }

    /// 越靠近邊線外越可能是旁人。
    private func cost(_ p: Vec2) -> Double {
        max(abs(p.x) - Court.doublesHalfWidth, 0) * 2 + max(abs(p.y) - Court.halfLength - 2, 0) + abs(p.x) * 0.1
    }

    public func nearest(toImage p: Vec2, side: CourtSide? = nil) -> TrackedPlayer? {
        players.filter { side == nil || $0.side == side }
            .min { $0.box.distance(to: p) / $0.box.height < $1.box.distance(to: p) / $1.box.height }
    }
}

/// 人形偵測的搜尋區塊。偵測模型的輸入接近正方形，把整張寬畫面或扁長的遠端半場直接送進去，
/// 人會被壓扁而漏掉；切成互相重疊的正方形後命中率高得多。
public enum PlayerSearch {
    public static func tiles(camera: CameraModel, far: Bool) -> [ImageRect] {
        guard far else {
            return row(from: 0, to: camera.width, top: 0, size: min(camera.height, camera.width), overlap: 0.5)
        }
        let x = Court.doublesHalfWidth + 3, y = Court.halfLength + 5
        let corners = [-x, x].flatMap { x in
            [camera.project(Vec3(x, 0, 0)), camera.project(Vec3(x, y, 2.6)), camera.project(Vec3(x, y, 0))]
        }.compactMap { $0 }
        guard corners.count == 6 else { return [] }
        let x0 = max(corners.map(\.x).min()!, 0), x1 = min(corners.map(\.x).max()!, camera.width)
        let y0 = corners.map(\.y).min()!, y1 = corners.map(\.y).max()!
        // 區塊高度約為遠端半場的 2.7 倍，人的上下都留有背景。
        let size = min(max(2.7 * (y1 - y0), 0.25 * camera.width), camera.height, camera.width)
        guard x1 - x0 > 0.05 * camera.width else { return [] }
        let top = min(max((y0 + y1) / 2 - size / 2, 0), camera.height - size)
        return row(from: x0, to: x1, top: top, size: size, overlap: 0.27)
    }

    private static func row(from x0: Double, to x1: Double, top: Double, size: Double, overlap: Double) -> [ImageRect] {
        let span = max(x1 - x0 - size, 0)
        let n = Int((span / (size * (1 - overlap))).rounded(.up))
        return (0...n).map { i in
            let x = n == 0 ? (x0 + x1 - size) / 2 : x0 + span * Double(i) / Double(n)
            let left = max(x, 0)
            return ImageRect(minX: left, minY: top, maxX: left + size, maxY: top + size)
        }
    }
}
