import Foundation
import XCTest
@testable import TennisCore

/// 用真實影片檢驗辨識（不在一般測試中執行）。
/// REAL_NV12：原始 NV12 影格；REAL_CONFIG：片段、對點與人形框；REAL_OUT：輸出目錄。
final class RealFootage: XCTestCase {
    struct Config: Decodable {
        var width: Int, height: Int, fps: Double
        /// [起始格, 結束格, 發球方是否為近端]
        var clips: [Clip]
        var landmarks: [String: [Double]]
        /// 影格 → 人形框 [minX, minY, maxX, maxY]
        var people: [String: [[Double]]]
        /// 練習賽：單打、一局 6 分領先 2 分、每 2 分換發球、4 次機會、掛網重發、不換邊。
        var practice: Bool?
        struct Clip: Decodable { var from: Int, to: Int, nearServes: Bool?, ad: Bool?, rate: Double? }
    }

    /// 設定檔中的對點視為正解；加上隨機的手動誤差後，自動貼線應回到正解。
    func testCourt() throws {
        try withFootage { c, data, _ in
            let truth = try self.court(c), size = c.width * c.height * 3 / 2
            var rng = SeededRandom(7)
            let checks = [Vec2(-5.485, 11.885), Vec2(5.485, 11.885), Vec2(-4.115, 6.4), Vec2(4.115, -6.4), Vec2(0, -11.885)]
            for (error, frames) in [(1.5, 1), (1.5, 9), (3.0, 9)] {
                var axis = [Double](repeating: 0, count: 5)
                var ok = 0, bad = 0, failed = 0, lines = 0, worst: [Double] = []
                for clip in c.clips { for k in 0..<8 {
                    let f = clip.from + (clip.to - clip.from) * k / 8 + 2
                    let pts = CourtLandmark.required.map { l in
                        CameraModel.Correspondence(world: l.position, image: truth.project(Vec3(l.position.x, l.position.y, 0))!
                            + Vec2(rng.gauss(), rng.gauss()) * error)
                    }
                    guard let manual = try? CameraModel(points: pts, width: Double(c.width), height: Double(c.height)) else { continue }
                    // 相鄰數格平均，降低壓縮雜訊並淡化走動的人。
                    var mean = [UInt8](repeating: 0, count: c.width * c.height)
                    data.withUnsafeBytes { raw in
                        let b = raw.bindMemory(to: UInt8.self)
                        for i in mean.indices {
                            var sum = 0
                            for j in 0..<frames { sum += Int(b[min(f + j * 3, clip.to - 1) * size + i]) }
                            mean[i] = UInt8(sum / frames)
                        }
                    }
                    mean.withUnsafeBufferPointer { raw in
                        let y = raw.baseAddress!
                        guard let r = CourtLineRefiner(luma: y, stride: c.width, width: c.width, height: c.height).refine(manual, knownFocal: nil) else { failed += 1; return }
                        lines += r.matchedLines
                        let errors = checks.map { q -> Double in
                            let w = Vec3(q.x, q.y, 0)
                            return (r.camera.project(w)! - truth.project(w)!).length
                        }
                        for i in 0..<5 { axis[i] += (r.camera.project(Vec3(checks[i].x, checks[i].y, 0))! - truth.project(Vec3(checks[i].x, checks[i].y, 0))!).y }
                        let e = errors.max()!
                        worst.append(e)
                        if e > 3, frames == 9 { print("DETAIL \(f) \(errors.map { ($0 * 10).rounded() / 10 }) \(r.matchedLines) err \(r.camera.calibrationError)") }
                        if e < 1.5 { ok += 1 } else { bad += 1 }
                    }
                } }
                worst.sort()
                print("ROW 對點誤差 \(error)px、平均 \(frames) 格：貼準 \(ok)、貼錯 \(bad)、放棄 \(failed)；最大偏差中位 \(worst.isEmpty ? -1 : worst[worst.count / 2]) 九成 \(worst[worst.count * 9 / 10]) 垂直偏差 \(axis.map { (($0 / Double(max(ok + bad, 1))) * 100).rounded() / 100 }) 平均線數 \(Double(lines) / Double(max(ok + bad, 1)))")
            }
        }
    }

