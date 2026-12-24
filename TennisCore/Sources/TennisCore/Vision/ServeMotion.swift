import Foundation

/// 一名球員某一刻的上半身姿勢；影像座標，y 向下。看不清楚的關節為 nil。
public struct BodyPose: Equatable, Sendable {
    public struct Arm: Equatable, Sendable {
        public var elbow: Vec2?, wrist: Vec2?
        public init(elbow: Vec2?, wrist: Vec2?) { self.elbow = elbow; self.wrist = wrist }
    }

    public var time: Double
    /// 兩肩中點。
    public var shoulder: Vec2
    /// 兩髖中點。
    public var hip: Vec2?
    public var left: Arm, right: Arm

    public init(time: Double, shoulder: Vec2, hip: Vec2?, left: Arm, right: Arm) {
        self.time = time; self.shoulder = shoulder; self.hip = hip; self.left = left; self.right = right
    }
}

/// 由動作認出的一次發球。
struct ServeMotion: Equatable, Sendable {
    /// 負數，與軌跡的識別碼區隔。
    var id: Int
    /// 手舉到最高附近的時間，約比擊球早 0.4 秒。
    var time: Double
    var x: Double
}

/// 從手腕的高低起伏認出發球：雙手原本在下 → 拋球手舉起 → 手高舉過頭 → 揮下並收在肩膀以下。
/// 只看人體在影像中的相對比例，不依賴球場校正，也不需要看到球。
/// 門檻以 0.8x 實拍四局的近端發球訂出；遠端球員在畫面中太小，姿勢不可靠，因此不用。
struct ServeMotionDetector: Sendable {
    private struct Sample {
        var time: Double
        /// 兩手腕高於肩膀多少，以軀幹長為單位。
        var wrists: [Double?]
        var x: Double
        var isBehindBaseline: Bool
        var top: Double? { wrists.compactMap { $0 }.max() }
    }

    private var samples: [Sample] = []
    /// 已檢查到哪個時間。
    private var checked = -Double.infinity
    private var last = -Double.infinity
    private var count = 0

    /// 判斷揮拍後的動作所需的時間。
    private static let follow = 0.55

    mutating func process(_ pose: BodyPose, height: Double, position: Vec2) -> ServeMotion? {
        guard pose.time > samples.last?.time ?? -.infinity, height > 0 else { return nil }
        // 側身或彎腰時軀幹看起來變短，給一個下限。
        let torso = max(pose.hip.map { ($0 - pose.shoulder).length } ?? 0.28 * height, 0.18 * height)
        let wrists = [pose.left.wrist, pose.right.wrist].map { w in w.map { (pose.shoulder.y - $0.y) / torso } }
        samples.append(Sample(time: pose.time, wrists: wrists, x: position.x, isBehindBaseline: position.y < 2.4 - Court.halfLength))
        samples.removeAll { $0.time < pose.time - 4 }
        for s in samples where s.time > checked && s.time + Self.follow <= pose.time {
            checked = s.time
            guard s.time - last >= 2, s.isBehindBaseline, isServe(at: s) else { continue }
            last = s.time
            count += 1
            return ServeMotion(id: -count, time: s.time, x: s.x)
        }
        return nil
    }

    private func isServe(at s: Sample) -> Bool {
        let t = s.time
        let before = samples.filter { $0.time >= t - 2 && $0.time < t - 0.25 }.compactMap(\.top)
        guard before.count >= 4, before.max()! >= 0.1, before.min()! <= -0.1 else { return false }
        // 揮拍後雙手都應落下；仍高舉著的多半是示意、擦汗或整理帽子。
        let after = samples.filter { $0.time > t + 0.3 && $0.time < t + Self.follow }.compactMap(\.top).sorted()
        if !after.isEmpty, after[after.count / 2] > 0 { return false }
        let swing = samples.filter { $0.time > t && $0.time <= t + 0.45 }
        return s.wrists.indices.contains { i in
            guard let h = s.wrists[i], h >= 0.62, let low = swing.compactMap({ $0.wrists[i] }).min() else { return false }
            return low < -0.2
        }
    }
}
