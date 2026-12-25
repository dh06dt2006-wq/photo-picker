import CoreGraphics
import CoreML
import Foundation
import PickerCore
import Vision

/// Tìm khuôn mặt bằng Vision rồi đổi mỗi mặt thành 128 số bằng model SFace đi kèm app. Không dùng mạng.
public final class FaceReader: @unchecked Sendable {
    /// Đổi khi cách đọc thay đổi, để đọc lại từ đầu.
    public static let version = "1"
    /// Cỡ ảnh nên đưa vào.
    public static let imageSide: CGFloat = 1600
    static let minFace = 40.0

    public enum Failure: Error { case wrongAnswer }

    private let model: MLModel

    /// - Parameter url: file .mlmodelc trong app. Test đưa .mlpackage thì biên dịch tại chỗ.
    public init(model url: URL) throws {
        let compiled = url.pathExtension == "mlmodelc" ? url : try MLModel.compileModel(at: url)
        let configuration = MLModelConfiguration()
        #if targetEnvironment(simulator)
        configuration.computeUnits = .cpuOnly
        #endif
        model = try MLModel(contentsOf: compiled, configuration: configuration)
        // Model phải cho đúng đáp án của bản gốc trên chính máy này, nếu không thì không dùng.
        guard try selfCheck() > 0.99 else { throw Failure.wrongAnswer }
    }

    func selfCheck() throws -> Float {
        var pixels = [Float](repeating: 0, count: 3 * 112 * 112)
        for c in 0..<3 { for y in 0..<112 { for x in 0..<112 {
            let value: Int = x * (c + 2) + y * 3 + (x * y) / 16
            pixels[(c * 112 + y) * 112 + x] = Float(value % 256)
        } } }
        guard let v = try vector(pixels) else { return 0 }
        return zip(v, FaceReference.vector).reduce(0) { $0 + $1.0 * $1.1 / 10000 }
    }

    /// - Parameter pixels: ảnh mặt RGB 112×112, xếp lần lượt từng màu, giá trị 0...255.
    func vector(_ pixels: [Float]) throws -> [Float]? {
        let input = try MLMultiArray(shape: [1, 3, 112, 112], dataType: .float32)
        input.withUnsafeMutableBufferPointer(ofType: Float.self) { buffer, _ in
            for i in 0..<min(buffer.count, pixels.count) { buffer[i] = pixels[i] }
        }
        let out = try model.prediction(from: MLDictionaryFeatureProvider(dictionary: ["face": input]))
        guard let a = out.featureValue(for: "vector")?.multiArrayValue, a.count == 128 else { return nil }
        let v = (0..<128).map { a[$0].floatValue }
        let length = v.reduce(0) { $0 + $1 * $1 }.squareRoot()
        return length.isFinite && length > 1e-6 ? v.map { $0 / length } : nil
    }