    /// 逐段執行偵測與追蹤，輸出每格的候選點、球、球員與事件。
    func testRun() throws {
        try withFootage { c, data, out in
            let camera = try self.court(c), size = c.width * c.height * 3 / 2
            let only = ProcessInfo.processInfo.environment["REAL_CLIP"].flatMap(Int.init)
            for (n, clip) in c.clips.enumerated() where only == nil || only == n {
                var rows: [[String: Any]] = [], events: [[String: Any]] = [], final: [Int: (Double, Vec2)] = [:]
                let detector = MotionBallDetector(width: c.width, height: c.height)
                detector.configure(camera: camera)
                var rules = MatchRules()
                rules.format = .doubles
                rules.serveOrder = clip.nearServes == false ? [2, 0, 3, 1] : [0, 2, 1, 3]
                var players = (0..<4).map { Player(id: $0, name: "\($0)", team: $0 < 2 ? .a : .b) }
                if c.practice == true {
                    rules.format = .singles; rules.system = .rally; rules.rally.pointsPerGame = 6
                    rules.serveAttempts = 4; rules.switchEnds = false
                    rules.serveOrder = clip.nearServes == false ? [1, 0] : [0, 1]
                    players = Player.defaults(for: .singles)
                }
                var match = try MatchEngine(rules: rules, players: players, nearTeam: .a)
                if clip.ad == true { _ = match.apply(.pointWon(.a)) }
                let session = MatchSession(camera: camera, match: match)
                var f = clip.from
                session.debugLog = { events.append(["f": f, "e": $0]) }
                while f < clip.to {
                    let t = Double(f - clip.from + 1) / c.fps * (clip.rate ?? 1)
                    if let b = c.people["\(f)"] {
                        session.updatePlayers(time: t, boxes: b.map { ImageRect(minX: $0[0], minY: $0[1], maxX: $0[2], maxY: $0[3]) })
                    }
                    let cs = data.withUnsafeBytes { raw -> [BallCandidate]? in
                        let y = raw.bindMemory(to: UInt8.self).baseAddress! + f * size
                        return detector.process(luma: y, lumaStride: c.width, chroma: y + c.width * c.height, chromaStride: c.width)
                    }
                    guard let cs else { f += 1; continue }
                    let e = session.process(time: t, candidates: cs)
                    if !e.isEmpty { events.append(["f": f, "s": "\(e)"]) }
                    // 確認後會回頭補上前幾格，因此另存最終路徑。
                    for (g, v) in final where v.0 > t - 0.6 { final[g] = nil }
                    for o in session.debugTracker.path where o.time > t - 0.6 {
                        final[clip.from + Int((o.time / (clip.rate ?? 1) * c.fps).rounded()) - 1] = (o.time, o.position)
                    }
                    let s = session.snapshot
                    var row: [String: Any] = ["f": f, "c": cs.map { [$0.position.x, $0.position.y, $0.score, Double($0.area)] },
                                              "p": s.players.map { [$0.box.minX, $0.box.minY, $0.box.maxX, $0.box.maxY, $0.side == .near ? 0 : 1] }]
                    if let b = s.ball, t - b.time < 0.001 { row["b"] = [b.position.x, b.position.y] }
                    if ProcessInfo.processInfo.environment["REAL_DEBUG"] != nil {
                        let k = session.debugTracker
                        row["t"] = k.tracks.map { [$0.obs.last!.position.x, $0.obs.last!.position.y, Double($0.obs.count), $0.evidence, $0.velocity.length, $0.travel, t - $0.lastTime] }
                        if let p = k.primary { row["m"] = [p.obs.last!.position.x, p.obs.last!.position.y, Double(p.obs.count), p.evidence, t - p.lastTime] }
                    }
                    rows.append(row)
                    f += 1
                }
                // 剪輯常在死球前就切走；補上幾秒空白讓「無人回擊」有機會成立。
                let end = Double(clip.to - clip.from + 1) / c.fps * (clip.rate ?? 1)
                for k in 0..<150 {
                    let e = session.process(time: end + Double(k) / 30, candidates: [])
                    if !e.isEmpty { events.append(["f": clip.to + k, "s": "\(e)"]) }
                }
                let j = try JSONSerialization.data(withJSONObject: ["rows": rows, "events": events, "path": Dictionary(uniqueKeysWithValues: final.map { ("\($0)", [$1.1.x, $1.1.y]) })])
                try j.write(to: URL(fileURLWithPath: "\(out)/clip\(n).json"))
                let mean = rows.reduce(0) { $0 + ($1["c"] as! [[Double]]).count } / max(rows.count, 1)
                print("ROW 片段 \(n)：候選平均 \(mean)，有球 \(rows.filter { $0["b"] != nil }.count)/\(rows.count) 格，事件 \(events.count)")
            }
        }
    }

