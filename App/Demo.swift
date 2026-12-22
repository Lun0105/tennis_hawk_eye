#if DEBUG
import SwiftUI
import TennisCore
import UIKit

/// 以電腦繪製的示範比賽帶到指定畫面後停住，供 Demo/screenshots.sh 截圖。
/// 只有帶著 -demoScreen 參數啟動的 Debug 版會執行；影片走的是一般的匯入流程。
struct Demo: Decodable, Sendable {
    private var landmarks: [String: [Double]]
    private var times: [Double]
    private var boxes: [[[Double]]]

    static let current: Demo? = {
        guard screen != nil, let data = try? Data(contentsOf: directory.appendingPathComponent("demo.json")) else { return nil }
        return try? JSONDecoder().decode(Demo.self, from: data)
    }()

    /// 以示範影片代替相機，檢查校正時的即時畫面。
    static var isLiveCalibration: Bool { screen?.hasPrefix("calibrationLive") == true }

    static var expandedPanels: Set<SetupView.Panel> {
        switch screen {
        case "scoring": return [.scoring]
        case "panels": return [.serve, .ends, .judging, .camera]
        default: return []
        }
    }

    private static var screen: String? { UserDefaults.standard.string(forKey: "demoScreen") }
    private static var directory: URL { URL(fileURLWithPath: UserDefaults.standard.string(forKey: "demoDirectory") ?? "/") }

    /// 畫出來的人形無法用人體偵測找到，因此直接提供位置。
    func people(at time: Double) -> [ImageRect] {
        let i = min(max(Int(((time - VideoFileSource.offset) * 60).rounded()), 0), boxes.count - 1)
        return boxes[i].map { ImageRect(minX: $0[0], minY: $0[1], maxX: $0[2], maxY: $0[3]) }
    }

    @MainActor
    static func run(_ app: AppModel) async {
        guard let demo = current, let screen else { return }
        var setup = MatchSetup()
        setup.players[0].name = "小明"
        setup.players[1].name = "小華"
        setup.speaks = false
        app.setup = setup
        await demo.show(screen, app)
        try? await Task.sleep(for: .seconds(1.5))
        try? Data().write(to: directory.appendingPathComponent("ready"))
    }

    @MainActor
    private func show(_ screen: String, _ app: AppModel) async {
        if screen == "setup" { return }
        if screen == "scoring" || screen == "panels" {
            try? await Task.sleep(for: .seconds(1))
            Self.form?.scrollToItem(at: IndexPath(item: 0, section: 1), at: .top, animated: false)
            return
        }
        app.start(with: .video(Self.directory.appendingPathComponent("demo.mp4")))
        guard case .match(let live) = app.screen else { return }

        var calibration: CalibrationModel?
        await wait { if case .calibrating(let c) = live.stage { calibration = c }; return calibration != nil }
        guard let calibration else { return }
        for m in CourtLandmark.required {
            guard let p = landmarks[m.rawValue] else { continue }
            calibration.move(m, to: Vec2(p[0] + 6, p[1] - 4)) // 模擬手指沒對得很準
        }
        if Self.isLiveCalibration {
            live.setPaused(false)
            try? await Task.sleep(for: .seconds(screen == "calibrationLive1" ? 3 : 7))
            await live.refresh(calibration)
            calibration.snap()
            return
        }
        calibration.snap()
        if screen == "calibration" { return }

        live.finishCalibration(calibration)
        switch screen {
        case "live", "ended": await wait { (live.snapshot?.time ?? 0) > 6.45 && live.snapshot?.ball != nil }
        case "out": await wait { live.banner?.contains("界外") == true }
        default: await wait { live.snapshot?.pending?.reason == .lineClose }
        }
        live.setPaused(true)
        if screen == "ended" { app.endMatch(); return } // 檢查結束後是否轉回直式
        guard screen == "replay" else { return }
        live.beginReview()
        await wait { live.replayPlayer.isPlaying }
        try? await Task.sleep(for: .seconds(1))
        live.replayPlayer.jump(to: live.rallies.last?.marks.last)
    }

    @MainActor
    private func wait(_ condition: () -> Bool) async {
        for _ in 0..<6000 where !condition() { try? await Task.sleep(for: .milliseconds(30)) }
    }

    @MainActor
    private static var form: UICollectionView? {
        func find(_ v: UIView) -> UICollectionView? { (v as? UICollectionView) ?? v.subviews.lazy.compactMap(find).first }
        return UIApplication.shared.connectedScenes.compactMap { ($0 as? UIWindowScene)?.keyWindow }.compactMap(find).first
    }
}
#endif