    /// Báo lỗi `wrongAnswer` nếu iOS trả vị trí mắt, mũi vô lý; khi đó đừng lưu kết quả của ảnh này.
    public func read(_ image: CGImage) throws -> [FaceRecord] {
        let size = CGSize(width: image.width, height: image.height)
        let landmarks = VNDetectFaceLandmarksRequest(), quality = VNDetectFaceCaptureQualityRequest()
        try Measurer.run([landmarks], on: image)
        try? Measurer.run([quality], on: image)
        var out: [FaceRecord] = []
        for found in landmarks.results ?? [] {
            let box = found.boundingBox
            let side = Double(min(box.width * size.width, box.height * size.height))
            guard side >= Self.minFace, let marks = found.landmarks, var points = Self.fivePoints(marks, size) else { continue }
            let area = CGRect(x: box.minX * size.width, y: box.minY * size.height, width: box.width * size.width, height: box.height * size.height)
            if !Self.isPlausible(points, in: area) {
                #if targetEnvironment(simulator)
                // Vision của máy ảo trả toạ độ rác: đặt mắt, mũi, miệng ở chỗ thường gặp để thử được giao diện.
                points = [(0.3, 0.68), (0.7, 0.68), (0.5, 0.45), (0.35, 0.25), (0.65, 0.25)].map { (u: CGFloat, v: CGFloat) in
                    CGPoint(x: area.minX + u * area.width, y: area.minY + v * area.height)
                }
                #else
                throw Failure.wrongAnswer
                #endif
            }
            guard let pixels = Self.aligned(image, points), let v = try vector(pixels) else { continue }
            let face = Measurer.face(found, quality.results ?? [], size: size)
            // Mặt nhìn thẳng thì mũi cách đều hai mắt.
            let a = hypot(points[2].x - points[0].x, points[2].y - points[0].y)
            let b = hypot(points[2].x - points[1].x, points[2].y - points[1].y)
            let frontal = Double(min(a, b) / max(a, b, 1e-6)), sharp = Self.sharpness(pixels)
            let trust = Double(found.confidence)
            let good: Bool = side >= 56 && frontal >= 0.5 && sharp >= 40 && trust >= 0.5
            let bySize: Double = min(1, side / 160), bySharp: Double = min(1, sharp / 300)
            out.append(FaceRecord(
                x: box.minX, y: 1 - box.maxY, width: box.width, height: box.height,
                good: good, quality: trust * frontal * bySize * bySharp,
                vector: v.withUnsafeBytes { Data($0) }, face: face))
        }
        return out
    }

    // MARK: Nắn khuôn mặt về cùng một tư thế

    /// Vị trí chuẩn của SFace: mắt, mắt, mũi, hai khoé miệng (gốc ở góc trên bên trái, ảnh 112×112).
    static let template = [CGPoint(x: 38.2946, y: 51.6963), CGPoint(x: 73.5318, y: 51.5014), CGPoint(x: 56.0252, y: 71.7366),
                           CGPoint(x: 41.5493, y: 92.3655), CGPoint(x: 70.7299, y: 92.2041)]

    /// Năm điểm trên mặt, gốc ở góc dưới bên trái như Vision; "bên trái" là bên trái của khuôn mặt đang nhìn thẳng đứng.
    static func fivePoints(_ marks: VNFaceLandmarks2D, _ size: CGSize) -> [CGPoint]? {
        func points(_ r: VNFaceLandmarkRegion2D?) -> [CGPoint] { r?.pointsInImage(imageSize: size) ?? [] }
        let left = points(marks.leftEye), right = points(marks.rightEye), lips = points(marks.outerLips)
        let nose = points(marks.noseCrest)
        guard !left.isEmpty, !right.isEmpty, lips.count > 2, !nose.isEmpty else { return nil }
        return arrange(center(left), center(right), nose: nose, lips: lips)
    }

    /// Mắt, mũi, miệng phải nằm trong hoặc sát khung mặt.
    static func isPlausible(_ points: [CGPoint], in box: CGRect) -> Bool {
        let wide = box.insetBy(dx: -box.width / 2, dy: -box.height / 2)
        return points.allSatisfy { $0.x.isFinite && $0.y.isFinite && wide.contains($0) }
    }

    static func arrange(_ first: CGPoint, _ second: CGPoint, nose: [CGPoint], lips: [CGPoint]) -> [CGPoint]? {
        var a = first, b = second
        let mouth = center(lips), middle = center([a, b])
        // Mặt có thể xoay bất kỳ: chọn thứ tự hai mắt sao cho miệng nằm phía dưới.
        let downX: CGFloat = mouth.x - middle.x, downY: CGFloat = mouth.y - middle.y
        let turn: CGFloat = (b.x - a.x) * downY - (b.y - a.y) * downX
        if turn > 0 { swap(&a, &b) }
        let ex: CGFloat = b.x - a.x, ey: CGFloat = b.y - a.y
        let d = hypot(ex, ey)
        guard d > 1 else { return nil }
        func along(_ p: CGPoint) -> CGFloat { p.x * ex + p.y * ey }
        func far(_ p: CGPoint) -> CGFloat { hypot(p.x - middle.x, p.y - middle.y) }
        guard let tip = nose.max(by: { far($0) < far($1) }),
              let corner1 = lips.min(by: { along($0) < along($1) }),
              let corner2 = lips.max(by: { along($0) < along($1) }) else { return nil }
        return [a, b, tip, corner1, corner2]
    }

