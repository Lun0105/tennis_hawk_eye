import AVFoundation
import CoreImage
import Vision

// 暫時工具：量測 Vision 在低解析度影片上的人體偵測，結果印在記錄檔。
let asset = AVURLAsset(url: URL(fileURLWithPath: CommandLine.arguments[1]))
let track = try await asset.loadTracks(withMediaType: .video)[0]
let reader = try AVAssetReader(asset: asset)
let output = AVAssetReaderTrackOutput(track: track, outputSettings: [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange])
reader.add(output); reader.startReading()

func regions(_ kind: String, _ f: CGRect) -> [(CGRect, CGFloat)] {
    let far = CGRect(x: 50, y: f.height - 210, width: 536, height: 73)
    func tiles(_ r: CGRect, _ w: CGFloat, _ s: CGFloat) -> [(CGRect, CGFloat)] {
        let n = Int(ceil((r.width - w * 0.25) / (w * 0.75)))
        return (0..<n).map { i in (CGRect(x: min(r.minX + CGFloat(i) * w * 0.75, r.maxX - w), y: r.minY, width: w, height: r.height), s) }
    }
    switch kind {
    case "full": return [(f, 1)]
    case "far": return [(far, 1)]
    case "far4": return [(far, 4)]
    case "tile": return tiles(far, 150, 6)
    case "tileS": return tiles(far, 90, 8)
    case "upper", "fullUp2": return [(f, kind == "upper" ? 1 : 2)]
    default: return []
    }
}
let kinds = ["full", "far", "far4", "tile", "tileS", "upper", "fullUp2"]
var spent: [String: Double] = [:], count = 0
while let s = output.copyNextSampleBuffer() {
    guard let pb = CMSampleBufferGetImageBuffer(s) else { continue }
    let frame = Int((CMSampleBufferGetPresentationTimeStamp(s).seconds * 30).rounded())
    guard frame % 9 == 0 else { continue }
    count += 1
    let full = CIImage(cvPixelBuffer: pb), h = full.extent.height
    for k in kinds {
        let t0 = Date(); var line = ""
        for (r, scale) in regions(k, full.extent) {
            let request = VNDetectHumanRectanglesRequest(); request.upperBodyOnly = k == "upper"
            var crop = full.cropped(to: r).transformed(by: CGAffineTransform(translationX: -r.minX, y: -r.minY))
            if scale > 1 { crop = crop.applyingFilter("CILanczosScaleTransform", parameters: ["inputScale": scale]) }
            do { try VNImageRequestHandler(ciImage: crop, options: [:]).perform([request]) } catch { print("ERR \(k) \(error)") }
            for o in request.results ?? [] {
                let b = o.boundingBox
                line += String(format: " %.0f,%.0f,%.0f,%.0f,%.2f", r.minX + b.minX * r.width, h - (r.minY + b.maxY * r.height),
                               r.minX + b.maxX * r.width, h - (r.minY + b.minY * r.height), o.confidence)
            }
        }
        spent[k, default: 0] += Date().timeIntervalSince(t0)
        print("VP \(k) \(frame)\(line)")
    }
}
for k in kinds { print("VPTIME \(k) \(spent[k]! / Double(count) * 1000) ms") }
