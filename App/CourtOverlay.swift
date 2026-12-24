import AVFoundation
import SwiftUI
import TennisCore

/// 影像像素 ↔ 畫面座標（等比例置中）。
struct ImageMapping {
    let scale: Double
    let origin: CGPoint
    let imageSize: CGSize

    init(image: CGSize, in view: CGSize) {
        imageSize = image
        scale = min(view.width / image.width, view.height / image.height)
        origin = CGPoint(x: (view.width - image.width * scale) / 2, y: (view.height - image.height * scale) / 2)
    }

    func view(_ p: Vec2) -> CGPoint { CGPoint(x: origin.x + p.x * scale, y: origin.y + p.y * scale) }
    var frame: CGRect { CGRect(x: origin.x, y: origin.y, width: imageSize.width * scale, height: imageSize.height * scale) }
}

/// 相機或影片的畫面。
struct VideoLayerView: UIViewRepresentable {
    let layer: AVSampleBufferDisplayLayer

    final class Host: UIView {
        var video: AVSampleBufferDisplayLayer?
        override func layoutSubviews() {
            super.layoutSubviews()
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            video?.frame = bounds
            CATransaction.commit()
        }
    }

    func makeUIView(context: Context) -> Host {
        let v = Host()
        v.backgroundColor = .black
        layer.videoGravity = .resizeAspect
        v.layer.addSublayer(layer)
        v.video = layer
        return v
    }

    func updateUIView(_ view: Host, context: Context) {}
}

extension GraphicsContext {
    /// 畫出所有球場線。線段先在 3D 中細分，避免端點在相機後方時整條消失。
    func strokeCourt(_ camera: CameraModel, _ map: ImageMapping, color: Color, width: CGFloat) {
        var clipped = self
        clipped.clip(to: Path(map.frame))
        for line in Court.lines {
            var path = Path()
            var drawing = false
            for k in 0...24 {
                let p = line.from + (line.to - line.from) * (Double(k) / 24)
                guard camera.depth(Vec3(p.x, p.y, 0)) > 0.5, let q = camera.project(Vec3(p.x, p.y, 0)) else { drawing = false; continue }
                if drawing { path.addLine(to: map.view(q)) } else { path.move(to: map.view(q)); drawing = true }
            }
            clipped.stroke(path, with: .color(color), lineWidth: width)
        }
    }

    func fillRegion(_ r: CourtRegion, _ camera: CameraModel, _ map: ImageMapping, color: Color) {
        let corners = [Vec3(r.minX, r.minY, 0), Vec3(r.maxX, r.minY, 0), Vec3(r.maxX, r.maxY, 0), Vec3(r.minX, r.maxY, 0)]
        let points = corners.compactMap { camera.project($0) }.map(map.view)
        guard points.count == 4 else { return }
        var path = Path()
        path.addLines(points)
        path.closeSubpath()
        fill(path, with: .color(color))
    }
}