    /// 長片分兩步：先偵測候選點並存檔，再單獨反覆執行追蹤與裁判。REAL_NV12 可以是管線。
    func testDetect() throws {
        let e = ProcessInfo.processInfo.environment
        guard let v = e["REAL_NV12"], let k = e["REAL_CONFIG"], let o = e["REAL_OUT"] else { throw XCTSkip("未提供影片") }
        let c = try JSONDecoder().decode(Config.self, from: Data(contentsOf: URL(fileURLWithPath: k)))
        let detector = MotionBallDetector(width: c.width, height: c.height)
        detector.configure(camera: try court(c))
        guard let file = fopen(v, "rb") else { return XCTFail("讀不到 \(v)") }
        defer { fclose(file) }
        var buffer = [UInt8](repeating: 0, count: c.width * c.height * 3 / 2), n = 0, text = "["
        while fread(&buffer, 1, buffer.count, file) == buffer.count {
            let cs = buffer.withUnsafeBufferPointer {
                detector.process(luma: $0.baseAddress!, lumaStride: c.width, chroma: $0.baseAddress! + c.width * c.height, chromaStride: c.width)
            }
            func f(_ x: Double) -> String { "\((x * 1000).rounded() / 1000)" }
            text += (n > 0 ? ",\n" : "") + (cs.map { "[" + $0.map { "[\(f($0.position.x)),\(f($0.position.y)),\($0.area),\(f($0.score)),\(f($0.streak?.x ?? 0)),\(f($0.streak?.y ?? 0))]" }.joined(separator: ",") + "]" } ?? "null")
            n += 1
        }
        try (text + "]").write(toFile: o, atomically: true, encoding: .utf8)
        print("ROW 偵測 \(n) 格")
    }

    /// REAL_CAND：testDetect 的輸出。REAL_OUT：結果檔。
    func testSession() throws {
        let e = ProcessInfo.processInfo.environment
        guard let v = e["REAL_CAND"], let k = e["REAL_CONFIG"], let o = e["REAL_OUT"] else { throw XCTSkip("未提供影片") }
        let c = try JSONDecoder().decode(Config.self, from: Data(contentsOf: URL(fileURLWithPath: k)))
        let frames = try JSONDecoder().decode([[[Double]]?].self, from: Data(contentsOf: URL(fileURLWithPath: v)))
        var rules = MatchRules()
        rules.format = .singles; rules.system = .rally; rules.rally.pointsPerGame = 6
        rules.serveAttempts = 4; rules.switchEnds = false
        rules.serveOrder = e["REAL_FIRST"] == "F" ? [1, 0] : [0, 1]
        let session = MatchSession(camera: try court(c), match: try MatchEngine(rules: rules, players: Player.defaults(for: .singles), nearTeam: .a))
        var events: [[String: Any]] = [], ball: [String: [Double]] = [:], f = 0
        session.debugLog = { events.append(["f": f, "e": $0]) }
        for row in frames {
            let t = Double(f + 1) / c.fps
            if let b = c.people["\(f)"] {
                session.updatePlayers(time: t, boxes: b.map { ImageRect(minX: $0[0], minY: $0[1], maxX: $0[2], maxY: $0[3]) })
            }
            if let row {
                let cs = row.map { BallCandidate(position: Vec2($0[0], $0[1]), area: Int($0[2]), score: $0[3], streak: $0[4] == 0 && $0[5] == 0 ? nil : Vec2($0[4], $0[5])) }
                let out = session.process(time: t, candidates: cs)
                if !out.isEmpty { events.append(["f": f, "s": "\(out)"]) }
                let s = session.snapshot
                if let b = s.ball, t - b.time < 0.001 { ball["\(f)"] = [b.position.x, b.position.y] }
            }
            f += 1
        }
        _ = session.finish()
        try JSONSerialization.data(withJSONObject: ["events": events, "ball": ball]).write(to: URL(fileURLWithPath: o))
        print("ROW \(f) 格，有球 \(ball.count)，比數 \(session.match.state)")
    }

