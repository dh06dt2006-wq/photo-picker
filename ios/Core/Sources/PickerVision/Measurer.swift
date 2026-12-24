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

    public static func measure(_ image: CGImage) throws -> Measurements {
        guard let gray = gray(image, longSide: 1024) else { throw Failure.unreadable }

        let feature = VNGenerateImageFeaturePrintRequest()
        feature.revision = VNGenerateImageFeaturePrintRequestRevision2
        feature.imageCropAndScaleOption = .scaleFill  // xem cả khung hình, không cắt rìa
        try run([feature], on: image)
        guard let print = feature.results?.first, print.elementType == .float else { throw Failure.unreadable }

        let landmarks = VNDetectFaceLandmarksRequest()
        let quality = VNDetectFaceCaptureQualityRequest()
        let text = VNDetectTextRectanglesRequest()
        // Các phép đo phụ hỏng thì vẫn dùng được phần còn lại.
        for request in [landmarks, quality, text] { try? run([request], on: image) }
        let area = (text.results ?? []).reduce(0) { $0 + $1.boundingBox.width * $1.boundingBox.height }

        return Measurements(
            print: print.data, tiny: gray.tiny, hash: gray.perceptualHash,
            sharpness: gray.sharpness, exposure: gray.exposure, aesthetic: aesthetic(image),
            faces: faces(landmarks.results ?? [], quality.results ?? [],
                         size: CGSize(width: image.width, height: image.height)),
            isTextual: area > 0.12)
    }

    private static func run(_ requests: [VNRequest], on image: CGImage) throws {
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
        return main.map { (face: VNFaceObservation) -> Face in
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
