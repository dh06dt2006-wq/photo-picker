import CoreGraphics
import Foundation
import PickerCore
import Vision

/// Đo một bức ảnh bằng AI có sẵn trong máy của Apple. Không dùng mạng.
public enum Measurer {
    public enum Failure: Error { case unreadable }

    /// Đổi khi cách đo thay đổi. iOS 18 có thêm điểm thẩm mỹ nên kết quả iOS 17 phải đo lại.
    public static var version: String {
        if #available(iOS 18, macOS 15, *) { return "1a" }
        return "1"
    }

    /// Hỏi AI về hai hình vẽ khác hẳn nhau. Có lúc Vision vẫn trả lời nhưng ảnh nào cũng "giống" ảnh nào;
    /// tin vào đó là đề xuất xoá nhầm, nên phải thử trước mỗi lần quét.
    public static func isTrustworthy() -> Bool { (selfCheckDistance() ?? 0) > 0.4 }

    static func selfCheckDistance() -> Double? {
        guard let a = drawing(rings: true), let b = drawing(rings: false),
              let x = try? featurePrint(a), let y = try? featurePrint(b), x.count == y.count else { return nil }
        let sum = x.withUnsafeBytes { p in
            y.withUnsafeBytes { q in
                stride(from: 0, to: x.count, by: 4).reduce(0.0) { s, i in
                    let d = Double(p.loadUnaligned(fromByteOffset: i, as: Float.self))
                        - Double(q.loadUnaligned(fromByteOffset: i, as: Float.self))
                    return s + d * d
                }
            }
        }
        return sum.isFinite ? sum.squareRoot() : nil
    }

    /// Hai hình thử: vòng tròn màu trên nền tối, hoặc bầu trời, ngôi nhà và mặt đất.
    private static func drawing(rings: Bool) -> CGImage? {
        let side = 512
        guard let c = CGContext(data: nil, width: side, height: side, bitsPerComponent: 8, bytesPerRow: 0,
                                space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)
        else { return nil }
        func fill(_ r: CGFloat, _ g: CGFloat, _ b: CGFloat) { c.setFillColor(CGColor(red: r, green: g, blue: b, alpha: 1)) }
        if rings {
            fill(0.05, 0.05, 0.1)
            c.fill(CGRect(x: 0, y: 0, width: side, height: side))
            for i in 0..<12 {
                fill(i % 2 == 0 ? 0.9 : 0.1, i % 3 == 0 ? 0.8 : 0.2, i % 4 == 0 ? 0.1 : 0.7)
                c.fillEllipse(in: CGRect(x: 20 * i, y: 20 * i, width: 512 - 40 * i, height: 512 - 40 * i))
            }
        } else {
            fill(0.55, 0.75, 0.95)
            c.fill(CGRect(x: 0, y: 0, width: side, height: side))
            fill(0.3, 0.55, 0.2)
            c.fill(CGRect(x: 0, y: 0, width: side, height: 170))
            fill(0.85, 0.8, 0.7)
            c.fill(CGRect(x: 150, y: 120, width: 220, height: 180))
            fill(0.6, 0.2, 0.15)
            c.addLines(between: [CGPoint(x: 125, y: 300), CGPoint(x: 395, y: 300), CGPoint(x: 260, y: 410)])
            c.fillPath()
            fill(0.25, 0.3, 0.4)
            for x in [175, 300] { c.fill(CGRect(x: x, y: 210, width: 45, height: 45)) }
            c.fill(CGRect(x: 240, y: 120, width: 40, height: 75))
        }
        return c.makeImage()
    }

    private static func featurePrint(_ image: CGImage) throws -> Data {
        let feature = VNGenerateImageFeaturePrintRequest()
        feature.revision = VNGenerateImageFeaturePrintRequestRevision2
        feature.imageCropAndScaleOption = .scaleFill  // xem cả khung hình, không cắt rìa
        try run([feature], on: image)
        guard let print = feature.results?.first, print.elementType == .float else { throw Failure.unreadable }
        return print.data
    }

    /// trusted = false: bỏ phần so nội dung và thẩm mỹ, ảnh này chỉ được gom khi là bản sao thật.
    public static func measure(_ image: CGImage, trusted: Bool = true) throws -> Measurements {
        guard let gray = gray(image, longSide: 1024) else { throw Failure.unreadable }
        let print = trusted ? try featurePrint(image) : Data()

        let landmarks = VNDetectFaceLandmarksRequest()
        let quality = VNDetectFaceCaptureQualityRequest()
        let text = VNDetectTextRectanglesRequest()
        // Các phép đo phụ hỏng thì vẫn dùng được phần còn lại.
        for request in [landmarks, quality, text] { try? run([request], on: image) }
        let area = (text.results ?? []).reduce(0) { $0 + $1.boundingBox.width * $1.boundingBox.height }

        return Measurements(
            print: print, tiny: gray.tiny, hash: gray.perceptualHash,
            sharpness: gray.sharpness, exposure: gray.exposure, aesthetic: trusted ? aesthetic(image) : nil,
            faces: faces(landmarks.results ?? [], quality.results ?? [],
                         size: CGSize(width: image.width, height: image.height)),
            isTextual: area > 0.12)
    }