    /// 一次評估多局：REAL_GAMES 為 JSON，每局含候選點、球場設定、先發方與標準答案。
    func testSequence() throws {
        struct Game: Decodable { var name: String, candidates: String, config: String, first: String, winners: String, serves: [Serve] }
        struct Serve: Decodable { var t: Double, o: String }
        guard let g = ProcessInfo.processInfo.environment["REAL_GAMES"] else { throw XCTSkip("未提供影片") }
        for game in try JSONDecoder().decode([Game].self, from: Data(contentsOf: URL(fileURLWithPath: g))) {
            let c = try JSONDecoder().decode(Config.self, from: Data(contentsOf: URL(fileURLWithPath: game.config)))
            let frames = try JSONDecoder().decode([[[Double]]?].self, from: Data(contentsOf: URL(fileURLWithPath: game.candidates)))
            var rules = MatchRules()
            rules.format = .singles; rules.system = .rally; rules.rally.pointsPerGame = 6
            rules.serveAttempts = 4; rules.switchEnds = false
            // REAL_RULES=default：模擬忘了改規則，仍是標準賽制。
            if ProcessInfo.processInfo.environment["REAL_RULES"] == "default" { rules = MatchRules(); rules.format = .singles }
            rules.serveOrder = game.first == "N" ? [0, 1] : [1, 0]
            var u = SequenceUmpire(camera: try court(c), match: try MatchEngine(rules: rules, players: Player.defaults(for: .singles), nearTeam: .a))
            var balls: [(ball: SequenceUmpire.Ball, live: ScoreDecoder.Verdict, at: Double, sure: Double)] = [], t = 0.0
            var warned = 0, shown = Set<Int>(), loose = Set<Int>(), delays: [Double] = []
            // REAL_DROP：模擬手機處理不及而隨機掉格的比例。
            let drop = Double(ProcessInfo.processInfo.environment["REAL_DROP"] ?? "0")!
            func collect(_ x: SequenceUmpire.Update) {
                for b in x.finished {
                    balls.append((b, u.decoder.best.steps.last { $0.id == b.serve.id }!.verdict, t, u.decoder.confidence(of: b.serve.id)))
                }
            }
            for (i, row) in frames.enumerated() {
                t = Double(i) / c.fps
                guard let row, Double.random(in: 0..<1) >= drop else { continue }
                defer {
                    if u.decoder.disagreesWithRules { warned += 1 }
                    for c in u.calls where !shown.contains(c.id) { shown.insert(c.id); delays.append(t - c.time) }
                    for c in u.looseCalls where !loose.contains(c.id) { loose.insert(c.id) }
                }
                collect(u.process(time: t, candidates: row.map { BallCandidate(position: Vec2($0[0], $0[1]), area: Int($0[2]), score: $0[3]) }))
            }
            collect(u.finish(time: t))
            func letter(_ v: ScoreDecoder.Verdict) -> String {
                switch v {
                case .replay: return "let"
                case .notServe: return "略"
                case .outcome(.fault): return "x"
                case .outcome(.point(let s)): return s == .near ? "N" : "F"
                }
            }
            var found = 0, live = 0, final = 0, sequence = ""
            var before = try MatchEngine(rules: rules, players: Player.defaults(for: .singles), nearTeam: .a)
            if case .setServer(let id)? = u.decoder.best.match.events.first { before.apply(.setServer(id)) }
            for s in u.decoder.best.steps {
                guard case .outcome(let o) = s.verdict else { continue }
                let n = before.state.pointsPlayed, team = before.servingTeam
                switch o {
                case .fault: before.apply(.fault)
                case .point(let side): before.apply(.pointWon(side == .near ? .a : .b))
                }
                if before.state.pointsPlayed > n { sequence += { if case .point(let side) = o { return side == .near ? "N" : "F" } else { return team == .a ? "F" : "N" } }() }
            }
            for (b, l, at, sure) in balls {
                let truth = game.serves.first { abs($0.t - b.serve.time) < 1.5 }?.o ?? "?"
                let end = letter(u.decoder.best.steps.last { $0.id == b.serve.id }?.verdict ?? .notServe)
                if truth != "?" { found += 1; live += letter(l) == truth ? 1 : 0; final += end == truth ? 1 : 0 }
                if ProcessInfo.processInfo.environment["REAL_VERBOSE"] != nil {
                    let r = b.reading, p = r.call?.position ?? Vec2(0, 0)
                    print(String(format: "ROW   %6.1f %@ 真%@ 當下%@ 最後%@ 把握%.2f 判決晚%.1f x%.2f 拍%d 末%@%.1f 網%.2f 內%.2f (%.1f,%.1f) f%.2f N%.2f F%.2f", b.serve.time, b.serve.side == .near ? "N" : "F", truth,
                                 letter(l), end, sure, at - (r.shots.last!.time), b.serve.x ?? 9, r.shots.count, r.shots.last!.by == .near ? "N" : "F", r.shots.last!.time, r.netProbability, r.call?.probabilityIn ?? -1, p.x, p.y, r.fault, r.nearWins, r.farWins))
                }
            }
            // 逐拍判定：被打回來的球應判界內；發球與最後一拍以標準答案核對。
            var tally = [String: [Int]]()
            func count(_ k: String, _ ok: Bool, _ guess: Bool) {
                var v = tally[k] ?? [0, 0, 0, 0]
                v[guess ? 2 : 0] += 1; if ok { v[guess ? 3 : 1] += 1 }
                tally[k] = v
            }
            for (b, _, _, _) in balls {
                guard let truth = game.serves.first(where: { abs($0.t - b.serve.time) < 1.5 })?.o else { continue }
                if let c = b.calls.first(where: \.isServe), truth != "let" { count("發球", (c.kind == .good) == (truth != "x"), c.isGuess) }
                if truth == "N" || truth == "F", b.reading.shots.count > 1, let c = b.calls.last, !c.isServe {
                    count("最後一拍", (c.kind == .good) == ((c.hitter == .near) == (truth == "N")), c.isGuess)
                }
            }
            print("ROW WARN \(game.name) 規則提醒佔 \(100 * warned / frames.count)%")
            print("ROW CALL \(game.name) 即時標出 \(shown.count) 拍，落地後中位 \(String(format: "%.2f", delays.sorted()[delays.count / 2])) 秒；未計分 \(loose.count) 拍")
            for (k, v) in tally.sorted(by: { $0.key < $1.key }) { print("ROW CALL \(game.name) \(k) 有把握 \(v[1])/\(v[0]) 推測 \(v[3])/\(v[2])") }
            let s = u.decoder.best.match.state
            print("ROW \(game.name) 比分 N\(s.games[0] > 0 || s.games[1] > 0 ? "\(sequence.filter { $0 == "N" }.count)" : "\(s.points[0])")-F\(sequence.filter { $0 == "F" }.count) 序列 \(sequence) 真 \(game.winners) \(sequence == game.winners ? "✓" : "✗") 發球 \(found)/\(game.serves.count) 多 \(balls.count - found) 當下對 \(live) 最後對 \(final)")
        }
    }

