import AVFoundation
import CoreImage
import TennisCore
import Vision

/// 校正用的靜止畫面。
struct StillFrame {
    var image: CGImage
    var luma: [UInt8]
    var width: Int
    var height: Int
    var focal: Double?
}

/// 每格影像的處理中心。所有比賽狀態只在 `queue` 上存取。
final class FramePipeline: @unchecked Sendable {
    var onSnapshot: ((SessionSnapshot, [SessionEvent]) -> Void)?
    /// 手機疑似被碰動，需要重新校正。
    var onCameraMoved: (() -> Void)?
    /// 用於顯示的畫面。
    let displayLayer = AVSampleBufferDisplayLayer()

    /// 錄下每一球供回放；匯入的影片本來就有檔案，不需要。
    private let recorder: ClipRecorder?
    private let queue = DispatchQueue(label: "pipeline", qos: .userInteractive)
    private let visionQueue = DispatchQueue(label: "vision", qos: .userInitiated)
    private let ciContext = CIContext()
    private var detector: MotionBallDetector?
    private var session: MatchSession?
    private var stillRequest: ((StillFrame?) -> Void)?
    private var latest: VideoFrame?
    private let poseQueue = DispatchQueue(label: "pose", qos: .userInitiated)
    private var visionBusy = false
    private var poseBusy = false
    private var lastPose = 0.0
    private var searchesFar = false
    private var lastVision = 0.0
    private var lastPublish = 0.0
    private var lastDriftCheck = 0.0
    private var driftStrikes = 0
    private var monitorsDrift = false
    private var focal: Double?

    init(recorder: ClipRecorder?) { self.recorder = recorder }

    // MARK: 控制

    func begin(camera: CameraModel, match: MatchEngine, log: RallyLog, config: Referee.Config, snapped: Bool) {
        queue.async {
            let d = MotionBallDetector(width: Int(camera.width), height: Int(camera.height))
            d.configure(camera: camera)
            self.detector = d
            self.session = MatchSession(camera: camera, match: match, config: config, log: log)
            // 只有自動貼線成功過，才有基準判斷手機是否移動。
            self.monitorsDrift = snapped
            self.driftStrikes = 0
            self.publish(events: [], force: true)
        }
    }

    /// 暫停辨識（重新校正時），並交回目前比賽狀態。
    func suspend() async -> (match: MatchEngine, log: RallyLog)? {
        await withCheckedContinuation { c in
            queue.async {
                self.session?.discardRally()
                let m = self.session.map { (match: $0.match, log: $0.log) }
                self.recorder?.interrupt()
                self.session = nil
                self.detector = nil
                c.resume(returning: m)
            }
        }
    }

    /// 影片播完：把最後一球判讀完。
    func finish() {
        queue.async {
            guard let s = self.session else { return }
            let events = s.finish()
            self.forwardClipRequests(s)
            self.publish(events: events, force: true)
        }
    }

    func perform(_ action: @escaping (MatchSession) -> SessionEvent?) {
        queue.async {
            guard let s = self.session else { return }
            let e = action(s)
            self.forwardClipRequests(s)
            self.publish(events: e.map { [$0] } ?? [], force: true)
        }
    }

    /// 取得目前畫面供校正。
    func still() async -> StillFrame? {
        await withCheckedContinuation { c in
            queue.async {
                if let f = self.latest { c.resume(returning: self.makeStill(f)) }
                else { self.stillRequest = { c.resume(returning: $0) } }
            }
        }
    }

    // MARK: 影格

    /// 由來源的影格佇列呼叫；同步執行，處理不及時由相機自動丟格。
    func consume(_ frame: VideoFrame) {
        enqueueForDisplay(frame.sampleBuffer)
        queue.sync {
            latest = frame
            focal = frame.focal ?? focal
            if let request = stillRequest {
                stillRequest = nil
                request(makeStill(frame))
            }
            guard let detector, let session else { return }
            let candidates = withPlanes(frame.pixelBuffer) { y, ys, c, cs in
                detector.process(luma: y, lumaStride: ys, chroma: c, chromaStride: cs)
            } ?? nil
            // nil 是影片轉檔補上的重複格，沒有新資訊。
            let events = candidates.map { session.process(time: frame.time, candidates: $0) } ?? []
            recorder?.append(frame.sampleBuffer, holdFrom: session.log.holdStart)
            forwardClipRequests(session)
            runVisionIfNeeded(frame, camera: session.camera)
            runPoseIfNeeded(frame, session)
            publish(events: events, force: !events.isEmpty, time: frame.time)
        }
    }

    private func forwardClipRequests(_ session: MatchSession) {
        for r in session.takeClipRequests() { recorder?.request(r) }
    }

