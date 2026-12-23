import PhotosUI
import SwiftUI
import TennisCore
import UniformTypeIdentifiers

struct SetupView: View {
    /// 可展開的設定區塊；收合時只顯示摘要。
    enum Panel: String { case scoring, serve, ends, judging, camera }

    @Environment(AppModel.self) private var model
    @State private var videoItem: PhotosPickerItem?
    @State private var isImporting = false
    @State private var expanded = SetupView.initiallyExpanded
    @State private var isNaming = false
    @State private var presetName = ""
    @State private var isManaging = false
    /// 最近套用的自訂組合；改完再存時預填同名，方便直接更新。
    @State private var lastPreset = ""

    private static var initiallyExpanded: Set<Panel> {
        #if DEBUG
        return Demo.expandedPanels
        #else
        return []
        #endif
    }

    var body: some View {
        @Bindable var model = model
        NavigationStack {
            Form {
                playersSection($model.setup)
                Section {
                    presetRow
                    panel(.scoring, "計分", Phrases.scoring(model.setup.ruleSet)) { scoringRows($model.setup) }
                    panel(.serve, "發球", serveSummary) { serveRows($model.setup) }
                    panel(.ends, "換邊", Phrases.ends(model.setup.ruleSet)) { endsRows($model.setup) }
                } header: {
                    Text("規則")
                }
                Section {
                    panel(.judging, "判定與語音", judgingSummary) { judgingRows($model.setup) }
                    panel(.camera, "鏡頭與錄影", cameraSummary) { cameraRows($model.setup) }
                } header: {
                    Text("判定與相機")
                } footer: {
                    Text("手機橫放、離地 2.5 公尺以上。0.8x 鏡頭要在底線後方約 6～7 公尺（雙打約 8 公尺），1x 約 8 公尺（雙打約 10 公尺），畫面需包含整座球場。")
                }
            }
            .scrollDismissesKeyboard(.interactively)
            .navigationTitle("網球先生")
            .navigationBarTitleDisplayMode(.inline)
            .safeAreaInset(edge: .bottom) { startBar }
            .overlay { if isImporting { ProgressView("讀取影片中…").padding(24).background(.regularMaterial, in: .rect(cornerRadius: 14)) } }
            .onChange(of: videoItem) { _, item in
                guard let item else { return }
                Task { await importVideo(item) }
            }
            .alert("無法開始", isPresented: Binding(get: { model.errorMessage != nil }, set: { if !$0 { model.errorMessage = nil } })) {
                Button("好", role: .cancel) {}
            } message: {
                Text(model.errorMessage ?? "")
            }
            .alert("儲存規則組合", isPresented: $isNaming) {
                TextField("名稱，例如：週末練習", text: $presetName)
                Button("儲存") { lastPreset = model.presets.save(model.setup.ruleSet, as: presetName).name }
                Button("取消", role: .cancel) {}
            } message: {
                Text("會儲存計分、發球機會與換邊。名稱相同時會更新原本的組合。")
            }
            .sheet(isPresented: $isManaging) { PresetList() }
        }
    }

    // MARK: 開始

    private var startBar: some View {
        HStack(spacing: 12) {
            PhotosPicker(selection: $videoItem, matching: .videos, preferredItemEncoding: .current) {
                Label("匯入影片", systemImage: "film").frame(maxWidth: .infinity)
            }
            .buttonStyle(.bordered)
            .disabled(isImporting)
            Button { model.start(with: .camera) } label: {
                Label("開啟相機", systemImage: "video.fill").frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent)
            .foregroundStyle(.black)
        }
        .controlSize(.large)
        .font(.headline)
        .padding(.horizontal, 20)
        .padding(.vertical, 12)
        .background(.bar)
    }

    // MARK: 規則組合

    private var presetRow: some View {
        let current = model.presets.matching(model.setup.ruleSet)
        return LabeledContent("規則組合") {
            Menu {
                Section("內建") { ForEach(RulePresets.builtIn) { presetButton($0, current) } }
                if !model.presets.saved.isEmpty {
                    Section("我的組合") { ForEach(model.presets.saved) { presetButton($0, current) } }
                }
                Section {
                    Button { presetName = lastPreset; isNaming = true } label: { Label("儲存目前規則…", systemImage: "square.and.arrow.down") }
                    if !model.presets.saved.isEmpty {
                        Button { isManaging = true } label: { Label("刪除組合…", systemImage: "trash") }
                    }
                }
            } label: {
                HStack(spacing: 4) {
                    Text(current?.name ?? "自訂（未儲存）").lineLimit(1)
                    Image(systemName: "chevron.up.chevron.down").imageScale(.small)
                }
            }
        }
    }

    private func presetButton(_ p: RulePreset, _ current: RulePreset?) -> some View {
        Button {
            model.setup.ruleSet = p.rules
            lastPreset = model.presets.saved.contains(p) ? p.name : ""
        } label: {
            if p == current { Label(p.name, systemImage: "checkmark") } else { Text(p.name) }
        }
    }

    // MARK: 可展開的區塊