    /// Trung bình các điểm.
    static func center(_ points: [CGPoint]) -> CGPoint {
        var x: CGFloat = 0, y: CGFloat = 0
        for p in points {
            x += p.x
            y += p.y
        }
        let n = CGFloat(max(1, points.count))
        return CGPoint(x: x / n, y: y / n)
    }

    /// Phép xoay, phóng, dời khớp nhất từ năm điểm sang vị trí chuẩn (không lật gương).
    static func transform(_ p: [CGPoint]) -> CGAffineTransform? {
        guard p.count == template.count else { return nil }
        // Đổi vị trí chuẩn sang gốc dưới bên trái.
        let q = template.map { (t: CGPoint) -> CGPoint in CGPoint(x: t.x + 0.5, y: 111.5 - t.y) }
        let pm = center(p), qm = center(q)
        var re: CGFloat = 0, im: CGFloat = 0, norm: CGFloat = 0
        for i in 0..<p.count {
            let sx: CGFloat = p[i].x - pm.x
            let sy: CGFloat = p[i].y - pm.y
            let tx: CGFloat = q[i].x - qm.x
            let ty: CGFloat = q[i].y - qm.y
            re += sx * tx
            re += sy * ty
            im += sx * ty
            im -= sy * tx
            norm += sx * sx
            norm += sy * sy
        }
        guard norm > 0 else { return nil }
        re /= norm
        im /= norm
        let dx: CGFloat = re * pm.x - im * pm.y
        let dy: CGFloat = im * pm.x + re * pm.y
        return CGAffineTransform(a: re, b: im, c: -im, d: re, tx: qm.x - dx, ty: qm.y - dy)
    }

    static func aligned(_ image: CGImage, _ points: [CGPoint]) -> [Float]? {
        guard let t = transform(points) else { return nil }
        let side = 112
        var bytes = [UInt8](repeating: 0, count: side * side * 4)
        let ok = bytes.withUnsafeMutableBytes { buffer -> Bool in
            guard let c = CGContext(data: buffer.baseAddress, width: side, height: side, bitsPerComponent: 8, bytesPerRow: side * 4,
                                    space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)
            else { return false }
            c.interpolationQuality = .medium
            c.concatenate(t)
            c.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
            return true
        }
        guard ok else { return nil }
        var out = [Float](repeating: 0, count: 3 * side * side)
        for i in 0..<side * side { for c in 0..<3 { out[c * side * side + i] = Float(bytes[i * 4 + c]) } }
        return out
    }

    /// Phương sai Laplacian của ảnh mặt đã nắn, như bản máy tính.
    static func sharpness(_ rgb: [Float]) -> Double {
        let n = 112, plane = n * n
        var g = [Float](repeating: 0, count: plane)
        for i in 0..<plane {
            g[i] = 0.299 * rgb[i]
            g[i] += 0.587 * rgb[plane + i]
            g[i] += 0.114 * rgb[2 * plane + i]
        }
        var sum = 0.0, squares = 0.0, count = 0.0
        for y in 1..<n - 1 {
            for x in 1..<n - 1 {
                let i = y * n + x
                let around: Float = g[i - 1] + g[i + 1] + g[i - n] + g[i + n]
                let v = Double(around - 4 * g[i])
                sum += v
                squares += v * v
                count += 1
            }
        }
        let mean = sum / count
        return squares / count - mean * mean
    }
}