    private func enqueueForDisplay(_ sample: CMSampleBuffer) {
        // 收到就顯示，不依時間戳排程。
        if let list = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: true), CFArrayGetCount(list) > 0 {
            let dict = unsafeBitCast(CFArrayGetValueAtIndex(list, 0), to: CFMutableDictionary.self)
            CFDictionarySetValue(dict, Unmanaged.passUnretained(kCMSampleAttachmentKey_DisplayImmediately).toOpaque(),
                                 Unmanaged.passUnretained(kCFBooleanTrue).toOpaque())
        }
        if displayLayer.status == .failed { displayLayer.flush() }
        if displayLayer.isReadyForMoreMediaData { displayLayer.enqueue(sample) }
    }

    private func publish(events: [SessionEvent], force: Bool, time: Double = 0) {
        guard let session, force || time - lastPublish > 1.0 / 31 else { return }
        if time > 0 { lastPublish = time }
        onSnapshot?(session.snapshot, events)
    }

    private func withPlanes<T>(_ pb: CVPixelBuffer, _ body: (UnsafePointer<UInt8>, Int, UnsafePointer<UInt8>, Int) -> T) -> T? {
        CVPixelBufferLockBaseAddress(pb, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(pb, .readOnly) }
        guard CVPixelBufferGetPlaneCount(pb) == 2,
              let y = CVPixelBufferGetBaseAddressOfPlane(pb, 0), let c = CVPixelBufferGetBaseAddressOfPlane(pb, 1) else { return nil }
        return body(y.assumingMemoryBound(to: UInt8.self), CVPixelBufferGetBytesPerRowOfPlane(pb, 0),
                    c.assumingMemoryBound(to: UInt8.self), CVPixelBufferGetBytesPerRowOfPlane(pb, 1))
    }

    private func makeStill(_ frame: VideoFrame) -> StillFrame? {
        let pb = frame.pixelBuffer
        let w = CVPixelBufferGetWidth(pb), h = CVPixelBufferGetHeight(pb)
        let ci = CIImage(cvPixelBuffer: pb)
        guard let image = ciContext.createCGImage(ci, from: ci.extent),
              let luma = withPlanes(pb, { y, stride, _, _ -> [UInt8] in
                  var out = [UInt8](repeating: 0, count: w * h)
                  out.withUnsafeMutableBufferPointer { o in
                      for row in 0..<h { (o.baseAddress! + row * w).update(from: y + row * stride, count: w) }
                  }
                  return out
              }) else { return nil }
        return StillFrame(image: image, luma: luma, width: w, height: h, focal: frame.focal ?? focal)
    }

    // MARK: 球員與機位監控（約每秒 10 次，近端與遠端輪流，另一個佇列）

    private func runVisionIfNeeded(_ frame: VideoFrame, camera: CameraModel) {
        guard !visionBusy, frame.time - lastVision > 0.095 else { return }
        visionBusy = true
        lastVision = frame.time
        searchesFar.toggle()
        let far = searchesFar
        let checkDrift = monitorsDrift && frame.time - lastDriftCheck > 5
        if checkDrift { lastDriftCheck = frame.time }
        let pixels = frame.pixelBuffer, time = frame.time
        visionQueue.async {
            #if DEBUG
            let boxes = Demo.current?.people(at: time) ?? Self.detectPeople(pixels, camera: camera, far: far)
            #else
            let boxes = Self.detectPeople(pixels, camera: camera, far: far)
            #endif
            let moved = checkDrift ? self.hasMoved(pixels, camera) : nil
            self.queue.async {
                self.visionBusy = false
                self.session?.updatePlayers(time: time, boxes: boxes)
                if let moved { self.recordDrift(moved) }
            }
        }
    }

    /// 近端球員的姿勢，用來認出拋球與揮拍。發球動作很快，每秒至少要看約 15 次；低於 10 次就會漏。
    private func runPoseIfNeeded(_ frame: VideoFrame, _ session: MatchSession) {
        guard !poseBusy, frame.time - lastPose > 0.06, let player = session.poseSubject else { return }
        poseBusy = true
        lastPose = frame.time
        let pixels = frame.pixelBuffer, time = frame.time
        poseQueue.async {
            let pose = Self.detectPose(pixels, box: player.box, time: time)
            self.queue.async {
                self.poseBusy = false
                if let pose { self.session?.updatePose(pose, of: player) }
            }
        }
    }

    private static func detectPose(_ pb: CVPixelBuffer, box b: ImageRect, time: Double) -> BodyPose? {
        let full = CIImage(cvPixelBuffer: pb)
        let height = full.extent.height
        // 往上多留一些，高舉的手與球拍才不會被切掉。
        let size = CGFloat(1.9 * b.height), left = CGFloat((b.minX + b.maxX) / 2) - size / 2
        let bottom = height - CGFloat(b.maxY + 0.15 * b.height)
        let r = CGRect(x: left, y: bottom, width: size, height: size).integral.intersection(full.extent)
        guard !r.isNull, r.width > 64, r.height > 64 else { return nil }
        let request = VNDetectHumanBodyPoseRequest()
        let crop = full.cropped(to: r).transformed(by: CGAffineTransform(translationX: -r.minX, y: -r.minY))
        try? VNImageRequestHandler(ciImage: crop, options: [:]).perform([request])

        let center = Vec2((b.minX + b.maxX) / 2, b.minY + 0.25 * b.height)
        let found = (request.results ?? []).compactMap { o -> BodyPose? in
            guard let points = try? o.recognizedPoints(.all) else { return nil }
            func at(_ n: VNHumanBodyPoseObservation.JointName, _ confidence: Float) -> Vec2? {
                guard let p = points[n], p.confidence > confidence else { return nil }
                return Vec2(r.minX + p.location.x * r.width, height - (r.minY + p.location.y * r.height))
            }
            func middle(_ a: Vec2?, _ b: Vec2?) -> Vec2? {
                guard let a, let b else { return a ?? b }
                return (a + b) * 0.5
            }
            guard let shoulder = middle(at(.leftShoulder, 0.2), at(.rightShoulder, 0.2)) ?? at(.neck, 0.2) else { return nil }
            return BodyPose(time: time, shoulder: shoulder, hip: middle(at(.leftHip, 0.2), at(.rightHip, 0.2)) ?? at(.root, 0.2),
                            left: .init(elbow: at(.leftElbow, 0.2), wrist: at(.leftWrist, 0.2)),
                            right: .init(elbow: at(.rightElbow, 0.2), wrist: at(.rightWrist, 0.2)))
        }
        // 畫面裡可能還有別人，取最靠近目標球員的；離太遠就不是同一人。
        return found.min { ($0.shoulder - center).length < ($1.shoulder - center).length }
            .flatMap { ($0.shoulder - center).length < 0.5 * b.height ? $0 : nil }
    }

    /// 遠端球員在整張畫面中太小，因此與近端分開、輪流偵測。
    private static func detectPeople(_ pb: CVPixelBuffer, camera: CameraModel, far: Bool) -> [ImageRect] {
        let full = CIImage(cvPixelBuffer: pb)
        let height = full.extent.height
        return PlayerSearch.tiles(camera: camera, far: far).flatMap { t -> [ImageRect] in
            // CIImage 以左下為原點。
            let r = CGRect(x: t.minX, y: height - t.maxY, width: t.width, height: t.height).integral.intersection(full.extent)
            guard !r.isNull, r.width > 32, r.height > 32 else { return [] }
            let request = VNDetectHumanRectanglesRequest()
            request.upperBodyOnly = false
            let crop = full.cropped(to: r).transformed(by: CGAffineTransform(translationX: -r.minX, y: -r.minY))
            try? VNImageRequestHandler(ciImage: crop, options: [:]).perform([request])
            return (request.results ?? []).filter { $0.confidence > 0.4 }.map { o in
                let b = o.boundingBox
                let left = r.minX + b.minX * r.width, right = r.minX + b.maxX * r.width
                let top = height - (r.minY + b.maxY * r.height), bottom = height - (r.minY + b.minY * r.height)
                return ImageRect(minX: left, minY: top, maxX: right, maxY: bottom)
            }
        }
    }

    /// 重新貼線並與目前校正比較；nil 表示這一格無法判斷。
    private func hasMoved(_ pb: CVPixelBuffer, _ camera: CameraModel) -> Bool? {
        withPlanes(pb) { y, stride, _, _ -> Bool? in
            let refiner = CourtLineRefiner(luma: y, stride: stride, width: Int(camera.width), height: Int(camera.height))
            guard let now = refiner.refine(camera, knownFocal: camera.focal)?.camera else { return true }
            let limit = 3 * camera.width / 1920
            return CourtLandmark.required.contains { m in
                let p = Vec3(m.position.x, m.position.y, 0)
                guard let a = camera.project(p), let b = now.project(p) else { return false }
                return (a - b).length > limit
            }
        } ?? nil
    }

    /// 連續三次（約 15 秒）都對不上才提醒，避免球員短暫擋住線造成誤報。
    private func recordDrift(_ moved: Bool) {
        driftStrikes = moved ? driftStrikes + 1 : 0
        if driftStrikes == 3 { onCameraMoved?() }
    }
}