    static func run(_ requests: [VNRequest], on image: CGImage) throws {
        #if targetEnvironment(simulator)
        // Máy ảo không có Neural Engine.
        for request in requests {
            for (stage, devices) in (try? request.supportedComputeStageDevices) ?? [:] {
                if let cpu = devices.first(where: { if case .cpu = $0 { return true } else { return false } }) {
                    request.setComputeDevice(cpu, for: stage)
                }
            }
        }
        #endif
        try VNImageRequestHandler(cgImage: image).perform(requests)
    }

    private static func aesthetic(_ image: CGImage) -> Double? {
        guard #available(iOS 18, macOS 15, *) else { return nil }
        let request = VNCalculateImageAestheticsScoresRequest()
        try? run([request], on: image)
        return request.results?.first.map { Double($0.overallScore) }
    }

    /// Ghép kết quả của hai phép đo mặt, chỉ giữ các mặt chính.
    private static func faces(_ marked: [VNFaceObservation], _ scored: [VNFaceObservation], size: CGSize) -> [Face] {
        func area(_ f: VNFaceObservation) -> CGFloat { f.boundingBox.width * f.boundingBox.height }
        let largest = marked.map(area).max() ?? 0
        let main = marked.filter { area($0) >= 0.25 * largest }.sorted { area($0) > area($1) }.prefix(12)
        return main.map { face($0, scored, size: size) }
    }

    static func face(_ face: VNFaceObservation, _ scored: [VNFaceObservation], size: CGSize) -> Face {
        let center = CGPoint(x: face.boundingBox.midX, y: face.boundingBox.midY)
        let match = scored.first { $0.boundingBox.contains(center) }
        // Mặt quá nhỏ thì vị trí mí mắt không đáng tin.
        let big = face.boundingBox.width * size.width >= 60
        var eyes: [Double] = []
        if big, let marks = face.landmarks {
            for region in [marks.leftEye, marks.rightEye] {
                if let region, let open = openness(region.pointsInImage(imageSize: size)) { eyes.append(open) }
            }
        }
        let average: Double? = eyes.isEmpty ? nil : eyes.reduce(0, +) / Double(eyes.count)
        return Face(eyes: average, quality: match?.faceCaptureQuality.map { Double($0) })
    }

    /// Chiều cao mắt chia chiều dài mắt, đổi ra 0 (nhắm) ... 1 (mở).
    static func openness(_ points: [CGPoint]) -> Double? { ratio(points).map { min(1, max(0, ($0 - 0.12) / 0.16)) } }

    static func ratio(_ points: [CGPoint]) -> Double? {
        var best = 0.0, a = CGPoint.zero, b = CGPoint.zero
        for p in points {
            for q in points where hypot(p.x - q.x, p.y - q.y) > best {
                best = hypot(p.x - q.x, p.y - q.y)
                (a, b) = (p, q)
            }
        }
        guard points.count >= 4, best > 0 else { return nil }
        let dx = Double(b.x - a.x), dy = Double(b.y - a.y)
        let sides = points.map { (p: CGPoint) -> Double in
            (dx * Double(p.y - a.y) - dy * Double(p.x - a.x)) / best
        }
        return (sides.max()! - sides.min()!) / best
    }

    static func gray(_ image: CGImage, longSide: Int) -> GrayImage? {
        let scale = Double(longSide) / Double(max(image.width, image.height, 1))
        let w = max(1, Int(Double(image.width) * scale)), h = max(1, Int(Double(image.height) * scale))
        var pixels = [UInt8](repeating: 255, count: w * h)
        let ok = pixels.withUnsafeMutableBytes { buffer -> Bool in
            guard let context = CGContext(data: buffer.baseAddress, width: w, height: h, bitsPerComponent: 8,
                                          bytesPerRow: w, space: CGColorSpaceCreateDeviceGray(),
                                          bitmapInfo: CGImageAlphaInfo.none.rawValue) else { return false }
            context.interpolationQuality = .high
            context.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
            return true
        }
        return ok ? GrayImage(width: w, height: h, pixels: pixels) : nil
    }
}
