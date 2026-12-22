import PhotosUI
import SwiftUI
import TennisCore
import UniformTypeIdentifiers

struct SetupView: View {
    @Environment(AppModel.self) private var model
    @State private var videoItem: PhotosPickerItem?
    @State private var isImporting = false

    var body: some View {
        @Bindable var model = model
        NavigationStack {
            Form {
                playersSection($model.setup)
                serveSection($model.setup)
                scoringSection($model.setup)
                endsSection($model.setup)
                judgingSection($model.setup)
            }
            .navigationTitle("網球先生")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    PhotosPicker(selection: $videoItem, matching: .videos, preferredItemEncoding: .current) { Label("匯入影片", systemImage: "film") }
                        .labelStyle(.titleAndIcon)
                        .disabled(isImporting)
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button { model.start(with: .camera) } label: { Label("開啟相機", systemImage: "video.fill") }
                        .labelStyle(.titleAndIcon)
                        .buttonStyle(.borderedProminent)
                        .foregroundStyle(.black)
                }
            }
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
        }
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

    private func serveSection(_ setup: Binding<MatchSetup>) -> some View {
        let value = setup.wrappedValue
        return Section {
            Picker("第一位發球", selection: setup.firstServer) {
                ForEach(value.players) { Text(name($0)).tag($0.id) }
            }
            if value.format == .doubles {
                Picker("第二位發球", selection: setup.secondServer) {
                    ForEach(value.secondServerChoices) { Text(name($0)).tag($0.id) }
                }
            }
            Stepper(value: setup.serveAttempts, in: 1...3) {
                LabeledContent("每分發球機會", value: "\(value.serveAttempts) 次")
            }
        } header: {
            Text("發球")
        } footer: {
            Text("順序：" + value.rules.serveOrder.compactMap { id in value.players.first { $0.id == id } }.map(name).joined(separator: " → "))
        }
    }

    private func name(_ p: Player) -> String { p.name.isEmpty ? "球員 \(p.id + 1)" : p.name }

    @ViewBuilder
    private func scoringSection(_ setup: Binding<MatchSetup>) -> some View {
        let value = setup.wrappedValue
        Section("計分") {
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
                    Text("Deuce，需領先 2 分").tag(true)
                    Text("一分決勝（No-Ad）").tag(false)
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

    private func endsSection(_ setup: Binding<MatchSetup>) -> some View {
        Section("換邊") {
            Toggle("依規則換邊", isOn: setup.switchEnds)
            if setup.wrappedValue.switchEnds {
                Stepper(value: setup.pointsPerEndSwitch, in: 0...20) {
                    LabeledContent("搶七與總分制每幾分換邊",
                                   value: setup.wrappedValue.pointsPerEndSwitch == 0 ? "局中不換" : "\(setup.wrappedValue.pointsPerEndSwitch) 分")
                }
            }
        }
    }

    private func judgingSection(_ setup: Binding<MatchSetup>) -> some View {
        Section {
            Picker("壓線待確認", selection: setup.autoAcceptDelay) {
                Text("5 秒後採用最佳判斷").tag(5.0)
                Text("10 秒後採用最佳判斷").tag(10.0)
                Text("20 秒後採用最佳判斷").tag(20.0)
                Text("一定要人確認").tag(0.0)
            }
            Toggle("語音報分", isOn: setup.speaks)
            Toggle("錄下每一球供回放", isOn: setup.recordsReplay)
            Picker("鏡頭", selection: setup.lens) {
                Text("1x（較準）").tag(MatchSetup.Lens.wide)
                Text("0.5x（距離不夠時）").tag(MatchSetup.Lens.ultraWide)
            }
            Picker("解析度", selection: setup.resolution) {
                Text("4K（遠端較準）").tag(MatchSetup.Resolution.uhd)
                Text("1080p（省電）").tag(MatchSetup.Resolution.hd)
            }
        } header: {
            Text("判定與相機")
        } footer: {
            Text("手機橫放、離地 2.5 公尺以上。1x 鏡頭要在底線後方約 8 公尺（雙打約 10 公尺），0.5x 約 5 公尺（雙打約 6 公尺），畫面需包含整座球場。回放影片只存在手機上，結束比賽時自動刪除，想保留請先從回放畫面分享。")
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
