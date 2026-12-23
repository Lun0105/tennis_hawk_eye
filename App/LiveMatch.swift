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

    /// 已結束或等待確認的每一球，舊的在前。
    private(set) var rallies: [RallyRecord] = []
    private var ralliesRevision = 0
    var isReviewing = false
    let replayPlayer = ReplayPlayer()
    enum ClipState: Equatable { case preparing, ready(RallyClip), unavailable }
    private var clips: [Int: ClipState] = [:]
    /// 匯入影片時，整部影片就是所有回放的來源。
    private let importedMovie: URL?
    private let recorder: ClipRecorder?

    let pipeline: FramePipeline
    private let source: any FrameSource
    /// 校正時顯示即時畫面；匯入的影片則停在同一格。
    let showsLiveCalibration: Bool
    private let announcer = Announcer()
    private var match: MatchEngine
    private var log = RallyLog()
    private var bannerTask: Task<Void, Never>?
    /// 上次校正的對點位置；重新校正時從這裡開始。
    private var lastPoints: [CourtLandmark: Vec2]?

    init(setup: MatchSetup, match: MatchEngine, source kind: SourceKind) {
        self.setup = setup
        self.match = match
        switch kind {
        case .camera:
            source = CameraSource(resolution: setup.resolution, lens: setup.lens)
            importedMovie = nil
            showsLiveCalibration = true
            recorder = setup.recordsReplay ? try? ClipRecorder() : nil
        case .video(let url):
            source = VideoFileSource(url: url)
            importedMovie = url
            #if DEBUG
            showsLiveCalibration = Demo.isLiveCalibration
            #else
            showsLiveCalibration = false
            #endif
            recorder = nil
        }
        pipeline = FramePipeline(recorder: recorder)
        announcer.isEnabled = setup.speaks
        let p = self.pipeline
        source.onFrame = { p.consume($0) }
        source.onFinish = { [weak self] in Task { @MainActor in self?.videoEnded = true; p.finish() } }
        // 用主佇列而非 Task，確保事件依發生順序送達。
        p.onSnapshot = { [weak self] s, events in
            DispatchQueue.main.async { MainActor.assumeIsolated { self?.receive(s, events) } }
        }
        recorder?.onClip = { [weak self] id, clip in
            DispatchQueue.main.async { MainActor.assumeIsolated { self?.clips[id] = clip.map { .ready($0) } ?? .unavailable } }
        }
        recorder?.onEvict = { [weak self] id in
            DispatchQueue.main.async { MainActor.assumeIsolated { self?.clips[id] = .unavailable } }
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
        recorder?.close()
        announcer.stop()
        bannerTask?.cancel()
    }

    // MARK: 校正

    func calibrate() async {
        source.beginCalibration()
        if let s = await pipeline.suspend() { match = s.match; log = s.log }
        guard let still = await pipeline.still() else {
            stage = .failed("無法取得畫面。")
            return
        }
        stage = .calibrating(CalibrationModel(still: still, format: setup.format, points: lastPoints))
    }

    /// 取得最新的鏡頭畫面，供放大鏡與自動貼線使用。
    func refresh(_ c: CalibrationModel) async {
        guard showsLiveCalibration, let still = await pipeline.still() else { return }
        c.refresh(still)
    }

    func finishCalibration(_ c: CalibrationModel) {
        guard let camera = c.camera else { return }
        lastPoints = c.points
        self.camera = camera
        cameraMoved = false
        landings = []
        source.endCalibration()
        pipeline.begin(camera: camera, match: match, log: log, config: setup.refereeConfig, snapped: c.isSnapped)
        stage = .playing
    }

    // MARK: 比賽

    private func receive(_ s: SessionSnapshot, _ events: [SessionEvent]) {
        guard case .playing = stage else { return }
        snapshot = s
        match = s.match
        if s.ralliesRevision != ralliesRevision {
            ralliesRevision = s.ralliesRevision
            rallies = s.rallies
        }
        for e in events {
            switch e {
            case .lineCall(let c):
                landings.append(Landing(call: c))
                if landings.count > 6 { landings.removeFirst() }
            case .serveStarted:
                landings = []
            case .decision(let d, _):
                show(Phrases.banner(d, near: nearTeamBefore(d, s), match: s.match))
            case .serveReplayed:
                show(Phrases.letReplay)
            case .corrected(let score):
                if score { show("更正比分 · \(s.match.spokenScore)") }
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

    // MARK: 回放

    var canReplay: Bool { importedMovie != nil || recorder != nil }
    /// 匯入的影片本來就在照片裡，不需要再分享整部。
    var canShareClips: Bool { recorder != nil }

    func clip(for r: RallyRecord) -> ClipState {
        if let importedMovie { return .ready(RallyClip(url: importedMovie, offset: VideoFileSource.offset)) }
        return clips[r.id] ?? .preparing
    }

    /// 打開回放：匯入的影片先停住；若有待確認的球，停止倒數。
    func beginReview() {
        setPaused(true)
        pipeline.perform { $0.holdPending(); return nil }
        isReviewing = true
    }

    func endReview() {
        isReviewing = false
        setPaused(false)
    }

    func setPaused(_ paused: Bool) { source.setPaused(paused) }

    func overturn() { pipeline.perform { $0.overturnLast() } }

    func replay() {
        show("重打這一球")
        pipeline.perform { $0.replay(); return nil }
    }

    func adjust(_ e: MatchEvent) { pipeline.perform { $0.adjust(e); return nil } }
}
