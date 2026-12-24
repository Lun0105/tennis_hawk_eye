import AVFoundation
import CoreMedia
import QuartzCore
import TennisCore

/// 一格影像。
struct VideoFrame {
    var sampleBuffer: CMSampleBuffer
    var pixelBuffer: CVPixelBuffer
    /// 秒
    var time: Double
    /// 相機回報的焦距（像素）；匯入影片為 nil。
    var focal: Double?
}

struct SourceInfo {
    var width: Int
    var height: Int
    var fps: Double
}

enum SourceError: LocalizedError {
    case cameraDenied, cameraUnavailable, portraitVideo, unreadableVideo

    var errorDescription: String? {
        switch self {
        case .cameraDenied: return "尚未允許使用相機。請到「設定 › 隱私權與安全性 › 相機」開啟。"
        case .cameraUnavailable: return "這台裝置沒有可用的後置鏡頭。模擬器請改用「匯入影片」。"
        case .portraitVideo: return "這是直式影片。請用手機橫向、固定機位拍攝整座球場。"
        case .unreadableVideo: return "無法讀取這部影片。"
        }
    }
}

/// 影格來源：相機或影片檔，之後的處理完全相同。
protocol FrameSource: AnyObject {
    /// 在背景佇列呼叫。
    var onFrame: ((VideoFrame) -> Void)? { get set }
    var onFinish: (() -> Void)? { get set }
    func start() async throws -> SourceInfo
    func stop()
    /// 開始校正：影片停住，相機恢復自動對焦。
    func beginCalibration()
    /// 校正完成：影片續播，相機鎖定對焦，避免焦距變動使校正失準。
    func endCalibration()
    /// 看回放時暫停；相機不受影響，比賽照常進行。
    func setPaused(_ paused: Bool)
}

final class CameraSource: NSObject, FrameSource, AVCaptureVideoDataOutputSampleBufferDelegate, @unchecked Sendable {
    var onFrame: ((VideoFrame) -> Void)?
    var onFinish: (() -> Void)?

    private let session = AVCaptureSession()
    private let output = AVCaptureVideoDataOutput()
    private let sessionQueue = DispatchQueue(label: "camera.session")
    private let frameQueue = DispatchQueue(label: "camera.frames", qos: .userInteractive)
    private var device: AVCaptureDevice?
    private var fallbackFocal: Double?
    private var usesFrameFocal = true
    private let resolution: MatchSetup.Resolution
    private let lens: MatchSetup.Lens

    init(resolution: MatchSetup.Resolution, lens: MatchSetup.Lens) {
        self.resolution = resolution
        self.lens = lens
    }

    func start() async throws -> SourceInfo {
        guard await AVCaptureDevice.requestAccess(for: .video) else { throw SourceError.cameraDenied }
        return try await withCheckedThrowingContinuation { continuation in
            sessionQueue.async {
                do { continuation.resume(returning: try self.configure()) } catch { continuation.resume(throwing: error) }
            }
        }
    }

    private func configure() throws -> SourceInfo {
        let preferred: AVCaptureDevice.DeviceType = lens != .wide ? .builtInUltraWideCamera : .builtInWideAngleCamera
        guard let device = AVCaptureDevice.default(preferred, for: .video, position: .back)
                ?? AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: .back),
              let choice = Self.bestFormat(device, height: resolution == .uhd ? 2160 : 1080)
        else { throw SourceError.cameraUnavailable }

        session.beginConfiguration()
        session.sessionPreset = .inputPriority
        session.automaticallyConfiguresApplicationAudioSession = false
        let input = try AVCaptureDeviceInput(device: device)
        guard session.canAddInput(input), session.canAddOutput(output) else { throw SourceError.cameraUnavailable }
        session.addInput(input)
        session.addOutput(output)
        output.videoSettings = [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarFullRange]
        output.alwaysDiscardsLateVideoFrames = true
        output.setSampleBufferDelegate(self, queue: frameQueue)
        if let c = output.connection(with: .video) {
            // 比賽畫面固定為 landscapeRight，等於後鏡頭感光元件的原生方向，不需旋轉。
            if c.isVideoRotationAngleSupported(0) { c.videoRotationAngle = 0 }
            // 防手震會移動畫面，讓校正失效。
            if c.isVideoStabilizationSupported { c.preferredVideoStabilizationMode = .off }
            if c.isCameraIntrinsicMatrixDeliverySupported { c.isCameraIntrinsicMatrixDeliveryEnabled = true }
        }
        session.commitConfiguration()

