#if canImport(AVFoundation)
import AVFoundation
import XCTest
@testable import TennisCore

/// 用真正的編碼器驗證：回放檔的時間必須和追蹤用的影格時間完全對齊。
final class ClipRecorderTests: XCTestCase {
    private static let width = 640, height = 368, bits = 10, epoch = 5000.0

    /// 影格編號以 10 個黑白方塊寫在畫面上，壓縮後仍可讀回。
    private func frame(_ n: Int) throws -> CMSampleBuffer {
        var pb: CVPixelBuffer?
        CVPixelBufferCreate(nil, Self.width, Self.height, kCVPixelFormatType_420YpCbCr8BiPlanarFullRange,
                            [kCVPixelBufferIOSurfacePropertiesKey as String: [:]] as CFDictionary, &pb)
        let p = try XCTUnwrap(pb)
        CVPixelBufferLockBaseAddress(p, [])
        let y = CVPixelBufferGetBaseAddressOfPlane(p, 0)!.assumingMemoryBound(to: UInt8.self), s = CVPixelBufferGetBytesPerRowOfPlane(p, 0)
        for row in 0..<Self.height {
            for x in 0..<Self.width { y[row * s + x] = (n >> (x * Self.bits / Self.width)) & 1 == 1 ? 210 : 40 }
        }
        memset(CVPixelBufferGetBaseAddressOfPlane(p, 1)!, 128, CVPixelBufferGetBytesPerRowOfPlane(p, 1) * CVPixelBufferGetHeightOfPlane(p, 1))
        CVPixelBufferUnlockBaseAddress(p, [])
        var format: CMVideoFormatDescription?
        CMVideoFormatDescriptionCreateForImageBuffer(allocator: nil, imageBuffer: p, formatDescriptionOut: &format)
        var timing = CMSampleTimingInfo(duration: CMTime(value: 10, timescale: 600),
                                        presentationTimeStamp: CMTime(seconds: Self.epoch, preferredTimescale: 600) + CMTime(value: Int64(n) * 10, timescale: 600),
                                        decodeTimeStamp: .invalid)
        var out: CMSampleBuffer?
        CMSampleBufferCreateReadyWithImageBuffer(allocator: nil, imageBuffer: p, formatDescription: try XCTUnwrap(format),
                                                 sampleTiming: &timing, sampleBufferOut: &out)
        return try XCTUnwrap(out)
    }

    /// 讀回每格的（檔案時間, 影格編號）。
    private func decode(_ url: URL) async throws -> [(time: Double, n: Int)] {
        let asset = AVURLAsset(url: url)
        let tracks = try await asset.loadTracks(withMediaType: .video)
        let track = try XCTUnwrap(tracks.first)
        let reader = try AVAssetReader(asset: asset)
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarFullRange])
        reader.add(output)
        reader.startReading()
        var out: [(Double, Int)] = []
        while let s = output.copyNextSampleBuffer() {
            guard let p = CMSampleBufferGetImageBuffer(s) else { continue }
            CVPixelBufferLockBaseAddress(p, .readOnly)
            defer { CVPixelBufferUnlockBaseAddress(p, .readOnly) }
            let y = CVPixelBufferGetBaseAddressOfPlane(p, 0)!.assumingMemoryBound(to: UInt8.self), stride = CVPixelBufferGetBytesPerRowOfPlane(p, 0)
            let w = CVPixelBufferGetWidth(p), row = CVPixelBufferGetHeight(p) / 2
            var n = 0
            for b in 0..<Self.bits where y[row * stride + (2 * b + 1) * w / (2 * Self.bits)] > 125 { n |= 1 << b }
            out.append((CMSampleBufferGetPresentationTimeStamp(s).seconds, n))
        }
        return out
    }

    private final class Box: @unchecked Sendable {
        private let lock = NSLock()
        private var clips: [Int: [RallyClip?]] = [:]
        func add(_ id: Int, _ c: RallyClip?) { lock.lock(); clips[id, default: []].append(c); lock.unlock() }
        func get(_ id: Int) -> [RallyClip?] { lock.lock(); defer { lock.unlock() }; return clips[id] ?? [] }
    }

    private func wait(_ box: Box, _ id: Int, count: Int = 1) async throws -> RallyClip? {
        for _ in 0..<1000 {
            let c = box.get(id)
            if c.count >= count { return c[count - 1] }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTFail("片段 \(id) 沒有完成")
        return nil
    }

    private func run(_ codec: AVVideoCodecType) async throws {
        var config = ClipRecorder.Config()
        config.codec = codec
        config.maxWidth = 320 // 同時驗證縮小
        config.bitRate = 1_500_000
        let recorder = try ClipRecorder(config: config)
        let box = Box()
        recorder.onClip = { box.add($0, $1) }
        let t0 = Self.epoch
        for n in 0..<900 {
            let f = try frame(n)
            var tries = 0
            while !recorder.append(f, holdFrom: n < 700 ? t0 + 3 : nil), tries < 2000 {
                tries += 1
                try await Task.sleep(nanoseconds: 1_000_000)
            }
            if tries == 2000 { throw XCTSkip("這台機器沒有 \(codec.rawValue) 編碼器") }
            // 片段的結尾還沒錄到就先提出需求，等同判決剛成立。
            if n == 360 { recorder.request(ClipRequest(id: 1, start: t0 + 3, end: t0 + 7.5)) }
            // 等待確認後比賽繼續：同一球以較長的範圍重新產生。
            if n == 600 { recorder.request(ClipRequest(id: 1, start: t0 + 3, end: t0 + 11)) }
        }
        recorder.request(ClipRequest(id: 2, start: t0 - 100, end: t0 - 90)) // 早已不在緩衝區

        let short = try await wait(box, 1)
        XCTAssertNotNil(short)
        let result = try await wait(box, 1, count: 2)
        let clip = try XCTUnwrap(result)
        let frames = try await decode(clip.url)
        print("ROW 片段 \(codec.rawValue)：\(frames.count) 格，offset \(clip.offset - t0)")
        XCTAssertLessThanOrEqual(clip.offset, t0 + 3)
        XCTAssertGreaterThanOrEqual(frames.last!.time + clip.offset, t0 + 11 - 0.02)
        XCTAssertGreaterThan(frames.count, 470)
        // 核心條件：檔案時間 + offset 指到的，就是當時那一格，且中間沒有缺格。
        for f in frames { XCTAssertEqual(f.time + clip.offset - t0, Double(f.n) / 60, accuracy: 0.002) }
        XCTAssertEqual(frames.map(\.n), Array(frames.first!.n...frames.last!.n))

        let gone = try await wait(box, 2)
        XCTAssertNil(gone)
        recorder.close()
        for _ in 0..<300 where FileManager.default.fileExists(atPath: clip.url.path) { try await Task.sleep(nanoseconds: 10_000_000) }
        XCTAssertFalse(FileManager.default.fileExists(atPath: clip.url.path), "結束後要刪除影片")
    }

    func testClipTimingH264() async throws { try await run(.h264) }
    func testClipTimingHEVC() async throws { try await run(.hevc) }
}
#endif
