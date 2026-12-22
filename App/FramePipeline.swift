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
    private var visionBusy = false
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
        if UserDefaults.standard.string(forKey: "demoVariant") == "bgra", let s = bgraCopy(frame) { enqueueForDisplay(s) } else {
            enqueueForDisplay(frame.sampleBuffer)
        }
        diagnosis = "surface=\(CVPixelBufferGetIOSurface(frame.pixelBuffer) != nil) status=\(displayLayer.status.rawValue) ready=\(displayLayer.isReadyForMoreMediaData) error=\(String(describing: displayLayer.error)) bounds=\(displayLayer.bounds)"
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
            } ?? []
            let events = session.process(time: frame.time, candidates: candidates)
            recorder?.append(frame.sampleBuffer, holdFrom: session.log.holdStart)
            forwardClipRequests(session)
            runVisionIfNeeded(frame, camera: session.camera)
            publish(events: events, force: !events.isEmpty, time: frame.time)
        }
    }

    private func forwardClipRequests(_ session: MatchSession) {
        for r in session.takeClipRequests() { recorder?.request(r) }
    }

    var diagnosis = ""
    private func bgraCopy(_ f: VideoFrame) -> CMSampleBuffer? {
        var pb: CVPixelBuffer?
        CVPixelBufferCreate(nil, CVPixelBufferGetWidth(f.pixelBuffer), CVPixelBufferGetHeight(f.pixelBuffer), kCVPixelFormatType_32BGRA,
                            [kCVPixelBufferIOSurfacePropertiesKey as String: [String: Any]()] as CFDictionary, &pb)
        guard let pb else { return nil }
        ciContext.render(CIImage(cvPixelBuffer: f.pixelBuffer), to: pb)
        guard let format = try? CMVideoFormatDescription(imageBuffer: pb) else { return nil }
        let timing = CMSampleTimingInfo(duration: .invalid, presentationTimeStamp: CMTime(seconds: f.time, preferredTimescale: 600), decodeTimeStamp: .invalid)
        return try? CMSampleBuffer(imageBuffer: pb, formatDescription: format, sampleTiming: timing)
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

    // MARK: 球員與機位監控（約每秒 10 次，另一個佇列）

    private func runVisionIfNeeded(_ frame: VideoFrame, camera: CameraModel) {
        guard !visionBusy, frame.time - lastVision > 0.095 else { return }
        visionBusy = true
        lastVision = frame.time
        let checkDrift = monitorsDrift && frame.time - lastDriftCheck > 5
        if checkDrift { lastDriftCheck = frame.time }
        let pixels = frame.pixelBuffer, time = frame.time
        visionQueue.async {
            #if DEBUG
            let boxes = Demo.current?.people(at: time) ?? Self.detectPeople(pixels, camera: camera)
            #else
            let boxes = Self.detectPeople(pixels, camera: camera)
            #endif
            let moved = checkDrift ? self.hasMoved(pixels, camera) : nil
            self.queue.async {
                self.visionBusy = false
                self.session?.updatePlayers(time: time, boxes: boxes)
                if let moved { self.recordDrift(moved) }
            }
        }
    }

    /// 遠端球員在整張畫面中太小，因此另外裁切遠端半場再偵測一次。
    private static func detectPeople(_ pb: CVPixelBuffer, camera: CameraModel) -> [ImageRect] {
        let full = CIImage(cvPixelBuffer: pb)
        let height = full.extent.height
        var regions = [full.extent]
        let corners = [-Court.doublesHalfWidth - 3, Court.doublesHalfWidth + 3].flatMap { x in
            [camera.project(Vec3(x, 0, 0)), camera.project(Vec3(x, Court.halfLength + 5, 2.6)), camera.project(Vec3(x, Court.halfLength + 5, 0))]
        }.compactMap { $0 }
        if let x0 = corners.map(\.x).min(), let x1 = corners.map(\.x).max(),
           let y0 = corners.map(\.y).min(), let y1 = corners.map(\.y).max() {
            // CIImage 以左下為原點。
            let r = CGRect(x: x0, y: height - y1, width: x1 - x0, height: y1 - y0).integral.intersection(full.extent)
            if !r.isNull, r.width > 64, r.height > 64 { regions.append(r) }
        }
        return regions.flatMap { r -> [ImageRect] in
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
