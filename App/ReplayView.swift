import SwiftUI
import TennisCore

/// 逐球回放：左邊選球，右邊看影片、球軌跡與落點。
struct ReplayView: View {
    let live: LiveMatch
    @Environment(\.dismiss) private var dismiss
    @State private var selectedID: Int?

    private var player: ReplayPlayer { live.replayPlayer }
    private var record: RallyRecord? { live.rallies.last { $0.id == selectedID } }
    private var match: MatchEngine? { live.snapshot?.match }

    var body: some View {
        HStack(spacing: 0) {
            list.frame(width: 230)
            Divider()
            if let record, let match { detail(record, match) } else { Spacer() }
        }
        .background(.black)
        .statusBarHidden()
        .onAppear { selectedID = selectedID ?? live.rallies.last?.id }
        .onChange(of: record?.id, initial: true) { _, _ in load() }
        .onChange(of: record.map(live.clip)) { _, _ in load() }
        .onDisappear { player.unload() }
    }

    private func load() {
        guard let record, case .ready(let clip) = live.clip(for: record) else { player.unload(); return }
        player.load(record, clip)
    }

    // MARK: 清單

    private var list: some View {
        VStack(spacing: 0) {
            HStack {
                Text("逐球回放").font(.headline)
                Spacer()
                Button("完成") { dismiss() }.buttonStyle(.bordered)
            }
            .padding(10)
            ScrollView {
                LazyVStack(spacing: 6) {
                    ForEach(live.rallies.reversed()) { r in row(r) }
                }
                .padding(.horizontal, 8)
            }
        }
    }

    private func row(_ r: RallyRecord) -> some View {
        Button { selectedID = r.id } label: {
            HStack(spacing: 8) {
                Circle().fill(color(r)).frame(width: 8, height: 8)
                VStack(alignment: .leading, spacing: 2) {
                    if let match {
                        Text(Phrases.title(r, in: match)).font(.subheadline.weight(.semibold))
                        Text(Phrases.result(r, in: match)).font(.caption).foregroundStyle(.secondary).lineLimit(2)
                    }
                }
                Spacer(minLength: 0)
            }
            .padding(8)
            .background(.white.opacity(r.id == selectedID ? 0.2 : 0.06), in: .rect(cornerRadius: 8))
            .contentShape(.rect(cornerRadius: 8))
        }
        .buttonStyle(.plain)
    }

    private func color(_ r: RallyRecord) -> Color {
        switch r.status {
        case .pending: return Theme.unsure
        case .replayed, .revoked: return Color(white: 0.45)
        case .decided: return r.endsPoint ? Theme.ball : Theme.out
        }
    }

    // MARK: 播放

