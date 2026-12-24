import SwiftUI
import TennisCore

struct CalibrationView: View {
    let live: LiveMatch
    let model: CalibrationModel
    @Environment(AppModel.self) private var app
    @State private var active: CourtLandmark?
    @State private var dragStart: Vec2?
    @State private var isSnapping = false
    @State private var notice: String?
    /// 預設收合，免得面板蓋住近端的圓點；記住使用者上次的選擇。
    @AppStorage("calibrationPanelExpanded") private var isExpanded = false

    private var imageSize: CGSize { CGSize(width: model.still.width, height: model.still.height) }

    var body: some View {
        GeometryReader { geo in
            let map = ImageMapping(image: imageSize, in: geo.size)
            ZStack(alignment: .topLeading) {
                Image(decorative: model.still.image, scale: 1)
                    .resizable()
                    .frame(width: map.frame.width, height: map.frame.height)
                    .position(x: map.frame.midX, y: map.frame.midY)
                if live.showsLiveCalibration {
                    VideoLayerView(layer: live.pipeline.displayLayer).allowsHitTesting(false)
                }
                Canvas { ctx, _ in
                    if let c = model.camera { ctx.strokeCourt(c, map, color: .cyan.opacity(0.9), width: 1.2) }
                }
                .allowsHitTesting(false)
                ForEach(model.landmarks) { m in handle(m, map) }
                if let m = active, let p = model.points[m] {
                    Loupe(image: model.still.image, imageSize: imageSize, center: p, camera: model.camera)
                        .frame(width: 170, height: 170)
                        // 放大鏡放在手指的對側，避免被擋住。
                        .position(x: map.view(p).x < geo.size.width / 2 ? geo.size.width - 100 : 100, y: 100)
                }
            }
        }
        .background(.black)
        .ignoresSafeArea()
        .overlay(alignment: .bottom) { panel }
        .onAppear { notice = model.message }
        .task(id: active) {
            // 拖曳期間讓放大鏡跟著鏡頭更新。
            while active != nil, !Task.isCancelled {
                await live.refresh(model)
                try? await Task.sleep(for: .milliseconds(100))
            }
        }
    }

    private func snap() {
        isSnapping = true
        Task {
            await live.refresh(model)
            model.snap()
            notice = model.message
            isSnapping = false
        }
    }

    private func handle(_ m: CourtLandmark, _ map: ImageMapping) -> some View {
        let p = map.view(model.points[m] ?? Vec2(0, 0))
        return ZStack {
            Circle().fill(.black.opacity(0.25))
            Circle().strokeBorder(active == m ? Theme.ball : .white, lineWidth: 2)
            Circle().fill(active == m ? Theme.ball : .white).frame(width: 4, height: 4)
        }
        .frame(width: 30, height: 30)
        .frame(width: 60, height: 60)
        .contentShape(Circle())
        .position(p)
        .gesture(
            DragGesture(minimumDistance: 0)
                .onChanged { g in
                    if active != m { active = m; dragStart = model.points[m] }
                    guard let s = dragStart else { return }
                    // 以半速移動，手指離開圓點也能精細調整。
                    model.move(m, to: s + Vec2(g.translation.width, g.translation.height) * (0.5 / map.scale))
                }
                .onEnded { _ in active = nil; dragStart = nil }
        )
        .accessibilityLabel(m.title)
    }

    private var warnings: [String] {
        model.warnings + (live.lowFrameRate ? ["影像低於 60fps，快速球的落點誤差會明顯變大。"] : [])
    }

