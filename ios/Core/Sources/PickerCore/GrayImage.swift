import Foundation

/// Ảnh xám 8 bit và các phép đo trên đó.
public struct GrayImage: Equatable, Sendable {
    public let width: Int
    public let height: Int
    public let pixels: [UInt8]

    public init?(width: Int, height: Int, pixels: [UInt8]) {
        guard width > 0, height > 0, pixels.count == width * height else { return nil }
        self.width = width
        self.height = height
        self.pixels = pixels
    }

    public static let tinySide = 64

    /// Thu nhỏ bằng cách lấy trung bình từng ô.
    public func resized(_ w: Int, _ h: Int) -> GrayImage {
        var out = [UInt8](repeating: 0, count: w * h)
        pixels.withUnsafeBufferPointer { src in
            for y in 0..<h {
                let y0 = y * height / h, y1 = max(y0 + 1, (y + 1) * height / h)
                for x in 0..<w {
                    let x0 = x * width / w, x1 = max(x0 + 1, (x + 1) * width / w)
                    var sum = 0
                    for yy in y0..<y1 {
                        for xx in x0..<x1 { sum += Int(src[yy * width + xx]) }
                    }
                    out[y * w + x] = UInt8(sum / ((y1 - y0) * (x1 - x0)))
                }
            }
        }
        return GrayImage(width: w, height: h, pixels: out)!
    }

    public var tiny: Data { Data(resized(Self.tinySide, Self.tinySide).pixels) }

    /// Độ nét của vùng nét nhất, để ảnh xoá phông không bị coi là mờ.
    public var sharpness: Double {
        let grid = 6
        guard width >= grid * 3, height >= grid * 3 else { return 0 }
        var scores: [Double] = []
        pixels.withUnsafeBufferPointer { p in
            for gy in 0..<grid {
                for gx in 0..<grid {
                    let y0 = max(1, gy * height / grid), y1 = min(height - 1, (gy + 1) * height / grid)
                    let x0 = max(1, gx * width / grid), x1 = min(width - 1, (gx + 1) * width / grid)
                    var sum = 0, squares = 0, n = 0
                    for y in y0..<y1 {
                        for x in x0..<x1 {
                            let i = y * width + x
                            // Laplacian 8 hướng: ít nhạy với nhiễu hạt hơn loại 4 hướng.
                            let around = Int(p[i - width - 1]) + Int(p[i - width]) + Int(p[i - width + 1])
                                + Int(p[i - 1]) + Int(p[i + 1])
                                + Int(p[i + width - 1]) + Int(p[i + width]) + Int(p[i + width + 1])
                            let v = around - 8 * Int(p[i])
                            sum += v
                            squares += v * v
                            n += 1
                        }
                    }
                    let mean = Double(sum) / Double(n)
                    scores.append(Double(squares) / Double(n) - mean * mean)
                }
            }
        }
        scores.sort()
        return scores[scores.count * 85 / 100]
    }

    /// 1 = sáng vừa, 0 = cháy sáng hoặc tối thui.
    public var exposure: Double {
        var sum = 0, clipped = 0
        for v in pixels {
            sum += Int(v)
            if v <= 3 || v >= 252 { clipped += 1 }
        }
        let n = Double(pixels.count), mean = Double(sum) / n
        let off = max(0, 70 - mean, mean - 185) / 70
        return max(0, 1 - 2 * Double(clipped) / n - off)
    }

    /// pHash 64 bit: ảnh nén lại hay đổi cỡ vẫn cho mã gần như cũ.
    public var perceptualHash: UInt64 {
        let n = 32
        let small = resized(n, n).pixels.map(Double.init)
        var rows = [Double](repeating: 0, count: 8 * n)
        for u in 0..<8 {
            for x in 0..<n {
                let c = Self.cosines[u * n + x]
                for y in 0..<n { rows[u * n + y] += c * small[y * n + x] }
            }
        }
        var coefficients = [Double](repeating: 0, count: 64)
        for v in 0..<8 {
            for u in 0..<8 {
                var s = 0.0
                for y in 0..<n { s += Self.cosines[v * n + y] * rows[u * n + y] }
                coefficients[v * 8 + u] = s
            }
        }
        let median = coefficients.sorted()[32]
        return coefficients.reduce(0) { $0 << 1 | ($1 > median ? 1 : 0) }
    }

    private static let cosines: [Double] = (1...8).flatMap { u in
        (0..<32).map { cos(Double.pi * Double(2 * $0 + 1) * Double(u) / 64) }
    }
}