    private func detail(_ r: RallyRecord, _ match: MatchEngine) -> some View {
        VStack(spacing: 8) {
            ZStack {
                switch live.clip(for: r) {
                case .ready:
                    PlayerLayerView(player: player.player)
                    if let c = live.camera {
                        ReplayOverlay(record: r, time: player.time, imageSize: CGSize(width: c.width, height: c.height), match: match)
                    }
                case .preparing:
                    ProgressView("準備片段中…")
                case .unavailable:
                    Text("這一球沒有影片").foregroundStyle(.secondary)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .overlay(alignment: .topLeading) { score(r, match) }
            ScrubBar(record: r, range: player.range, time: player.time) { player.pause(); player.seek(to: $0) }
                .padding(.horizontal, 12)
            controls(r)
            if r.status == .pending, let p = live.snapshot?.pending {
                HStack { Text("這一球判給").font(.footnote); PendingOptions(pending: p, match: match) { live.resolve($0) } }
            }
        }
        .padding(.bottom, 8)
    }

    private func score(_ r: RallyRecord, _ match: MatchEngine) -> some View {
        let server = match.players.first { $0.id == r.serverID }?.name ?? ""
        return Text("局數 \(r.games[0])–\(r.games[1])　比分 \(r.points[0])–\(r.points[1])　\(server) 發球")
            .font(.caption.weight(.semibold))
            .padding(6)
            .background(.black.opacity(0.55), in: .rect(cornerRadius: 6))
            .padding(8)
    }

    private func controls(_ r: RallyRecord) -> some View {
        @Bindable var player = live.replayPlayer
        return HStack(spacing: 8) {
            Button { player.jump(to: r.mark(before: player.time)) } label: { Label("上一個擊球或落點", systemImage: "backward.end.fill") }
                .disabled(r.mark(before: player.time) == nil)
            Button { player.step(-1) } label: { Label("上一格", systemImage: "backward.frame.fill") }
            Button { player.toggle() } label: {
                Label(player.isPlaying ? "暫停" : "播放", systemImage: player.isPlaying ? "pause.fill" : "play.fill").frame(width: 30)
            }
            Button { player.step(1) } label: { Label("下一格", systemImage: "forward.frame.fill") }
            Button { player.jump(to: r.mark(after: player.time)) } label: { Label("下一個擊球或落點", systemImage: "forward.end.fill") }
                .disabled(r.mark(after: player.time) == nil)
            Picker("速度", selection: $player.rate) {
                Text("1×").tag(Float(1))
                Text("½×").tag(Float(0.5))
                Text("¼×").tag(Float(0.25))
                Text("⅛×").tag(Float(0.125))
            }
            .pickerStyle(.segmented)
            .frame(width: 190)
            if live.canShareClips, case .ready(let clip) = live.clip(for: r) {
                ShareLink(item: clip.url) { Label("分享", systemImage: "square.and.arrow.up") }
            }
        }
        .labelStyle(.iconOnly)
        .buttonStyle(.bordered)
        .tint(.white)
        .padding(.horizontal, 12)
    }
}

/// 疊在回放影片上的球軌跡、擊球與落點。
private struct ReplayOverlay: View {
    let record: RallyRecord
    let time: Double
    let imageSize: CGSize
    let match: MatchEngine

    var body: some View {
        Canvas { ctx, size in
            let map = ImageMapping(image: imageSize, in: size)
            ctx.clip(to: Path(map.frame))
            // 落點在落地後留在地上，之後的落點出現時變淡。
            let landed = record.marks.filter { if case .bounce = $0.kind { return $0.time <= time + 0.01 } else { return false } }
            for (i, m) in landed.enumerated() {
                guard case .bounce(let call) = m.kind, let p = m.imagePosition else { continue }
                let label = i == landed.count - 1 ? call.map { Phrases.call($0) } ?? "落地" : nil
                ctx.fillLanding(at: map.view(p), color: call?.color ?? .white, label: label)
            }
            let trail = record.trail(at: time + 0.005)
            ctx.strokeTrail(trail, map)
            if let b = trail.last, time - b.time < 0.12 { ctx.strokeBall(b.position, map) }
            if let hit = record.marks.last(where: { $0.time <= time + 0.01 }), case .hit = hit.kind,
               time - hit.time < 0.5, let p = hit.imagePosition {
                let c = map.view(p)
                ctx.drawTag(Phrases.mark(hit, in: match), at: CGPoint(x: c.x, y: max(c.y - 24, 12)), color: Theme.ball)
            }
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}

/// 時間軸；圓點為擊球，直線為落地。
private struct ScrubBar: View {
    let record: RallyRecord
    let range: ClosedRange<Double>
    let time: Double
    let seek: (Double) -> Void

    private var length: Double { range.upperBound - range.lowerBound }

    var body: some View {
        GeometryReader { geo in
            let width = geo.size.width
            Canvas { ctx, size in
                let mid = size.height / 2
                func x(_ t: Double) -> CGFloat { CGFloat((t - range.lowerBound) / length) * size.width }
                let bar = CGRect(x: 0, y: mid - 2, width: size.width, height: 4)
                ctx.fill(Path(roundedRect: bar, cornerRadius: 2), with: .color(.white.opacity(0.25)))
                for m in record.marks where range.contains(m.time) {
                    let center = CGRect(x: x(m.time), y: mid, width: 0, height: 0)
                    switch m.kind {
                    case .hit:
                        ctx.fill(Path(ellipseIn: center.insetBy(dx: -4, dy: -4)), with: .color(Theme.ball))
                    case .bounce(let c):
                        ctx.fill(Path(center.insetBy(dx: -1.5, dy: -9)), with: .color(c?.color ?? .white))
                    }
                }
                let headX = min(max(x(time), 0), size.width)
                let head = CGRect(x: headX - 1, y: 0, width: 2, height: size.height)
                ctx.fill(Path(head), with: .color(.white))
            }
            .contentShape(.rect(cornerRadius: 0))
            .gesture(DragGesture(minimumDistance: 0).onChanged { g in
                let k = Double(min(max(g.location.x / max(width, 1), 0), 1))
                seek(range.lowerBound + k * length)
            })
        }
        .frame(height: 30)
        .accessibilityLabel("時間軸")
        .accessibilityValue(String(format: "%.1f 秒，共 %.1f 秒", time - range.lowerBound, length))
        .accessibilityAdjustableAction { d in seek(time + (d == .increment ? 0.5 : -0.5)) }
    }
}