        try device.lockForConfiguration()
        device.activeFormat = choice.format
        let duration = CMTime(value: 1, timescale: CMTimeScale(choice.fps))
        device.activeVideoMinFrameDuration = duration
        device.activeVideoMaxFrameDuration = duration
        // 上限只在光線不足時才會用到，白天的曝光本來就更短。原本限制在 1/500 秒，夜間球場會太暗、雜訊太多而看不到球；
        // 1/120 秒也剛好是 60Hz 燈光閃爍的一個週期，畫面不會忽明忽暗。
        let limit = CMTime(value: 1, timescale: 120)
        if limit > choice.format.minExposureDuration, limit < choice.format.maxExposureDuration {
            device.activeMaxExposureDuration = limit
        }
        if device.isFocusModeSupported(.continuousAutoFocus) { device.focusMode = .continuousAutoFocus }
        if device.isExposureModeSupported(.continuousAutoExposure) { device.exposureMode = .continuousAutoExposure }
        device.unlockForConfiguration()
        self.device = device

        let size = CMVideoFormatDescriptionGetDimensions(choice.format.formatDescription)
        // 超廣角預設會校正變形，視角也跟著改變。
        let fov = Double(device.isGeometricDistortionCorrectionEnabled ? choice.format.geometricDistortionCorrectedVideoFieldOfView
                                                                       : choice.format.videoFieldOfView)
        if fov > 1 {
            var focal = Double(size.width) / 2 / tan(fov / 2 * .pi / 180)
            if let target = lens.fieldOfView, device.deviceType == .builtInUltraWideCamera {
                focal *= try zoom(device, from: focal, to: Double(size.width) / 2 / tan(target / 2 * .pi / 180))
            }
            fallbackFocal = focal
        }
        session.startRunning()
        return SourceInfo(width: Int(size.width), height: Int(size.height), fps: choice.fps)
    }

    /// 放大到指定焦距，回傳實際倍率。放大後改用推算的焦距，不採用影格附帶的數值。
    private func zoom(_ device: AVCaptureDevice, from focal: Double, to target: Double) throws -> Double {
        let factor = min(max(target / focal, 1), Double(device.activeFormat.videoMaxZoomFactor))
        try device.lockForConfiguration()
        device.videoZoomFactor = CGFloat(factor)
        device.unlockForConfiguration()
        usesFrameFocal = false
        return factor
    }

    /// 優先 60fps；同幀率下選不超過目標解析度的最大尺寸。
    private static func bestFormat(_ device: AVCaptureDevice, height: Int32) -> (format: AVCaptureDevice.Format, fps: Double)? {
        let options = device.formats.compactMap { f -> (format: AVCaptureDevice.Format, fps: Double, height: Int32)? in
            let d = CMVideoFormatDescriptionGetDimensions(f.formatDescription)
            guard CMFormatDescriptionGetMediaSubType(f.formatDescription) == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange,
                  Int(d.width) * 9 == Int(d.height) * 16, d.height <= height, d.height >= 720 else { return nil }
            let top = f.videoSupportedFrameRateRanges.map(\.maxFrameRate).max() ?? 0
            guard top >= 30 else { return nil }
            return (f, top >= 60 ? 60 : 30, d.height)
        }
        let best = options.max { ($0.fps, $0.height, $0.format.isVideoBinned ? 0 : 1) < ($1.fps, $1.height, $1.format.isVideoBinned ? 0 : 1) }
        return best.map { ($0.format, $0.fps) }
    }

    func setPaused(_ paused: Bool) {}
    func beginCalibration() { setFocus(.continuousAutoFocus, .continuousAutoWhiteBalance) }
    func endCalibration() { setFocus(.locked, .locked) }

    private func setFocus(_ focus: AVCaptureDevice.FocusMode, _ balance: AVCaptureDevice.WhiteBalanceMode) {
        sessionQueue.async {
            guard let device = self.device, (try? device.lockForConfiguration()) != nil else { return }
            if device.isFocusModeSupported(focus) { device.focusMode = focus }
            if device.isWhiteBalanceModeSupported(balance) { device.whiteBalanceMode = balance }
            device.unlockForConfiguration()
        }
    }

    func stop() {
        onFrame = nil
        sessionQueue.async { if self.session.isRunning { self.session.stopRunning() } }
    }

    func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection) {
        guard let pixels = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        var focal = fallbackFocal
        if usesFrameFocal, let data = CMGetAttachment(sampleBuffer, key: kCMSampleBufferAttachmentKey_CameraIntrinsicMatrix,
                                      attachmentModeOut: nil) as? Data,
           data.count >= MemoryLayout<Float>.size {
            // 3×3 內部參數矩陣（matrix_float3x3）的第一個元素就是 fx。
            let fx = data.withUnsafeBytes { $0.loadUnaligned(as: Float.self) }
            if fx > 100 { focal = Double(fx) }
        }
        onFrame?(VideoFrame(sampleBuffer: sampleBuffer, pixelBuffer: pixels,
                            time: CMSampleBufferGetPresentationTimeStamp(sampleBuffer).seconds, focal: focal))
    }
}

