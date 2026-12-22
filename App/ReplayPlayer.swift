import AVFoundation
import Observation
import SwiftUI
import TennisCore

/// 播放一球。對外的時間一律用影格時間軸，才能和球軌跡、落點對齊。
@MainActor @Observable
final class ReplayPlayer {
    @ObservationIgnored let player = AVPlayer()
    private(set) var time = 0.0
    private(set) var isPlaying = false
    /// 播放範圍（影格時間）。
    private(set) var range = 0.0...1.0
    var rate: Float = 1 { didSet { if isPlaying { player.rate = rate } } }

    @ObservationIgnored private var clip: RallyClip?
    @ObservationIgnored private var observer: Any?
    @ObservationIgnored private var isSeeking = false
    @ObservationIgnored private var nextSeek: Double?

    init() {
        player.isMuted = true
        player.actionAtItemEnd = .pause
    }

    /// 已載入同一段時不重來，避免判決更新時打斷播放。
    func load(_ record: RallyRecord, _ clip: RallyClip) {
        guard self.clip != clip || range != bounds(record) else { return }
        self.clip = clip
        range = bounds(record)
        isSeeking = false
        nextSeek = nil
        player.replaceCurrentItem(with: AVPlayerItem(url: clip.url))
        observe()
        seek(to: range.lowerBound)
        play()
    }

    func unload() {
        pause()
        clip = nil
        player.replaceCurrentItem(with: nil)
        if let observer { player.removeTimeObserver(observer) }
        observer = nil
    }

    private func bounds(_ r: RallyRecord) -> ClosedRange<Double> { r.start...max(r.end, r.start + 0.5) }

    private func observe() {
        guard observer == nil else { return }
        observer = player.addPeriodicTimeObserver(forInterval: CMTime(value: 1, timescale: 60), queue: .main) { [weak self] t in
            MainActor.assumeIsolated { self?.tick(t.seconds) }
        }
    }

    private func tick(_ fileTime: Double) {
        guard let clip, !isSeeking, fileTime.isFinite else { return }
        time = fileTime + clip.offset
        if isPlaying, time >= range.upperBound || player.timeControlStatus == .paused { pause() }
    }

    func toggle() { isPlaying ? pause() : play() }

    func play() {
        guard clip != nil else { return }
        if time >= range.upperBound - 0.05 { seek(to: range.lowerBound) }
        isPlaying = true
        player.playImmediately(atRate: rate)
    }

    func pause() {
        isPlaying = false
        player.pause()
    }

    func step(_ frames: Int) {
        pause()
        seek(to: time + Double(frames) / 60)
    }

    /// 停在擊球或落地的那一格。
    func jump(to mark: RallyMark?) {
        guard let mark else { return }
        pause()
        seek(to: mark.time)
    }

    /// 拖曳時會連續呼叫；上一個跳轉完成才處理最新的位置，避免堆積。
    func seek(to t: Double) {
        guard let clip else { return }
        let target = min(max(t, range.lowerBound), range.upperBound)
        time = target
        guard !isSeeking else { nextSeek = target; return }
        isSeeking = true
        let position = CMTime(seconds: max(target - clip.offset, 0), preferredTimescale: 60_000)
        let item = player.currentItem
        player.seek(to: position, toleranceBefore: .zero, toleranceAfter: .zero) { [weak self] _ in
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    // 已換成別的片段時，舊的跳轉結果不算數。
                    guard let self, self.player.currentItem === item else { return }
                    self.isSeeking = false
                    if let next = self.nextSeek { self.nextSeek = nil; self.seek(to: next) }
                }
            }
        }
    }
}

struct PlayerLayerView: UIViewRepresentable {
    let player: AVPlayer

    final class Host: UIView {
        override class var layerClass: AnyClass { AVPlayerLayer.self }
    }

    func makeUIView(context: Context) -> Host {
        let v = Host()
        v.backgroundColor = .black
        if let layer = v.layer as? AVPlayerLayer {
            layer.videoGravity = .resizeAspect
            layer.player = player
        }
        return v
    }

    func updateUIView(_ view: Host, context: Context) {}
}
