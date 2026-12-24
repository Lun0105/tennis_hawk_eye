import SwiftUI
import TennisCore

struct LiveView: View {
    let live: LiveMatch
    @Environment(AppModel.self) private var app
    @State private var confirmsEnd = false

    var body: some View {
        switch live.stage {
        case .starting:
            ProgressView("準備畫面中…").frame(maxWidth: .infinity, maxHeight: .infinity).background(.black)
        case .failed(let message):
            ContentUnavailableView {
                Label("無法開始", systemImage: "video.slash")
            } description: {
                Text(message)
            } actions: {
                Button("回到設定") { app.endMatch() }.buttonStyle(.borderedProminent).foregroundStyle(.black)
            }
        case .calibrating(let c):
            CalibrationView(live: live, model: c)
        case .playing:
            playing
        }
    }

    private var playing: some View {
        @Bindable var live = live
        return ZStack {
            VideoLayerView(layer: live.pipeline.displayLayer).ignoresSafeArea()
            if let s = live.snapshot, let c = live.camera {
                TrackingOverlay(snapshot: s, camera: c).ignoresSafeArea()
                hud(s)
            }
        }
        .overlay(alignment: .topTrailing) { closeButton }
        .background(.black)
        .statusBarHidden()
        .fullScreenCover(isPresented: $live.isReviewing, onDismiss: { live.endReview() }) { ReplayView(live: live) }
        .persistentSystemOverlays(.hidden)
        .alert("結束這場比賽？", isPresented: $confirmsEnd) {
            Button("結束比賽", role: .destructive) { app.endMatch() }
            Button("繼續比賽", role: .cancel) {}
        } message: {
            Text("分數與回放都不會保留。")
        }
    }

    /// 隨時可按；會先確認，避免誤觸而失去分數。
    private var closeButton: some View {
        Button { confirmsEnd = true } label: {
            Image(systemName: "xmark")
                .font(.system(size: 17, weight: .bold))
                .foregroundStyle(.white)
                .frame(width: 44, height: 44)
                .background(.black.opacity(0.55), in: .circle)
                .overlay(Circle().strokeBorder(.white.opacity(0.25)))
        }
        .buttonStyle(.plain)
        .padding(.top, 10)
        .padding(.trailing, 8)
        .accessibilityLabel("結束比賽")
    }

    private func hud(_ s: SessionSnapshot) -> some View {
        VStack(spacing: 8) {
            HStack(alignment: .top) {
                Scoreboard(match: s.match, serve: s.serve) { live.givePoint(to: $0) }
                Spacer()
                notices.padding(.trailing, 52) // 讓開右上角的叉叉
            }
            Spacer()
            if let w = s.match.state.winner {
                Text("\(Phrases.name(of: w, in: s.match)) 獲勝")
                    .font(.largeTitle.bold()).foregroundStyle(Theme.ball)
                    .padding(.horizontal, 24).padding(.vertical, 12)
                    .background(.regularMaterial, in: .rect(cornerRadius: 16))
            } else if let p = s.pending {
                PendingPanel(pending: p, snapshot: s, format: live.setup.format, review: live.canReplay && live.rallies.last?.status == .pending ? { live.beginReview() } : nil) { live.resolve($0) }
            } else if let b = live.banner {
                Text(b).font(.title3.weight(.semibold))
                    .padding(.horizontal, 16).padding(.vertical, 8)
                    .background(.regularMaterial, in: .capsule)
            }
            controls(s)
        }
        .padding(.vertical, 10)
        .padding(.horizontal, 8)
    }

    @ViewBuilder
    private var notices: some View {
        VStack(alignment: .trailing, spacing: 6) {
            if live.cameraMoved {
                Button { Task { await live.calibrate() } } label: {
                    Label("手機似乎被移動了，點此重新校正", systemImage: "exclamationmark.triangle.fill")
                }
                .buttonStyle(.borderedProminent).tint(Theme.unsure).foregroundStyle(.black)
            }
            if live.videoEnded {
                Text("影片播放完畢").padding(8).background(.regularMaterial, in: .capsule)
            }
            if let s = live.snapshot {
                if s.framesPerSecond > 0, s.framesPerSecond < 25 {
                    Text("每秒只處理 \(Int(s.framesPerSecond)) 格，容易漏判；請改用 1080p 或關閉錄影")
                        .padding(8).background(Theme.unsure, in: .capsule).foregroundStyle(.black)
                }
                if s.disagreesWithRules {
                    Text("發球的人和規則對不上，請檢查規則或更換發球員")
                        .padding(8).background(Theme.unsure, in: .capsule).foregroundStyle(.black)
                }
                CallList(snapshot: s)
            }
        }
        .font(.footnote.weight(.semibold))
    }

    private func controls(_ s: SessionSnapshot) -> some View {
        HStack(spacing: 8) {
            Button { live.undo() } label: { Label("復原", systemImage: "arrow.uturn.backward") }
                .disabled(s.match.events.isEmpty)
            Button { live.overturn() } label: { Label("改判上一球", systemImage: "arrow.left.arrow.right") }
                .disabled(s.match.events.isEmpty)
            if live.canReplay {
                Button { live.beginReview() } label: { Label("回放", systemImage: "play.rectangle") }
                    .disabled(live.rallies.isEmpty)
            }
            Spacer()
            Button { live.resolve(.fault) } label: { Label("失誤", systemImage: "exclamationmark.circle") }
            Button { live.replay() } label: { Label("重打", systemImage: "repeat") }
            Menu {
                Menu("更換發球員") {
                    ForEach(s.match.players) { p in Button(p.name) { live.adjust(.setServer(p.id)) } }
                }
                Button("兩隊交換場地") { live.adjust(.swapEnds) }
                Button("換另一個發球區") { live.adjust(.toggleServeCourt) }
                Button("重新校正球場") { Task { await live.calibrate() } }
            } label: {
                Label("更多", systemImage: "ellipsis")
            }
        }
        .font(.footnote.weight(.semibold))
        .labelStyle(.titleAndIcon)
        .buttonStyle(.bordered)
        .tint(.white)
        .padding(6)
        .background(.black.opacity(0.45), in: .capsule)
    }
}