/// 即時追蹤疊圖：球、軌跡、球員、擊球者與落點。
struct TrackingOverlay: View {
    let snapshot: SessionSnapshot
    let camera: CameraModel
    var body: some View {
        Canvas { ctx, size in
            let map = ImageMapping(image: CGSize(width: camera.width, height: camera.height), in: size)
            ctx.clip(to: Path(map.frame))
            if !snapshot.isRallyActive, snapshot.pending == nil {
                ctx.fillRegion(snapshot.serviceBox, camera, map, color: Theme.ball.opacity(0.16))
            }
            drawPlayers(ctx, map)
            drawPose(ctx, map)
            for c in snapshot.calls.suffix(4) { drawCall(ctx, map, c, latest: c.id == snapshot.calls.last?.id) }
            drawBall(ctx, map)
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    private func drawPlayers(_ ctx: GraphicsContext, _ map: ImageMapping) {
        for p in snapshot.players {
            let a = map.view(Vec2(p.box.minX, p.box.minY)), b = map.view(Vec2(p.box.maxX, p.box.maxY))
            let rect = CGRect(x: a.x, y: a.y, width: b.x - a.x, height: b.y - a.y).insetBy(dx: -3, dy: -3)
            let isHitter = p.id == snapshot.hitterID
            ctx.stroke(Path(roundedRect: rect, cornerRadius: 5), with: .color(isHitter ? Theme.ball : .white.opacity(0.75)),
                       lineWidth: isHitter ? 3 : 1.5)
            let team = p.side == .near ? snapshot.match.state.nearTeam : snapshot.match.state.nearTeam.other
            let label = Phrases.name(of: team, in: snapshot.match) + (isHitter ? " · 擊球" : "")
            ctx.drawTag(label, at: CGPoint(x: rect.midX, y: rect.minY - 10), color: isHitter ? Theme.ball : .white.opacity(0.85))
        }
    }

    /// 近端球員的手臂；看得到線條就表示發球動作正在偵測中。
    private func drawPose(_ ctx: GraphicsContext, _ map: ImageMapping) {
        guard let pose = snapshot.pose else { return }
        for arm in [pose.left, pose.right] {
            let points = [pose.shoulder, arm.elbow, arm.wrist].compactMap { $0 }.map(map.view)
            guard points.count > 1 else { continue }
            var path = Path()
            path.addLines(points)
            ctx.stroke(path, with: .color(.cyan.opacity(0.85)), style: StrokeStyle(lineWidth: 3, lineCap: .round, lineJoin: .round))
        }
    }

    private func drawBall(_ ctx: GraphicsContext, _ map: ImageMapping) {
        ctx.strokeTrail(snapshot.trail, map)
        if let b = snapshot.ball { ctx.strokeBall(b.position, map) }
    }

    private func drawCall(_ ctx: GraphicsContext, _ map: ImageMapping, _ c: BallCall, latest: Bool) {
        guard let q = c.point.flatMap(camera.project) else { return }
        ctx.fillLanding(at: map.view(q), color: c.color, label: latest ? Phrases.ballCall(c) : nil)
    }
}

/// 即時畫面與回放共用的圖示。
extension GraphicsContext {
    func strokeTrail(_ trail: some RandomAccessCollection<BallObservation>, _ map: ImageMapping) {
        let points = trail.map { map.view($0.position) }
        guard points.count > 1 else { return }
        for i in 1..<points.count {
            var path = Path()
            path.move(to: points[i - 1])
            path.addLine(to: points[i])
            let k = Double(i) / Double(points.count)
            stroke(path, with: .color(Theme.ball.opacity(0.15 + 0.75 * k)), style: StrokeStyle(lineWidth: 1 + 3 * k, lineCap: .round))
        }
    }

    func strokeBall(_ p: Vec2, _ map: ImageMapping) {
        let c = map.view(p)
        let ring = CGRect(x: c.x - 11, y: c.y - 11, width: 22, height: 22)
        stroke(Path(ellipseIn: ring.insetBy(dx: -1.5, dy: -1.5)), with: .color(.black.opacity(0.5)), lineWidth: 1.5)
        stroke(Path(ellipseIn: ring), with: .color(Theme.ball), lineWidth: 2.5)
    }

    /// 有文字的是最新落點，畫得較明顯。
    func fillLanding(at p: CGPoint, color: Color, label: String?) {
        let mark = Path(ellipseIn: CGRect(x: p.x - 9, y: p.y - 4, width: 18, height: 8))
        fill(mark, with: .color(color.opacity(label == nil ? 0.4 : 0.9)))
        if let label {
            stroke(mark, with: .color(.white), lineWidth: 1.5)
            drawTag(label, at: CGPoint(x: p.x, y: p.y + 18), color: color)
        }
    }

    func drawTag(_ text: String, at p: CGPoint, color: Color) {
        let t = resolve(Text(text).font(.system(size: 12, weight: .semibold)).foregroundStyle(.black))
        let s = t.measure(in: CGSize(width: 300, height: 40))
        let r = CGRect(x: p.x - s.width / 2 - 5, y: p.y - s.height / 2 - 2, width: s.width + 10, height: s.height + 4)
        fill(Path(roundedRect: r, cornerRadius: 4), with: .color(color))
        draw(t, at: p)
    }
}

extension LineCall {
    var color: Color {
        switch verdict {
        case .in: return Theme.inside
        case .out: return Theme.out
        case .uncertain: return Theme.unsure
        }
    }
}

extension BallCall {
    var color: Color {
        if isGuess { return Theme.unsure }
        switch kind {
        case .good: return Theme.inside
        case .out, .net: return Theme.out
        case .netCord: return Theme.unsure
        }
    }
}

/// 最近幾拍的判定，最新的在最上面並放大。
struct CallList: View {
    let snapshot: SessionSnapshot

    var body: some View {
        VStack(alignment: .trailing, spacing: 4) {
            ForEach(Array(snapshot.calls.suffix(4).reversed().enumerated()), id: \.element.id) { i, c in
                HStack(spacing: 6) {
                    Text(name(c)).foregroundStyle(.white.opacity(0.75))
                    Text(Phrases.ballCall(c)).foregroundStyle(c.color)
                    if !c.counts { Text("未計分").foregroundStyle(.white.opacity(0.6)) }
                }
                .font(i == 0 ? .headline : .caption.weight(.semibold))
                .padding(.horizontal, 10).padding(.vertical, i == 0 ? 6 : 3)
                .background(.black.opacity(i == 0 ? 0.7 : 0.5), in: .capsule)
                .opacity(1 - 0.18 * Double(i))
            }
        }
        .allowsHitTesting(false)
    }

    private func name(_ c: BallCall) -> String {
        let near = snapshot.match.state.nearTeam
        return Phrases.name(of: c.hitter == .near ? near : near.other, in: snapshot.match)
    }
}

/// 俯視小球場，放大顯示落點與界線的關係。
struct MiniCourt: View {
    let call: LineCall
    let format: MatchFormat

    var body: some View {
        Canvas { ctx, size in
            let spanY = 2 * Court.halfLength + 3, spanX = 2 * Court.doublesHalfWidth + 3
            // 球場橫放：近端在左、遠端在右。
            let k = min(size.width / spanY, size.height / spanX)
            func at(_ p: Vec2) -> CGPoint { CGPoint(x: size.width / 2 + p.y * k, y: size.height / 2 + p.x * k) }
            for l in Court.lines {
                var path = Path()
                path.move(to: at(l.from))
                path.addLine(to: at(l.to))
                ctx.stroke(path, with: .color(.white.opacity(0.7)), lineWidth: 1)
            }
            var net = Path()
            net.move(to: at(Vec2(-6.4, 0)))
            net.addLine(to: at(Vec2(6.4, 0)))
            ctx.stroke(net, with: .color(.white), lineWidth: 2)
            let c = at(call.position)
            // 橢圓為約 95% 信心範圍。
            let rx = max(2 * call.sigma.y * k, 2.5), ry = max(2 * call.sigma.x * k, 2.5)
            ctx.fill(Path(ellipseIn: CGRect(x: c.x - rx, y: c.y - ry, width: 2 * rx, height: 2 * ry)), with: .color(call.color.opacity(0.5)))
            ctx.fill(Path(ellipseIn: CGRect(x: c.x - 2.5, y: c.y - 2.5, width: 5, height: 5)), with: .color(call.color))
        }
        .accessibilityLabel(Phrases.call(call))
    }
}