    private func panel<C: View>(_ p: Panel, _ title: String, _ summary: String, @ViewBuilder content: @escaping () -> C) -> some View {
        DisclosureGroup(isExpanded: Binding(get: { expanded.contains(p) }, set: { if $0 { expanded.insert(p) } else { expanded.remove(p) } })) {
            content()
        } label: {
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                Text(summary).font(.footnote).foregroundStyle(.secondary)
            }
        }
    }

    private var serveSummary: String {
        let s = model.setup
        let first = s.players.first { $0.id == s.firstServer }.map(name) ?? ""
        return "\(first) 先發 · 每分 \(s.serveAttempts) 次機會" + (s.replaysLets ? "" : " · 擦網不重發")
    }

    private var judgingSummary: String {
        let s = model.setup
        return (s.autoAcceptDelay == 0 ? "壓線由人確認" : "壓線 \(Int(s.autoAcceptDelay)) 秒後自動判") + (s.speaks ? " · 語音報分" : " · 靜音")
    }

    private var cameraSummary: String {
        let s = model.setup
        return ["0.8x", "1x", "0.5x"][s.lens == .medium ? 0 : s.lens == .wide ? 1 : 2] + (s.resolution == .uhd ? " · 4K" : " · 1080p") + (s.recordsReplay ? " · 錄影供回放" : " · 不錄影")
    }

    private func importVideo(_ item: PhotosPickerItem) async {
        isImporting = true
        defer { isImporting = false; videoItem = nil }
        if let movie = try? await item.loadTransferable(type: ImportedMovie.self) {
            model.start(with: .video(movie.url))
        } else {
            model.errorMessage = "無法讀取這部影片。"
        }
    }

    private func playersSection(_ setup: Binding<MatchSetup>) -> some View {
        Section("比賽") {
            Picker("形式", selection: setup.format) {
                Text("單打").tag(MatchFormat.singles)
                Text("雙打").tag(MatchFormat.doubles)
            }
            .pickerStyle(.segmented)
            ForEach(setup.players) { $player in
                LabeledContent(player.team == .a ? "A 隊" : "B 隊") {
                    TextField("球員 \(player.id + 1)", text: $player.name)
                        .multilineTextAlignment(.trailing)
                        .submitLabel(.done)
                }
            }
            Picker("開賽時靠近手機的一方", selection: setup.nearTeam) {
                Text("A 隊").tag(Team.a)
                Text("B 隊").tag(Team.b)
            }
        }
    }

    @ViewBuilder
    private func serveRows(_ setup: Binding<MatchSetup>) -> some View {
        let value = setup.wrappedValue
        Group {
            Picker("第一位發球", selection: setup.firstServer) {
                ForEach(value.players) { Text(name($0)).tag($0.id) }
            }
            if value.format == .doubles {
                Picker("第二位發球", selection: setup.secondServer) {
                    ForEach(value.secondServerChoices) { Text(name($0)).tag($0.id) }
                }
            }
            Stepper(value: setup.serveAttempts, in: 1...5) {
                LabeledContent("每分發球機會", value: "\(value.serveAttempts) 次")
            }
            Toggle("發球擦網重發，不扣機會", isOn: setup.replaysLets)
            Text("順序：" + value.rules.serveOrder.compactMap { id in value.players.first { $0.id == id } }.map(name).joined(separator: " → "))
                .font(.footnote).foregroundStyle(.secondary)
        }
    }

    private func name(_ p: Player) -> String { p.name.isEmpty ? "球員 \(p.id + 1)" : p.name }

    @ViewBuilder
    private func scoringRows(_ setup: Binding<MatchSetup>) -> some View {
        let value = setup.wrappedValue
        Group {
            Picker("計分方式", selection: setup.system) {
                Text("傳統 15／30／40").tag(ScoringSystem.traditional)
                Text("自訂總分").tag(ScoringSystem.rally)
            }
            .pickerStyle(.segmented)

            if value.system == .traditional {
                Stepper(value: setup.traditional.pointsPerGame, in: 1...20) {
                    LabeledContent("一局幾分獲勝", value: "\(value.traditional.pointsPerGame) 分")
                }
                Picker("平分後", selection: setup.traditional.advantage) {
                    Text("打 Deuce").tag(true)
                    Text("一分決勝").tag(false)
                }
                Stepper(value: setup.traditional.gamesPerSet, in: 1...12) {
                    LabeledContent("一盤幾局獲勝", value: "\(value.traditional.gamesPerSet) 局")
                }
                Toggle("局數平手時搶七", isOn: setup.traditional.tiebreakEnabled)
                if value.traditional.tiebreakEnabled {
                    Stepper(value: setup.traditional.tiebreakPoints, in: 3...15) {
                        LabeledContent("搶七分數", value: "\(value.traditional.tiebreakPoints) 分")
                    }
                }
                Picker("賽制", selection: setup.traditional.setsToWin) {
                    Text("一盤").tag(1)
                    Text("三盤兩勝").tag(2)
                    Text("五盤三勝").tag(3)
                }
                if value.traditional.setsToWin > 1 {
                    Toggle("決勝盤改打搶十", isOn: setup.traditional.finalSetMatchTiebreak)
                    if value.traditional.finalSetMatchTiebreak {
                        Stepper(value: setup.traditional.matchTiebreakPoints, in: 5...21) {
                            LabeledContent("搶十分數", value: "\(value.traditional.matchTiebreakPoints) 分")
                        }
                    }
                }
            } else {
                Stepper(value: setup.rally.pointsPerGame, in: 1...99) {
                    LabeledContent("一局總分", value: "\(value.rally.pointsPerGame) 分")
                }
                Toggle("需領先 2 分", isOn: setup.rally.winByTwo)
                if value.rally.winByTwo {
                    Stepper(value: setup.rally.pointCap, in: 0...199) {
                        LabeledContent("封頂分數", value: value.rally.pointCap == 0 ? "無" : "\(value.rally.pointCap) 分")
                    }
                }
                Stepper(value: setup.rally.gamesToWin, in: 1...5) {
                    LabeledContent("先贏幾局獲勝", value: "\(value.rally.gamesToWin) 局")
                }
                Picker("換發球", selection: setup.rally.rotation) {
                    ForEach([1, 2, 5], id: \.self) { n in
                        Text(n == 1 ? "每分輪流" : "每 \(n) 分輪流").tag(RallyRules.ServeRotation.everyPoints(n))
                    }
                    Text("贏球者發球").tag(RallyRules.ServeRotation.winnerServes)
                }
            }
        }
    }

    private func endsRows(_ setup: Binding<MatchSetup>) -> some View {
        Group {
            Toggle("依規則換邊", isOn: setup.switchEnds)
            if setup.wrappedValue.switchEnds {
                Stepper(value: setup.pointsPerEndSwitch, in: 0...20) {
                    LabeledContent("搶分時每幾分換邊",
                                   value: setup.wrappedValue.pointsPerEndSwitch == 0 ? "局中不換" : "\(setup.wrappedValue.pointsPerEndSwitch) 分")
                }
            }
        }
    }

    @ViewBuilder
    private func judgingRows(_ setup: Binding<MatchSetup>) -> some View {
        Picker("壓線待確認", selection: setup.autoAcceptDelay) {
            Text("5 秒後自動判").tag(5.0)
            Text("10 秒後自動判").tag(10.0)
            Text("20 秒後自動判").tag(20.0)
            Text("一定要人確認").tag(0.0)
        }
        Toggle("語音報分", isOn: setup.speaks)
        Text("鏡頭低於 2 公尺時不會停下來確認：先推測比分，再依下一次發球自動更正。")
            .font(.footnote).foregroundStyle(.secondary)
    }

    @ViewBuilder
    private func cameraRows(_ setup: Binding<MatchSetup>) -> some View {
        Picker("鏡頭", selection: setup.lens) {
            Text("0.8x（建議）").tag(MatchSetup.Lens.medium)
            Text("1x（高腳架）").tag(MatchSetup.Lens.wide)
            Text("0.5x（距離不夠時）").tag(MatchSetup.Lens.ultraWide)
        }
        Picker("解析度", selection: setup.resolution) {
            Text("4K（遠端較準）").tag(MatchSetup.Resolution.uhd)
            Text("1080p（省電）").tag(MatchSetup.Resolution.hd)
        }
        Toggle("錄下每一球供回放", isOn: setup.recordsReplay)
        Text("回放影片只存在手機上，結束比賽時自動刪除，想保留請先從回放畫面分享。")
            .font(.footnote).foregroundStyle(.secondary)
    }
}