    /// 走完整的比賽流程，檢查每次發球在畫面上是否都有狀況與判定。
    func testServeStatus() throws {
        struct Game: Decodable { var name: String, candidates: String, config: String, first: String, serves: [Serve] }
        struct Serve: Decodable { var t: Double, o: String }
        guard let g = ProcessInfo.processInfo.environment["REAL_GAMES"] else { throw XCTSkip("未提供影片") }
        for game in try JSONDecoder().decode([Game].self, from: Data(contentsOf: URL(fileURLWithPath: g))) {
            let c = try JSONDecoder().decode(Config.self, from: Data(contentsOf: URL(fileURLWithPath: game.config)))
            let frames = try JSONDecoder().decode([[[Double]]?].self, from: Data(contentsOf: URL(fileURLWithPath: game.candidates)))
            var rules = MatchRules()
            rules.format = .singles; rules.system = .rally; rules.rally.pointsPerGame = 6
            rules.serveAttempts = 4; rules.switchEnds = false
            rules.serveOrder = game.first == "N" ? [0, 1] : [1, 0]
            let s = MatchSession(camera: try court(c), match: try MatchEngine(rules: rules, players: Player.defaults(for: .singles), nearTeam: .a))
            var flight = [Int: Double](), called = [Int: Double](), last = [Int: BallCall]()
            for (i, row) in frames.enumerated() {
                guard let row else { continue }
                let t = Double(i) / c.fps
                _ = s.process(time: t, candidates: row.map { BallCandidate(position: Vec2($0[0], $0[1]), area: Int($0[2]), score: $0[3]) })
                guard let v = s.snapshot.serve, let k = game.serves.lastIndex(where: { $0.t < t + 0.5 }), t < game.serves[k].t + 8 else { continue }
                if v.stage == .inFlight, flight[k] == nil { flight[k] = t - game.serves[k].t }
                if case .called(let x) = v.stage, x.time > game.serves[k].t - 1 {
                    if called[k] == nil { called[k] = t - game.serves[k].t }
                    last[k] = x
                }
            }
            let right = last.filter { ($0.value.kind == .good) == (game.serves[$0.key].o != "x") }.count
            let delay = called.values.sorted()
            for k in game.serves.indices where called[k] == nil {
                print("ROW 未顯示 \(game.name) 第 \(k + 1) 次 \(game.serves[k].t) 秒，答案 \(game.serves[k].o)，下一次 \(k + 1 < game.serves.count ? String(game.serves[k + 1].t) : "無")，發球中 \(flight[k].map { String(format: "%.1f", $0) } ?? "無")")
            }
            print("ROW 發球狀況 \(game.name) 共 \(game.serves.count)，顯示判定 \(called.count)，中位 \(String(format: "%.1f", delay[delay.count / 2])) 秒，判對 \(right)")
        }
    }

