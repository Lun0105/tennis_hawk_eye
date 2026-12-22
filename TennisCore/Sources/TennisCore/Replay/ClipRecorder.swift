#if canImport(AVFoundation)
import AVFoundation
import UniformTypeIdentifiers

/// 一球的影片。影格時間 = 檔案時間 + offset。
public struct RallyClip: Equatable, Sendable {
    public var url: URL
    public var offset: Double
    public init(url: URL, offset: Double) { self.url = url; self.offset = offset }
}

/// 持續壓縮畫面，但只把有打球的片段存成檔案。
///
/// 編碼器輸出約一秒一段的資料，最近十幾秒留在記憶體。偵測到發球時球早已拋出，
/// 有這段緩衝才能從發球前開始回放。
public final class ClipRecorder: NSObject, AVAssetWriterDelegate, @unchecked Sendable {
    public struct Config: Sendable {
        public var codec = AVVideoCodecType.hevc
        public var maxWidth = 1920
        public var bitRate = 8_000_000
        public var frameRate = 60.0
        /// 所有片段的總容量上限，超過時刪除最舊的。
        public var storageLimit = 3_000_000_000
        public init() {}
    }

    private struct Segment { var data: Data, start: Double, end: Double }

    /// 片段完成；失敗或影像已不存在時為 nil。在背景佇列呼叫。
    public var onClip: (@Sendable (Int, RallyClip?) -> Void)?
    /// 空間不足而刪除的片段。
    public var onEvict: (@Sendable (Int) -> Void)?

    /// 平時保留的秒數，以及單一回合最多保留的秒數（控制記憶體用量）。
    private static let idleWindow = 16.0, longestRally = 75.0

    private let config: Config
    private let directory: URL
    private let queue = DispatchQueue(label: "clip.recorder", qos: .userInitiated)
    private let files = DispatchQueue(label: "clip.files", qos: .utility)

    // 以下只在 queue 上存取。
    private var writer: AVAssetWriter?
    private var input: AVAssetWriterInput?
    private var header: Data?
    private var segments: [Segment] = []
    private var requests: [ClipRequest] = []
    private var failures = 0
    private var serial = 0
    private var closed = false
    // 只在 files 上存取。
    private var stored: [(id: Int, url: URL, bytes: Int)] = []

    private static var root: URL { FileManager.default.temporaryDirectory.appendingPathComponent("Replays", isDirectory: true) }

    /// 清掉上次異常結束時留下的片段；請在開始任何錄影前呼叫。
    public static func removeLeftovers() { try? FileManager.default.removeItem(at: root) }