    /// 收合時只剩一條窄列，讓出球場與圓點；展開才顯示完整的提醒。
    private var panel: some View {
        VStack(alignment: .leading, spacing: 8) {
            if isExpanded {
                ForEach(warnings, id: \.self) { w in
                    Label(w, systemImage: "exclamationmark.triangle.fill").foregroundStyle(Theme.unsure)
                }
                Text(model.message).font(.subheadline.weight(.medium))
            }
            HStack(spacing: 10) {
                Button { withAnimation(.snappy) { isExpanded.toggle() } } label: {
                    HStack(spacing: 6) {
                        Image(systemName: isExpanded ? "chevron.down" : "chevron.up")
                        if !isExpanded, !warnings.isEmpty {
                            Label("\(warnings.count)", systemImage: "exclamationmark.triangle.fill").foregroundStyle(Theme.unsure)
                        }
                    }
                    .frame(minWidth: 32, minHeight: 32)
                    .contentShape(.rect)
                }
                .buttonStyle(.plain)
                .accessibilityLabel(isExpanded ? "收合說明" : "展開說明，\(warnings.count) 則提醒")
                Text(summary).lineLimit(1).minimumScaleFactor(0.7)
                Spacer(minLength: 8)
                Button("取消") { app.endMatch() }
                Menu("加點") {
                    ForEach(model.optionalLandmarks) { m in Button(m.title) { model.add(m) } }
                    let extra = model.landmarks.filter { !CourtLandmark.required.contains($0) }
                    if !extra.isEmpty {
                        Divider()
                        ForEach(extra) { m in Button("移除 \(m.title)", role: .destructive) { model.remove(m) } }
                    }
                }
                Button("自動貼線", action: snap).disabled(model.camera == nil || isSnapping)
                Button("開始") { live.finishCalibration(model) }
                    .buttonStyle(.borderedProminent)
                    .foregroundStyle(.black)
                    .disabled(model.camera == nil)
            }
            .buttonStyle(.bordered)
        }
        .font(.footnote.weight(.medium))
        .foregroundStyle(.white)
        .shadow(color: .black.opacity(0.8), radius: 2)
        .padding(.horizontal, 12)
        .padding(.vertical, isExpanded ? 12 : 6)
        .background(.black.opacity(0.35), in: .rect(cornerRadius: 14))
        .padding(.horizontal, 12)
        .padding(.bottom, 6)
        // 拖曳時讓開，免得擋住要對準的線角。
        .opacity(active == nil ? 1 : 0.15)
        .allowsHitTesting(active == nil)
        // 貼線成功或失敗的說明很重要，收合時也要看得到。
        .overlay(alignment: .top) {
            if !isExpanded, let notice {
                Text(notice)
                    .font(.footnote.weight(.semibold)).foregroundStyle(.white)
                    .padding(.horizontal, 12).padding(.vertical, 6)
                    .background(.black.opacity(0.55), in: .capsule)
                    .offset(y: -36)
                    .allowsHitTesting(false)
            }
        }
        .task(id: notice) {
            guard notice != nil else { return }
            try? await Task.sleep(for: .seconds(4))
            if !Task.isCancelled { notice = nil }
        }
    }

    private var summary: String {
        if let active { return active.title }
        guard let s = model.farLineSigma else { return model.message }
        return "\(model.isSnapped ? "已貼線" : "尚未貼線") · 遠端誤差約 ±\(s) 公分"
    }
}

/// 拖曳時的放大鏡，十字中心即為對點位置。
private struct Loupe: View {
    let image: CGImage
    let imageSize: CGSize
    let center: Vec2
    let camera: CameraModel?

    var body: some View {
        Canvas { ctx, size in
            // 無論解析度，都顯示畫面寬度約 4% 的範圍。
            let zoom = size.width / (imageSize.width * 0.04)
            let origin = CGPoint(x: size.width / 2 - center.x * zoom, y: size.height / 2 - center.y * zoom)
            ctx.draw(Image(decorative: image, scale: 1),
                     in: CGRect(x: origin.x, y: origin.y, width: imageSize.width * zoom, height: imageSize.height * zoom))
            var cross = Path()
            cross.move(to: CGPoint(x: size.width / 2, y: 0)); cross.addLine(to: CGPoint(x: size.width / 2, y: size.height))
            cross.move(to: CGPoint(x: 0, y: size.height / 2)); cross.addLine(to: CGPoint(x: size.width, y: size.height / 2))
            ctx.stroke(cross, with: .color(Theme.ball), lineWidth: 1)
        }
        .clipShape(Circle())
        .overlay(Circle().strokeBorder(.white, lineWidth: 2))
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}
