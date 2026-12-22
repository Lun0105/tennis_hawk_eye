import SwiftUI
import TennisCore

/// 一場進行中的比賽：連接影像來源、處理管線與畫面。
@MainActor @Observable
final class LiveMatch {
    enum SourceKind {
        case camera
        case video(URL)
    }

    enum Stage {
        case starting
        case failed(String)
        case calibrating(CalibrationModel)
        case playing
    }

    struct Landing: Identifiable {
        let id = UUID()
        var call: LineCall
    }

    let setup: MatchSetup
    private(set) var stage: Stage = .starting
    private(set) var snapshot: SessionSnapshot?
    private(set) var camera: CameraModel?
    private(set) var landings: [Landing] = []
    /// 最近一次判決的說明，數秒後消失。
    private(set) var banner: String?
    private(set) var cameraMoved = false
    private(set) var videoEnded = false
    private(set) var lowFrameRate = false

    let pipeline = FramePipeline()
    private let source: any FrameSource
    private let announcer = Announcer()
    private var match: MatchEngine
    private var bannerTask: Task<Void, Never>?
    /// 上次校正的對點位置；重新校正時從這裡開始。
    private var lastPoints: [CourtLandmark: Vec2]?

    init(setup: MatchSetup, match: MatchEngine, source kind: SourceKind) {
        self.setup = setup
        self.match = match
        switch kind {
        case .camera: source = CameraSource(resolution: setup.resolution, lens: setup.lens)
        case .video(let url): source = VideoFileSource(url: url)
        }
        announcer.isEnabled = setup.speaks
        let p = self.pipeline
        source.onFrame = { p.consume($0) }
        source.onFinish = { [weak self] in Task { @MainActor in self?.videoEnded = true } }
        // 用主佇列而非 Task，確保事件依發生順序送達。
        p.onSnapshot = { [weak self] s, events in
            DispatchQueue.main.async { MainActor.assumeIsolated { self?.receive(s, events) } }
        }
        p.onCameraMoved = { [weak self] in Task { @MainActor in self?.cameraMoved = true } }
        Task { await start() }
    }

    private func start() async {
        UIApplication.shared.isIdleTimerDisabled = true
        do {
            let info = try await source.start()
            lowFrameRate = info.fps < 50
            await calibrate()
        } catch {
            stage = .failed(error.localizedDescription)
        }
    }

    func stop() {
        UIApplication.shared.isIdleTimerDisabled = false
        source.stop()
        announcer.stop()
        bannerTask?.cancel()
    }

    // MARK: 校正

    func calibrate() async {
        source.beginCalibration()
        if let m = await pipeline.suspend() { match = m }
        guard let still = await pipeline.still() else {
            stage = .failed("無法取得畫面。")
            return
        }
        stage = .calibrating(CalibrationModel(still: still, format: setup.format, points: lastPoints))
    }

    func finishCalibration(_ c: CalibrationModel) {
        guard let camera = c.camera else { return }
        lastPoints = c.points
        self.camera = camera
        cameraMoved = false
        landings = []
        source.endCalibration()
        pipeline.begin(camera: camera, match: match, config: setup.refereeConfig, snapped: c.isSnapped)
        stage = .playing
    }

    // MARK: 比賽

    private func receive(_ s: SessionSnapshot, _ events: [SessionEvent]) {
        guard case .playing = stage else { return }
        snapshot = s
        match = s.match
        for e in events {
            switch e {
            case .lineCall(let c):
                landings.append(Landing(call: c))
                if landings.count > 6 { landings.removeFirst() }
            case .serveStarted:
                landings = []
            case .decision(let d, _):
                var text = Phrases.reason(d.reason)
                if let c = d.call, c.verdict == .out { text = Phrases.call(c) }
                show("\(text) · \(Phrases.outcome(d.outcome, near: nearTeamBefore(d, s), in: s.match))")
            case .pending, .resumed:
                break
            }
            if let speech = Phrases.speech(for: e, match: s.match) { announcer.say(speech) }
        }
    }

    /// 判決當下的近端隊伍：若這一分剛好觸發換邊，要用換邊前的。
    private func nearTeamBefore(_ d: Decision, _ s: SessionSnapshot) -> Team {
        var before = s.match
        before.undo()
        return before.state.nearTeam
    }

    private func show(_ text: String) {
        banner = text
        bannerTask?.cancel()
        bannerTask = Task {
            try? await Task.sleep(for: .seconds(5))
            if !Task.isCancelled { banner = nil }
        }
    }

    func resolve(_ o: RallyOutcome) { pipeline.perform { $0.resolve(o) } }

    func givePoint(to team: Team) {
        pipeline.perform { s in s.resolve(.point(team == s.match.state.nearTeam ? .near : .far)) }
    }

    func undo() {
        show("已復原上一步")
        pipeline.perform { $0.undo(); return nil }
    }

    func overturn() { pipeline.perform { $0.overturnLast() } }

    func replay() {
        show("重打這一球")
        pipeline.perform { $0.replay(); return nil }
    }

    func adjust(_ e: MatchEvent) { pipeline.perform { $0.adjust(e); return nil } }
}
