import ImageIO
import PickerCore
import XCTest
@testable import PickerVision

/// Chạy model thật đi kèm app. Ảnh có ghi nhãn "cùng người / khác người" do CI tải về, không nằm trong repo.
final class FaceReaderTests: XCTestCase {
    func testRejectsNonsenseLandmarks() {
        let box = CGRect(x: 100, y: 100, width: 200, height: 200)
        let good = [CGPoint(x: 160, y: 230), CGPoint(x: 240, y: 230), CGPoint(x: 200, y: 180), CGPoint(x: 170, y: 90), CGPoint(x: 230, y: 150)]
        XCTAssertTrue(FaceReader.isPlausible(good, in: box))
        for bad in [CGPoint(x: 1e27, y: 0), CGPoint(x: CGFloat.nan, y: 150), CGPoint(x: 200, y: -CGFloat.infinity), CGPoint(x: 600, y: 200)] {
            XCTAssertFalse(FaceReader.isPlausible(good.dropLast() + [bad], in: box))
        }
    }

    static let reader = Result {
        try FaceReader(model: URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .appendingPathComponent("../../../App/SFace.mlpackage").standardizedFileURL)
    }

    func testModelMatchesTheOriginal() throws {
        let score = try Self.reader.get().selfCheck()
        print("CALIBRATE model", score)
        XCTAssertGreaterThan(score, 0.999)
    }

    func image(_ url: URL) -> CGImage? {
        CGImageSourceCreateWithURL(url as CFURL, nil).flatMap { CGImageSourceCreateImageAtIndex($0, 0, nil) }
    }

    func testLabelledPairs() throws {
        guard let folder = ProcessInfo.processInfo.environment["SAMPLES"] else { throw XCTSkip("chưa có ảnh mẫu") }
        let root = URL(fileURLWithPath: folder).appendingPathComponent("nguoi")
        let reader = try Self.reader.get()
        var vectors: [String: [Float]] = [:], poor = 0
        let files = try FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil).filter { $0.pathExtension == "jpg" }
        let start = Date()
        for f in files {
            let faces = try reader.read(try XCTUnwrap(image(f)))
            guard let main = faces.max(by: { $0.width * $0.height < $1.width * $1.height }) else { continue }
            if !main.good { poor += 1 }
            vectors[f.lastPathComponent] = main.values
        }
        print("CALIBRATE đọc", files.count, "ảnh,", vectors.count, "có mặt,", poor, "mặt kém,",
              Date().timeIntervalSince(start) / Double(files.count), "s/ảnh")
        var same: [Float] = [], different: [Float] = []
        for line in try String(contentsOf: root.appendingPathComponent("master.csv"), encoding: .utf8).split(whereSeparator: \.isNewline).dropFirst() {
            let p = line.split(separator: ",").map(String.init)
            guard p.count == 3, let a = vectors[p[0]], let b = vectors[p[1]] else { continue }
            let s = zip(a, b).reduce(Float(0)) { $0 + $1.0 * $1.1 }
            if p[2] == "Yes" { same.append(s) } else { different.append(s) }
        }
        print("CALIBRATE cùng người", same.count, same.sorted().prefix(6), "khác người", different.count, different.sorted().suffix(6))
        XCTAssertGreaterThan(same.count, 30)
        XCTAssertGreaterThan(different.count, 200)
        XCTAssertGreaterThan(same.min()!, 0.45)
        XCTAssertLessThan(different.max()!, 0.45)
    }

    func testAlignmentUndoesRotationAndScale() throws {
        let p = FaceReader.template.map { CGPoint(x: $0.x, y: 112 - $0.y) }
        for angle in stride(from: 0.0, to: 6.2, by: 0.7) {
            let t = CGAffineTransform(translationX: 300, y: 200).rotated(by: angle).scaledBy(x: 3, y: 3)
            let q = p.map { $0.applying(t) }
            // Đưa hai mắt theo thứ tự ngược: hàm phải tự nhận ra.
            let lips = [q[4], q[3], FaceReader.center([q[3], q[4]])]
            let five = try XCTUnwrap(FaceReader.arrange(q[1], q[0], nose: [q[2]], lips: lips))
            let back = try XCTUnwrap(FaceReader.transform(five))
            for (a, b) in zip(five, FaceReader.template) {
                let r = a.applying(back)
                XCTAssertEqual(r.x, b.x + 0.5, accuracy: 0.01)
                XCTAssertEqual(r.y, 111.5 - b.y, accuracy: 0.01)
            }
        }
        XCTAssertNil(FaceReader.arrange(.zero, .zero, nose: [.zero], lips: [.zero, .zero, .zero]))
    }

    func testPhotoWithoutPeople() throws {
        guard let folder = ProcessInfo.processInfo.environment["SAMPLES"] else { throw XCTSkip("chưa có ảnh mẫu") }
        XCTAssertEqual(try Self.reader.get().read(try XCTUnwrap(image(URL(fileURLWithPath: folder).appendingPathComponent("fruits.jpg")))), [])
    }
}
