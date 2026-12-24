import CoreText
import ImageIO
import PickerCore
import XCTest
@testable import PickerVision

/// Chạy AI thật của Apple trên ảnh thật. Ảnh được CI tải về, chỉ đường bằng biến SAMPLES.
final class VisionTests: XCTestCase {
    func load(_ name: String) throws -> CGImage {
        guard let folder = ProcessInfo.processInfo.environment["SAMPLES"] else { throw XCTSkip("chưa có ảnh mẫu") }
        let url = URL(fileURLWithPath: folder).appendingPathComponent(name)
        let source = try XCTUnwrap(CGImageSourceCreateWithURL(url as CFURL, nil), name)
        return try XCTUnwrap(CGImageSourceCreateImageAtIndex(source, 0, nil))
    }

    func crop(_ i: CGImage, _ k: CGFloat) -> CGImage {
        let w = CGFloat(i.width), h = CGFloat(i.height)
        return i.cropping(to: CGRect(x: w * k, y: h * k / 2, width: w * (1 - 1.5 * k), height: h * (1 - 1.5 * k)))!
    }

    func distance(_ a: CGImage, _ b: CGImage) throws -> Float {
        func v(_ i: CGImage) throws -> [Float] {
            try Measurer.measure(i).print.withUnsafeBytes { Array($0.bindMemory(to: Float.self)) }
        }
        return zip(try v(a), try v(b)).reduce(0) { $0 + ($1.0 - $1.1) * ($1.0 - $1.1) }.squareRoot()
    }

    func testDistancesSeparateSameSceneFromOthers() throws {
        let names = ["home.jpg", "messi5.jpg", "fruits.jpg", "building.jpg", "aloeL.jpg", "2007_007763.jpg", "2008_002079.jpg"]
        let images = try names.map(load)
        var same: [Float] = [try distance(load("aloeL.jpg"), load("aloeR.jpg"))], different: [Float] = []
        for (i, a) in images.enumerated() {
            same.append(try distance(a, crop(a, 0.06)))
            for b in images[(i + 1)...] { different.append(try distance(a, b)) }
        }
        print("CALIBRATE same", same.sorted(), "different", different.sorted())
        XCTAssertLessThan(same.max()!, 0.5)
        XCTAssertGreaterThan(different.min()!, 0.65)
    }

    func testFacesAreMeasured() throws {
        for name in ["lena.jpg", "bald_guys.jpg", "2008_002470.jpg", "2008_004176.jpg", "2008_007676.jpg", "2009_004587.jpg"] {
            print("CALIBRATE faces", name, try Measurer.measure(load(name)).faces.map {
                "\(($0.eyes ?? -1).formatted(.number.precision(.fractionLength(2))))/\(($0.quality ?? -1).formatted(.number.precision(.fractionLength(2))))"
            })
        }
        XCTAssertGreaterThanOrEqual(try Measurer.measure(load("bald_guys.jpg")).faces.count, 8)
        XCTAssertEqual(try Measurer.measure(load("fruits.jpg")).faces, [])
    }

    func testTextPagesAreRecognised() throws {
        let page = try textPage()
        XCTAssertTrue(try Measurer.measure(page).isTextual)
        XCTAssertFalse(try Measurer.measure(load("home.jpg")).isTextual)
    }

    func textPage() throws -> CGImage {
        let w = 900, h = 1200
        let c = try XCTUnwrap(CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0,
                                        space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        c.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1))
        c.fill(CGRect(x: 0, y: 0, width: w, height: h))
        for i in 0..<30 {
            let text = NSAttributedString(string: "Dong chu so \(i) trong trang tai lieu nay dung de kiem tra",
                                          attributes: [.init(kCTFontAttributeName as String): CTFontCreateWithName("Helvetica" as CFString, 28, nil)])
            c.textPosition = CGPoint(x: 60, y: h - 60 - i * 38)
            CTLineDraw(CTLineCreateWithAttributedString(text), c)
        }
        return try XCTUnwrap(c.makeImage())
    }

    func testEyeRatio() {
        func eye(_ height: Double) -> [CGPoint] {
            [.init(x: 0, y: 0), .init(x: 10, y: height / 2), .init(x: 20, y: height / 2), .init(x: 30, y: 0),
             .init(x: 20, y: -height / 2), .init(x: 10, y: -height / 2)]
        }
        XCTAssertEqual(Measurer.openness(eye(1.5)), 0)
        XCTAssertEqual(Measurer.openness(eye(12)), 1)
        XCTAssertNil(Measurer.openness([]))
        XCTAssertNil(Measurer.openness([.zero, .zero, .zero, .zero]))
    }
}