/// 刪除自己儲存的規則組合。
private struct PresetList: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            List {
                ForEach(model.presets.saved) { p in
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(p.name)
                            Text(Phrases.scoring(p.rules)).font(.footnote).foregroundStyle(.secondary)
                        }
                        Spacer()
                        Button(role: .destructive) { model.presets.remove(p.name) } label: { Image(systemName: "trash") }
                            .buttonStyle(.borderless)
                            .accessibilityLabel("刪除 \(p.name)")
                    }
                }
            }
            .overlay { if model.presets.saved.isEmpty { Text("沒有自訂的規則組合").foregroundStyle(.secondary) } }
            .navigationTitle("我的組合")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .topBarTrailing) { Button("完成") { dismiss() } } }
        }
    }
}

/// 從照片圖庫取出的影片，複製到暫存資料夾後使用。
struct ImportedMovie: Transferable {
    let url: URL

    static var transferRepresentation: some TransferRepresentation {
        FileRepresentation(contentType: .movie) { SentTransferredFile($0.url) } importing: { received in
            let ext = received.file.pathExtension.isEmpty ? "mov" : received.file.pathExtension
            let copy = FileManager.default.temporaryDirectory.appendingPathComponent("import.\(ext)")
            try? FileManager.default.removeItem(at: copy)
            try FileManager.default.copyItem(at: received.file, to: copy)
            return Self(url: copy)
        }
    }
}
