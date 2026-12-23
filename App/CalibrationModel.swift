import SwiftUI
import TennisCore

/// 對齊球場參考點。使用相機時，`still` 會持續換成最新的一格。
@MainActor @Observable
final class CalibrationModel {
    private(set) var still: StillFrame
    let format: MatchFormat
    /// 影像座標（像素）。
    private(set) var points: [CourtLandmark: Vec2]
    private(set) var camera: CameraModel?
    /// 已成功自動貼齊白線。
    private(set) var isSnapped = false
    private(set) var message = "把四個圓點拖到球場上對應的線角，再按「自動貼線」。"

    init(still: StillFrame, format: MatchFormat, points saved: [CourtLandmark: Vec2]?) {
        self.still = still
        self.format = format
        let w = Double(still.width), h = Double(still.height)
        points = saved ?? [
            .farBaselineLeft: Vec2(0.38 * w, 0.44 * h), .farBaselineRight: Vec2(0.62 * w, 0.44 * h),
            .nearServiceLeft: Vec2(0.28 * w, 0.62 * h), .nearServiceRight: Vec2(0.72 * w, 0.62 * h),
        ]
        solve()
    }

    var landmarks: [CourtLandmark] { CourtLandmark.allCases.filter { points[$0] != nil } }
    var optionalLandmarks: [CourtLandmark] { CourtLandmark.allCases.filter { points[$0] == nil } }

    func move(_ m: CourtLandmark, to p: Vec2) {
        points[m] = Vec2(min(max(p.x, 0), Double(still.width)), min(max(p.y, 0), Double(still.height)))
        isSnapped = false
        solve()
    }

    /// 加入額外參考點以提高精度，初始位置由目前的模型推算。
    func add(_ m: CourtLandmark) {
        let w = Double(still.width), h = Double(still.height)
        let guess = camera?.project(Vec3(m.position.x, m.position.y, 0)) ?? Vec2(w / 2, h / 2)
        points[m] = Vec2(min(max(guess.x, 0), w), min(max(guess.y, 0), h))
        solve()
    }

    /// 換成最新的一格；對焦會讓焦距略有變化，因此未貼線時要重新求解。
    func refresh(_ s: StillFrame) {
        guard s.width == still.width, s.height == still.height else { return }
        still = s
        if !isSnapped { solve() }
    }

    func remove(_ m: CourtLandmark) {
        guard !CourtLandmark.required.contains(m) else { return }
        points[m] = nil
        solve()
    }

    private func solve() {
        let pairs = points.map { CameraModel.Correspondence(world: $0.key.position, image: $0.value) }
        camera = try? CameraModel(points: pairs, width: Double(still.width), height: Double(still.height),
                                  knownFocal: still.focal, pointSigma: 2 * Double(still.width) / 1920)
        if camera == nil { message = "這四點無法組成球場，請確認左右與遠近沒有對反。" }
        else if !isSnapped { message = "藍線應與地上的白線重合；大致對準後按「自動貼線」。" }
    }

    func snap() {
        guard let rough = camera else { return }
        let result = still.luma.withUnsafeBufferPointer {
            CourtLineRefiner(luma: $0.baseAddress!, stride: still.width, width: still.width, height: still.height)
                .refine(rough, knownFocal: still.focal)
        }
        guard let result else {
            message = "找不到足夠清楚的白線。請把點對得更準再試，或直接用手動結果開始。"
            return
        }
        camera = result.camera
        isSnapped = true
        for m in points.keys {
            if let p = result.camera.project(Vec3(m.position.x, m.position.y, 0)) { points[m] = p }
        }
        message = "已貼齊 \(result.matchedLines) 條線。"
    }

    /// 遠端底線的前後誤差（公分），讓使用者知道這個機位能判多準。
    var farLineSigma: Int? {
        camera.map { Int(($0.groundSigma(at: Vec2(0, Court.halfLength)).y * 100).rounded(.up)) }
    }

    var warnings: [String] {
        guard let camera else { return [] }
        var w: [String] = []
        if !camera.seesOutZone(.near, format) { w.append("近端底線附近不在畫面內，近端出界可能判不到。請後退、架高或改用 0.5x。") }
        if !camera.seesOutZone(.far, format) { w.append("遠端底線附近不在畫面內。") }
        if camera.position.z < 1.8 { w.append(String(format: "鏡頭高度約 %.1f 公尺，遠端壓線球只能推測；架到 2.5 公尺以上才準。", camera.position.z)) }
        return w
    }
}

extension CourtLandmark {
    var title: String {
        switch self {
        case .farBaselineLeft: return "遠端底線 × 雙打邊線（左）"
        case .farBaselineRight: return "遠端底線 × 雙打邊線（右）"
        case .farServiceLeft: return "遠端發球線 × 單打邊線（左）"
        case .farServiceT: return "遠端發球線中點"
        case .farServiceRight: return "遠端發球線 × 單打邊線（右）"
        case .nearServiceLeft: return "近端發球線 × 單打邊線（左）"
        case .nearServiceT: return "近端發球線中點"
        case .nearServiceRight: return "近端發球線 × 單打邊線（右）"
        case .nearBaselineLeft: return "近端底線 × 雙打邊線（左）"
        case .nearBaselineRight: return "近端底線 × 雙打邊線（右）"
        }
    }
}