    public init(config: Config = .init()) throws {
        self.config = config
        directory = Self.root.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    // MARK: 輸入

    /// 加入一格；holdFrom 為進行中的一球的起點。編碼器忙碌時回傳 false 並丟棄這一格。
    @discardableResult
    public func append(_ sample: CMSampleBuffer, holdFrom: Double?) -> Bool {
        queue.sync {
            guard !closed, failures < 3 else { return false }
            let time = CMSampleBufferGetPresentationTimeStamp(sample)
            if writer == nil, !startWriter(sample, at: time) { failures += 1; return false }
            guard let writer, let input else { return false }
            guard writer.status == .writing else {
                // 進入背景等情況會中斷編碼，下一格重新開始。
                failures += 1
                reset()
                return false
            }
            prune(now: time.seconds, holdFrom: holdFrom)
            return input.isReadyForMoreMediaData && input.append(sample)
        }
    }

    public func request(_ r: ClipRequest) {
        queue.async {
            self.requests.removeAll { $0.id == r.id }
            self.requests.append(r)
            self.fulfil()
        }
    }

    /// 畫面即將中斷（例如重新校正）：先交出已有的部分。
    public func interrupt() { queue.async { self.reset() } }

    /// 結束並刪除所有片段。
    public func close() {
        queue.async {
            self.closed = true
            self.requests = []
            self.reset()
            self.files.async { try? FileManager.default.removeItem(at: self.directory) }
        }
    }

    // MARK: 編碼

    private func startWriter(_ sample: CMSampleBuffer, at time: CMTime) -> Bool {
        guard let pixels = CMSampleBufferGetImageBuffer(sample) else { return false }
        let w = CVPixelBufferGetWidth(pixels), h = CVPixelBufferGetHeight(pixels)
        let width = min(w, config.maxWidth) / 2 * 2
        let height = Int((Double(h) * Double(width) / Double(w) / 2).rounded()) * 2

        let writer = AVAssetWriter(contentType: .mpeg4Movie)
        writer.outputFileTypeProfile = .mpeg4AppleHLS
        writer.preferredOutputSegmentInterval = CMTime(value: 1, timescale: 1)
        writer.initialSegmentStartTime = time
        writer.delegate = self
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: config.codec,
            AVVideoWidthKey: width,
            AVVideoHeightKey: height,
            AVVideoCompressionPropertiesKey: [
                AVVideoAverageBitRateKey: config.bitRate,
                AVVideoExpectedSourceFrameRateKey: config.frameRate,
                // 關鍵影格密一點，逐格與拖曳才會順。
                AVVideoMaxKeyFrameIntervalDurationKey: 0.5,
                AVVideoAllowFrameReorderingKey: false,
            ] as [String: Any],
        ])
        input.expectsMediaDataInRealTime = true
        guard writer.canAdd(input) else { return false }
        writer.add(input)
        guard writer.startWriting() else { return false }
        writer.startSession(atSourceTime: time)
        self.writer = writer
        self.input = input
        return true
    }

    private func reset() {
        for r in requests { make(r) }
        requests = []
        if writer?.status == .writing { writer?.cancelWriting() }
        writer = nil
        input = nil
        header = nil
        segments = []
    }

    public func assetWriter(_ writer: AVAssetWriter, didOutputSegmentData data: Data, segmentType: AVAssetSegmentType,
                            segmentReport: AVAssetSegmentReport?) {
        queue.async {
            guard writer === self.writer else { return }
            if segmentType == .initialization { self.header = data; return }
            guard let t = segmentReport?.trackReports.first else { return }
            let start = t.earliestPresentationTimeStamp.seconds
            self.segments.append(Segment(data: data, start: start, end: start + t.duration.seconds))
            self.failures = 0
            self.fulfil()
        }
    }

    private func prune(now: Double, holdFrom: Double?) {
        var keep = min(now - Self.idleWindow, holdFrom ?? .infinity)
        for r in requests { keep = min(keep, r.start) }
        keep = max(keep, now - Self.longestRally)
        if let first = segments.first, first.end < keep { segments.removeAll { $0.end < keep } }
    }

    // MARK: 存檔

    private func fulfil() {
        guard let end = segments.last?.end else { return }
        let ready = requests.filter { $0.end <= end }
        requests.removeAll { $0.end <= end }
        for r in ready { make(r) }
    }

    private func make(_ r: ClipRequest) {
        let parts = segments.filter { $0.end > r.start && $0.start < r.end }
        guard let header, let offset = parts.first?.start else { onClip?(r.id, nil); return }
        serial += 1
        let raw = directory.appendingPathComponent("raw-\(serial).mp4")
        let url = directory.appendingPathComponent("rally-\(r.id)-\(serial).mp4")
        let id = r.id
        files.async {
            var data = header
            for p in parts { data.append(p.data) }
            guard self.makeRoom(for: data.count), (try? data.write(to: raw)) != nil else { self.onClip?(id, nil); return }
            // 在 files 佇列上依序完成，避免同時轉存多個檔案。
            let done = DispatchSemaphore(value: 0)
            let ok = Flag()
            Task.detached(priority: .utility) {
                do { try await Self.remux(raw, to: url); ok.value = true } catch {}
                done.signal()
            }
            done.wait()
            try? FileManager.default.removeItem(at: raw)
            guard ok.value else { self.onClip?(id, nil); return }
            // 同一球重新產生時，舊檔不再需要。
            for old in self.stored where old.id == id { try? FileManager.default.removeItem(at: old.url) }
            self.stored.removeAll { $0.id == id }
            self.stored.append((id, url, data.count))
            self.onClip?(id, RallyClip(url: url, offset: offset))
        }
    }

    private final class Flag: @unchecked Sendable { var value = false }

    private func makeRoom(for bytes: Int) -> Bool {
        func available() -> Int {
            let v = try? directory.resourceValues(forKeys: [.volumeAvailableCapacityKey])
            return v?.volumeAvailableCapacity ?? .max
        }
        let reserve = 500_000_000 + 2 * bytes
        while !stored.isEmpty, stored.reduce(bytes, { $0 + $1.bytes }) > config.storageLimit || available() < reserve {
            let old = stored.removeFirst()
            try? FileManager.default.removeItem(at: old.url)
            onEvict?(old.id)
        }
        return available() >= reserve
    }

    /// 把分段資料轉存成一般 mp4（不重新編碼）：時間從零開始，也能分享給其他 app。
    static func remux(_ raw: URL, to url: URL) async throws {
        struct Failure: Error {}
        let asset = AVURLAsset(url: raw, options: [AVURLAssetPreferPreciseDurationAndTimingKey: true])
        guard let track = try await asset.loadTracks(withMediaType: .video).first else { throw Failure() }
        let hint = try await track.load(.formatDescriptions).first
        let reader = try AVAssetReader(asset: asset)
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: nil)
        let writer = try AVAssetWriter(outputURL: url, fileType: .mp4)
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: nil, sourceFormatHint: hint)
        guard reader.canAdd(output), writer.canAdd(input) else { throw Failure() }
        reader.add(output)
        writer.add(input)
        guard reader.startReading(), writer.startWriting() else { throw reader.error ?? writer.error ?? Failure() }
        var started = false
        while let sample = output.copyNextSampleBuffer() {
            guard CMSampleBufferGetNumSamples(sample) > 0 else { continue }
            if !started {
                writer.startSession(atSourceTime: CMSampleBufferGetPresentationTimeStamp(sample))
                started = true
            }
            while !input.isReadyForMoreMediaData {
                guard writer.status == .writing else { throw writer.error ?? Failure() }
                try await Task.sleep(nanoseconds: 2_000_000)
            }
            guard input.append(sample) else { throw writer.error ?? Failure() }
        }
        guard started, reader.status == .completed else { throw reader.error ?? Failure() }
        input.markAsFinished()
        await writer.finishWriting()
        guard writer.status == .completed else { throw writer.error ?? Failure() }
    }
}
#endif
