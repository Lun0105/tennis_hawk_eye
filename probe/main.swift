import AVFoundation
import CoreImage
import Vision

// 暫時工具：量測 Vision 在低解析度影片上的人體偵測，結果印在記錄檔。
let asset = AVURLAsset(url: URL(fileURLWithPath: CommandLine.arguments[1]))
let track = try await asset.loadTracks(withMediaType: .video)[0]
let reader = try AVAssetReader(asset: asset)
let output = AVAssetReaderTrackOutput(track: track, outputSettings: [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange])
reader.add(output); reader.startReading()

func grid(_ f: CGRect, top: CGFloat, size: CGFloat, step: CGFloat, from x0: CGFloat, to x1: CGFloat, out: CGFloat) -> [(CGRect, CGFloat)] {
    var x = x0, r: [(CGRect, CGFloat)] = []
    while true {
        let left = min(x, x1 - size)
        r.append((CGRect(x: left, y: f.height - top - size, width: size, height: size), out / size))
        if x + size >= x1 { return r }
        x += step
    }
}
func regions(_ kind: String, _ f: CGRect) -> [(CGRect, CGFloat)] {
    switch kind.split(separator: "-").last! {
    case "full": return [(f, 1)]
    case "sq326": return grid(f, top: 0, size: 326, step: 157, from: 0, to: 640, out: 326)
    case "sq326x2": return grid(f, top: 0, size: 326, step: 157, from: 0, to: 640, out: 652)
    case "sq110": return grid(f, top: 108, size: 110, step: 75, from: 50, to: 586, out: 660)
    case "sq150": return grid(f, top: 85, size: 150, step: 110, from: 50, to: 586, out: 600)
    case "sq200": return grid(f, top: 60, size: 200, step: 145, from: 40, to: 600, out: 600)
    default: return []
    }
}
let kinds = ["sq326", "sq326x2", "sq110", "sq150", "sq200", "pose-full", "pose-sq326x2", "pose-sq150", "pose-sq200"]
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
            var crop = full.cropped(to: r).transformed(by: CGAffineTransform(translationX: -r.minX, y: -r.minY))
            if scale > 1 { crop = crop.applyingFilter("CILanczosScaleTransform", parameters: ["inputScale": scale]) }
            var found: [(CGRect, Float)] = []
            do {
                if k.hasPrefix("pose") {
                    let q = VNDetectHumanBodyPoseRequest()
                    try VNImageRequestHandler(ciImage: crop, options: [:]).perform([q])
                    for o in q.results ?? [] {
                        let p = try o.recognizedPoints(.all).values.filter { $0.confidence > 0.1 }.map(\.location)
                        guard p.count > 4 else { continue }
                        let xs = p.map(\.x), ys = p.map(\.y)
                        found.append((CGRect(x: xs.min()!, y: ys.min()!, width: xs.max()! - xs.min()!, height: ys.max()! - ys.min()!), o.confidence))
                    }
                } else {
                    let q = VNDetectHumanRectanglesRequest(); q.upperBodyOnly = false
                    try VNImageRequestHandler(ciImage: crop, options: [:]).perform([q])
                    found = (q.results ?? []).map { ($0.boundingBox, $0.confidence) }
                }
            } catch { print("ERR \(k) \(error)") }
            for (b, confidence) in found {
                line += String(format: " %.0f,%.0f,%.0f,%.0f,%.2f", r.minX + b.minX * r.width, h - (r.minY + b.maxY * r.height),
                               r.minX + b.maxX * r.width, h - (r.minY + b.minY * r.height), confidence)
            }
        }
        spent[k, default: 0] += Date().timeIntervalSince(t0)
        print("VP \(k) \(frame)\(line)")
    }
}
for k in kinds { print("VPTIME \(k) \(spent[k]! / Double(count) * 1000) ms") }