/// 點一下隊伍的分數即可手動加分。
struct Scoreboard: View {
    let match: MatchEngine
    let serve: ServeStatus?
    let addPoint: (Team) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Grid(horizontalSpacing: 12, verticalSpacing: 3) {
                row(.a)
                row(.b)
            }
            if let serve { serveLine(serve) }
        }
        .padding(10)
        .background(.black.opacity(0.62), in: .rect(cornerRadius: 12))
    }

    /// 例如「小明 第一發　界內」；發球前顯示要站哪一區。
    private func serveLine(_ s: ServeStatus) -> some View {
        HStack(spacing: 8) {
            Text(Phrases.server(s)).foregroundStyle(.white)
            Text(Phrases.stage(s))
                .foregroundStyle(color(s))
                .padding(.horizontal, 8).padding(.vertical, 2)
                .background(color(s).opacity(0.18), in: .capsule)
            if s.stage == .waiting { Text(note).font(.caption).foregroundStyle(.white.opacity(0.8)) }
        }
        .font(.subheadline.weight(.semibold))
        .lineLimit(1)
        .minimumScaleFactor(0.7)
    }

    private func color(_ s: ServeStatus) -> Color {
        switch s.stage {
        case .waiting: return .white
        case .inFlight: return Theme.ball
        case .called(let c): return c.color
        }
    }

    private var note: String {
        var s = match.state.serveCourt == .deuce ? "右區" : "左區"
        if match.state.isTiebreak { s += " · 搶分局" }
        if match.isDecidingPoint { s += " · 決勝分" }
        return s
    }

    private func row(_ t: Team) -> some View {
        GridRow {
            Circle().fill(match.servingTeam == t ? Theme.ball : .clear).frame(width: 9, height: 9)
            Text(Phrases.name(of: t, in: match)).font(.subheadline.weight(.semibold)).lineLimit(1)
                .frame(maxWidth: 160, alignment: .leading)
                .gridColumnAlignment(.leading)
            if match.rules.system == .traditional {
                ForEach(Array(match.state.completedSets.enumerated()), id: \.offset) { _, set in
                    Text("\(set.games[t.rawValue])").foregroundStyle(.white.opacity(0.6))
                }
            }
            Text("\(match.state.games[t.rawValue])").fontWeight(.semibold)
            Button { addPoint(t) } label: {
                Text(match.pointText(for: t))
                    .font(.title2.bold()).foregroundStyle(Theme.ball)
                    .frame(minWidth: 46, minHeight: 34)
                    .background(.white.opacity(0.1), in: .rect(cornerRadius: 7))
            }
            .buttonStyle(.plain)
            .accessibilityLabel("\(Phrases.name(of: t, in: match)) \(match.pointText(for: t)) 分，點兩下加一分")
        }
        .monospacedDigit()
    }
}

/// 沒把握的判決：說明原因、最佳猜測與選項。
struct PendingPanel: View {
    let pending: PendingDecision
    let snapshot: SessionSnapshot
    let format: MatchFormat
    /// 這一球可以先看回放再決定時才有值。
    let review: (() -> Void)?
    let choose: (RallyOutcome) -> Void

    var body: some View {
        HStack(spacing: 14) {
            if let c = pending.call {
                MiniCourt(call: c, format: format).frame(width: 150, height: 78)
            }
            VStack(alignment: .leading, spacing: 8) {
                Text(title).font(.headline)
                HStack {
                    if let review {
                        Button(action: review) { Label("看回放", systemImage: "play.rectangle") }
                            .buttonStyle(.bordered).tint(.white)
                    }
                    PendingOptions(pending: pending, match: snapshot.match, choose: choose)
                }
                if let d = pending.deadline {
                    Text("\(max(0, Int((d - snapshot.time).rounded(.up)))) 秒後採用亮色選項").font(.caption).foregroundStyle(.secondary)
                }
            }
        }
        .padding(14)
        .background(.regularMaterial, in: .rect(cornerRadius: 16))
    }

    private var title: String {
        guard let c = pending.call else { return Phrases.reason(pending.reason) }
        return "\(Phrases.call(c))（界內機率 \(Int((c.probabilityIn * 100).rounded()))%）"
    }
}

/// 待確認判決的選項按鈕；亮色為最佳猜測。
struct PendingOptions: View {
    let pending: PendingDecision
    let match: MatchEngine
    let choose: (RallyOutcome) -> Void

    var body: some View {
        ForEach(pending.options, id: \.self) { o in
            let suggested = o == pending.suggested
            Button { choose(o) } label: {
                Text(Phrases.outcome(o, near: match.state.nearTeam, in: match)).fontWeight(.semibold)
            }
            .buttonStyle(.borderedProminent)
            .tint(suggested ? Theme.ball : Color(white: 0.32))
            .foregroundStyle(suggested ? .black : .white)
        }
    }
}