/// 以原速播放影片檔並逐格輸出。
final class VideoFileSource: FrameSource, @unchecked Sendable {
    var onFrame: ((VideoFrame) -> Void)?
    var onFinish: (() -> Void)?
    private let url: URL
    private let queue = DispatchQueue(label: "video.frames", qos: .userInteractive)
    private let lock = NSLock()
    private var stopped = false
    /// 影格時間與檔案時間的差；從 1 秒起算，確保第一格大於初始值 0。
    static let offset = 1.0
    private var paused = true
    private var reader: AVAssetReader?
    private var output: AVAssetReaderVideoCompositionOutput?

    init(url: URL) { self.url = url }

    func start() async throws -> SourceInfo {
        let asset = AVURLAsset(url: url)
        guard let track = try await asset.loadTracks(withMediaType: .video).first else { throw SourceError.unreadableVideo }
        // 套用拍攝方向；橫向左右兩種握法都會轉正。
        let composition = try await AVMutableVideoComposition.videoComposition(withPropertiesOf: asset)
        // iPhone 預設錄 HDR；統一轉成一般色域，亮度與顏色門檻才會和相機一致。
        composition.colorPrimaries = AVVideoColorPrimaries_ITU_R_709_2
        composition.colorTransferFunction = AVVideoTransferFunction_ITU_R_709_2
        composition.colorYCbCrMatrix = AVVideoYCbCrMatrix_ITU_R_709_2
        let size = composition.renderSize
        guard size.width > size.height else { throw SourceError.portraitVideo }
        let rate = Double(try await track.load(.nominalFrameRate))

        let reader = try AVAssetReader(asset: asset)
        let output = AVAssetReaderVideoCompositionOutput(
            videoTracks: [track],
            // 顯示層只能畫出以 IOSurface 儲存的影格；沒有指定時，比賽畫面會是全黑的。
            videoSettings: [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarFullRange,
                            kCVPixelBufferIOSurfacePropertiesKey as String: [String: Any]()])
        output.videoComposition = composition
        output.alwaysCopiesSampleData = false
        guard reader.canAdd(output) else { throw SourceError.unreadableVideo }
        reader.add(output)
        guard reader.startReading() else { throw SourceError.unreadableVideo }
        self.reader = reader
        self.output = output
        queue.async { self.run() }
        return SourceInfo(width: Int(size.width), height: Int(size.height), fps: rate)
    }

    func beginCalibration() { setPaused(true) }
    func endCalibration() { setPaused(false) }
    func setPaused(_ p: Bool) { lock.withLock { paused = p } }

    func stop() {
        onFrame = nil
        lock.withLock { stopped = true }
    }

    private func run() {
        var origin: (wall: Double, media: Double)?
        var first = true
        while let sample = output?.copyNextSampleBuffer() {
            guard let pixels = CMSampleBufferGetImageBuffer(sample) else { continue }
            let time = CMSampleBufferGetPresentationTimeStamp(sample).seconds
            if !first {
                // 校正期間停在目前這一格。
                while lock.withLock({ paused && !stopped }) { Thread.sleep(forTimeInterval: 0.03) }
                let wall = CACurrentMediaTime()
                if let o = origin {
                    let wait = (time - o.media) - (wall - o.wall)
                    if wait > 0 { Thread.sleep(forTimeInterval: wait) } else if wait < -0.5 { origin = (wall, time) }
                } else {
                    origin = (wall, time)
                }
            }
            if lock.withLock({ stopped }) { reader?.cancelReading(); return }
            first = false
            onFrame?(VideoFrame(sampleBuffer: sample, pixelBuffer: pixels, time: time + Self.offset, focal: nil))
        }
        onFinish?()
    }
}