    func court(_ c: Config) throws -> CameraModel {
        // REAL_JITTER：模擬只用四個點、手動拖曳有誤差的校正（像素）。
        let e = ProcessInfo.processInfo.environment
        if let j = e["REAL_JITTER"].flatMap(Double.init) {
            var rng = SeededRandom(UInt64(e["REAL_SEED"] ?? "1")!)
            let pts = CourtLandmark.required.compactMap { m in
                c.landmarks[m.rawValue].map { CameraModel.Correspondence(world: m.position, image: Vec2($0[0], $0[1]) + Vec2(rng.gauss(), rng.gauss()) * j) }
            }
            let cam = try CameraModel(points: pts, width: Double(c.width), height: Double(c.height), knownFocal: e["REAL_FOCAL"].flatMap(Double.init), pointSigma: 2)
            print(String(format: "ROW 相機 高 %.2f 後 %.2f 焦距 %.0f", cam.position.z, -cam.position.y - Court.halfLength, cam.focal))
            return cam
        }
        let pts = c.landmarks.map { CameraModel.Correspondence(world: CourtLandmark(rawValue: $0)!.position, image: Vec2($1[0], $1[1])) }
        return try CameraModel(points: pts, width: Double(c.width), height: Double(c.height), pointSigma: 0.3)
    }

    func withFootage(_ body: (Config, Data, String) throws -> Void) throws {
        let e = ProcessInfo.processInfo.environment
        guard let v = e["REAL_NV12"], let k = e["REAL_CONFIG"], let o = e["REAL_OUT"] else { throw XCTSkip("未提供影片") }
        try body(JSONDecoder().decode(Config.self, from: Data(contentsOf: URL(fileURLWithPath: k))),
                 Data(contentsOf: URL(fileURLWithPath: v), options: .alwaysMapped), o)
    }
}
