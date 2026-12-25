import XCTest
@testable import PickerCore

/// Bộ sinh số ngẫu nhiên cố định để test luôn cho cùng kết quả.
struct Dice {
    var state: UInt64
    init(_ seed: UInt64) { state = seed &* 0x9E3779B97F4A7C15 | 1 }
    mutating func next(_ n: Int) -> Int {
        state ^= state << 13
        state ^= state >> 7
        state ^= state << 17
        return Int(state % UInt64(n))
    }
}

func scene(_ seed: UInt64, _ w: Int = 512, _ h: Int = 384) -> GrayImage {
    var dice = Dice(seed), p = [UInt8](repeating: UInt8(80 + dice.next(80)), count: w * h)
    for _ in 0..<60 {
        let x0 = dice.next(w), y0 = dice.next(h), dx = 10 + dice.next(90), dy = 10 + dice.next(90), v = UInt8(dice.next(256))
        for y in y0..<min(h, y0 + dy) { for x in x0..<min(w, x0 + dx) { p[y * w + x] = v } }
    }
    return GrayImage(width: w, height: h, pixels: p)!
}

/// Làm mờ thật: mỗi điểm là trung bình của ô 7×7 quanh nó.
func blurred(_ g: GrayImage) -> GrayImage {
    let r = 3
    var out = [UInt8](repeating: 0, count: g.width * g.height)
    for y in 0..<g.height {
        for x in 0..<g.width {
            var sum = 0, n = 0
            for yy in max(0, y - r)...min(g.height - 1, y + r) {
                for xx in max(0, x - r)...min(g.width - 1, x + r) {
                    sum += Int(g.pixels[yy * g.width + xx])
                    n += 1
                }
            }
            out[y * g.width + x] = UInt8(sum / n)
        }
    }
    return GrayImage(width: g.width, height: g.height, pixels: out)!
}

func vector(_ values: [Float]) -> Data { values.withUnsafeBytes { Data($0) } }

func photo(_ id: String, _ image: GrayImage, at seconds: Double? = 0, print: [Float] = [1, 0, 0],
           faces: [Face] = [], textual: Bool = false, change: (inout Photo) -> Void = { _ in }) -> Photo {
    var p = Photo(id: id, taken: seconds.map { Date(timeIntervalSince1970: $0) }, width: image.width, height: image.height,
                  info: Measurements(print: vector(print), tiny: image.tiny, hash: image.perceptualHash,
                                     sharpness: image.sharpness, exposure: image.exposure, aesthetic: nil,
                                     faces: faces, isTextual: textual))
    change(&p)
    return p
}

func ids(_ groups: [PhotoGroup], _ photos: [Photo]) -> [Set<String>] {
    groups.map { Set($0.members.map { photos[$0].id }) }
}

final class ImageTests: XCTestCase {
    func testSharpBeatsBlurred() {
        XCTAssertGreaterThan(scene(1).sharpness, 4 * blurred(scene(1)).sharpness)
    }

    func testExposure() {
        func flat(_ v: UInt8) -> Double { GrayImage(width: 10, height: 10, pixels: [UInt8](repeating: v, count: 100))!.exposure }
        XCTAssertEqual(flat(128), 1)
        XCTAssertEqual(flat(255), 0)
        XCTAssertEqual(flat(1), 0)
    }

    func testHashSurvivesResizeAndTellsScenesApart() {
        let a = scene(1)
        XCTAssertLessThanOrEqual((a.perceptualHash ^ a.resized(200, 150).perceptualHash).nonzeroBitCount, Grouping.hashBits)
        XCTAssertGreaterThan((a.perceptualHash ^ scene(2).perceptualHash).nonzeroBitCount, 12)
    }

    func testRejectsBadBuffers() {
        XCTAssertNil(GrayImage(width: 0, height: 0, pixels: []))
        XCTAssertNil(GrayImage(width: 2, height: 2, pixels: [1]))
        XCTAssertEqual(GrayImage(width: 2, height: 2, pixels: [1, 1, 1, 1])!.sharpness, 0)
    }
}

final class GroupingTests: XCTestCase {
    func testCopiesFoundAcrossYears() {
        let a = scene(1)
        let photos = [photo("goc", a, at: 0), photo("khac", scene(2), at: 5e8, print: [0, 1, 0]),
                      photo("zalo", a.resized(256, 192), at: 9e8, print: [0, 0, 1])]
        let groups = Grouping.groups(photos, level: .normal)
        XCTAssertEqual(ids(groups, photos), [["goc", "zalo"]])
        XCTAssertTrue(groups[0].isCopy)
        XCTAssertEqual(photos[Scoring.rank(groups[0], in: photos)[0].index].id, "goc")
    }

    func testSimilarNeedsNearbyTime() {
        func run(_ gap: Double, _ d: Float) -> Int {
            Grouping.groups([photo("a", scene(1), print: [0, 0]), photo("b", scene(2), at: gap, print: [d, 0])], level: .normal).count
        }
        XCTAssertEqual(run(3, 0.3), 1)
        XCTAssertEqual(run(3, 0.6), 0)
        XCTAssertEqual(run(100, 0.45), 0, "chụp cách xa hơn thì phải giống hơn")
        XCTAssertEqual(run(100, 0.3), 1)
        XCTAssertEqual(run(4000, 0), 0)
    }

    func testDocumentPagesAndScreenshotsStayApart() {
        let pages = (0..<4).map { photo("\($0)", scene(UInt64($0) + 1), at: Double($0), print: [0], textual: true) }
        XCTAssertEqual(Grouping.groups(pages, level: .loose), [])
        let shots = (0..<4).map { photo("\($0)", scene(UInt64($0) + 1), at: Double($0), print: [0]) { $0.isScreenshot = true } }
        XCTAssertEqual(Grouping.groups(shots, level: .loose), [])
    }

    func testScreenshotsDifferingInOneLineStayApart() {
        let a = scene(3)
        var p = a.pixels
        for y in 200..<212 { for x in 60..<300 { p[y * a.width + x] = 255 - p[y * a.width + x] } }
        let photos = [photo("a", a) { $0.isScreenshot = true },
                      photo("b", GrayImage(width: a.width, height: a.height, pixels: p)!, at: 1) { $0.isScreenshot = true }]
        XCTAssertEqual(Grouping.groups(photos, level: .loose), [])
    }

    func testChainDoesNotDragDifferentEndsTogether() {
        let photos = (0..<8).map { photo("\($0)", scene(UInt64($0) + 1), at: Double($0), print: [Float($0) * 0.3, 0]) }
        for g in Grouping.groups(photos, level: .normal) {
            let x = g.members.map { Float($0) * 0.3 }
            XCTAssertLessThanOrEqual(x.max()! - x.min()!, 0.63)
        }
    }

    func testPlainImagesAreNotCopies() {
        let flat = { (v: UInt8) in GrayImage(width: 64, height: 64, pixels: [UInt8](repeating: v, count: 4096))! }
        let photos = [photo("a", flat(100), at: nil), photo("b", flat(101), at: nil)]
        XCTAssertEqual(Grouping.groups(photos, level: .loose), [])
    }

    func testBrokenVectorsNeverMatch() {
        let photos = [photo("a", scene(1), print: []), photo("b", scene(2), at: 1, print: []),
                      photo("c", scene(3), at: 2, print: [1, 2])]
        XCTAssertEqual(Grouping.groups(photos, level: .loose), [])
        XCTAssertEqual(Grouping.groups([], level: .normal), [])
    }

    func testDoubtfulAndCloudGroupsAreLeftToTheUser() {
        var photos = [photo("a", scene(1), print: [0]), photo("b", scene(2), at: 1, print: [0.49])]
        XCTAssertNotNil(Grouping.groups(photos, level: .normal)[0].doubt)
        photos[1].info.print = vector([0.1])
        XCTAssertNil(Grouping.groups(photos, level: .normal)[0].doubt)
        photos[1].isReduced = true
        XCTAssertNotNil(Grouping.groups(photos, level: .normal)[0].doubt)
    }

    func testCanBeStopped() {
        let photos = [photo("a", scene(1)), photo("b", scene(1))]
        XCTAssertThrowsError(try Grouping.groups(photos, level: .normal) { _ in throw Stopped() })
    }

    func testTenThousandPhotosAreFast() {
        var dice = Dice(7)
        let base = photo("x", scene(1))
        let photos = (0..<10_000).map { i -> Photo in
            var p = base
            p.id = "\(i)"
            p.taken = Date(timeIntervalSince1970: Double(i / 4) * 1000 + Double(i % 4))
            p.info.hash = UInt64(dice.next(Int.max)) << 1 ^ UInt64(dice.next(Int.max))
            p.info.print = vector((0..<768).map { $0 == (i / 4) % 768 ? 1 : 0 })
            return p
        }
        let start = Date()
        XCTAssertEqual(Grouping.groups(photos, level: .normal).count, 2500)
        XCTAssertLessThan(Date().timeIntervalSince(start), 60)
    }
}

final class ScoringTests: XCTestCase {
    let group = PhotoGroup(members: [0, 1], isCopy: false, doubt: nil)

    func best(_ a: Photo, _ b: Photo) -> (String, [Ranked]) {
        let r = Scoring.rank(group, in: [a, b])
        return ([a, b][r[0].index].id, r)
    }

    func testSharpWins() {
        let (id, r) = best(photo("mo", blurred(scene(1))), photo("net", scene(1)))
        XCTAssertEqual(id, "net")
        XCTAssertTrue(r[1].reasons.contains("Mờ hơn"))
    }

    func testOpenEyesWin() {
        let (id, r) = best(photo("nham", scene(1), faces: [Face(eyes: 0.05, quality: 0.5)]),
                           photo("mo", scene(1), faces: [Face(eyes: 0.9, quality: 0.5)]))
        XCTAssertEqual(id, "mo")
        XCTAssertTrue(r[1].reasons.contains("Nhắm mắt"))
    }

    func testMissingPersonLoses() {
        let f = Face(eyes: 0.9, quality: 0.5)
        XCTAssertEqual(best(photo("mot", scene(1), faces: [f]), photo("hai", scene(1), faces: [f, f])).0, "hai")
    }

    func testUnknownEyesAreNotCalledOpen() {
        let r = best(photo("a", scene(1), faces: [Face(eyes: nil, quality: 0.5)]),
                     photo("b", scene(1), faces: [Face(eyes: nil, quality: 0.4)])).1
        XCTAssertFalse(r.flatMap(\.reasons).contains("Mắt mở"))
    }

    func testScoresStayInRange() {
        for r in best(photo("a", scene(1)), photo("b", blurred(scene(2)))).1 { XCTAssertTrue((0...100).contains(r.score)) }
    }
}

final class PlanTests: XCTestCase {
    let a = photo("a", scene(1)), b = photo("b", scene(1)), c = photo("c", scene(1))
    func now(_ photos: [Photo]) -> [String: Plan.Current] {
        Dictionary(uniqueKeysWithValues: photos.map { ($0.id, .init(modified: $0.modified, isFavorite: $0.isFavorite)) })
    }

    func testProtectedPhotosAreAlwaysKept() {
        let changes: [(inout Photo) -> Void] = [{ $0.isFavorite = true }, { $0.isEdited = true }, { $0.isUserPick = true }]
        for change in changes {
            let photos = [a, photo("b", blurred(scene(1)), change: change)]
            let g = PhotoGroup(members: [0, 1], isCopy: false, doubt: nil)
            XCTAssertEqual(Plan.suggestedKeep(g, ranking: Scoring.rank(g, in: photos), in: photos), ["a", "b"])
        }
    }

    func testDoubtKeepsEverything() {
        let g = PhotoGroup(members: [0, 1], isCopy: false, doubt: "?")
        XCTAssertEqual(Plan.suggestedKeep(g, ranking: Scoring.rank(g, in: [a, b]), in: [a, b]), ["a", "b"])
    }

    func testNormalDelete() {
        XCTAssertEqual(Plan.deletions(groups: [[a, b, c]], keep: [["a"]], current: now([a, b, c])).delete, ["b", "c"])
    }

    func testNeverEmptiesAGroup() {
        for keep in [Set<String>(), ["la"]] {
            let r = Plan.deletions(groups: [[a, b]], keep: [keep], current: now([a, b]))
            XCTAssertEqual(r, .init(delete: [], skipped: 2))
        }
    }

    func testNothingDeletedWhenKeptPhotoIsGoneOrChanged() {
        XCTAssertEqual(Plan.deletions(groups: [[a, b]], keep: [["a"]], current: now([b])).delete, [])
        var edited = a
        edited.modified = Date()
        XCTAssertEqual(Plan.deletions(groups: [[a, b]], keep: [["a"]], current: now([edited, b])).delete, [])
    }

    func testChangedOrNewlyFavoritedPhotoIsSpared() {
        var edited = b, loved = c
        edited.modified = Date()
        loved.isFavorite = true
        XCTAssertEqual(Plan.deletions(groups: [[a, b, c]], keep: [["a"]], current: now([a, edited, loved])),
                       .init(delete: [], skipped: 2))
    }
}

final class StoreTests: XCTestCase {
    var folder: URL!
    override func setUp() { folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString) }
    override func tearDown() { try? FileManager.default.removeItem(at: folder) }

    func entry(_ date: Date? = nil) -> Store.Entry { .init(modified: date, reduced: false, info: photo("x", scene(1)).info) }

    func testSurvivesRestartAndIgnoresEditedPhotos() throws {
        let store = try Store(folder: folder, version: "1"), day = Date(timeIntervalSince1970: 1000)
        for i in 0..<450 { try store.put("\(i)", entry(day)) }
        // Chưa gọi flush: như thể app bị tắt đột ngột. Hai đợt 200 ảnh đầu phải còn.
        let again = try Store(folder: folder, version: "1")
        XCTAssertEqual(again.entry("5", modified: day), entry(day))
        XCTAssertNil(again.entry("5", modified: Date()))
        XCTAssertNil(again.entry("449", modified: day))
    }

    func testNewVersionDropsOldResults() throws {
        let store = try Store(folder: folder, version: "1")
        try store.put("a", entry())
        try store.flush()
        XCTAssertNil(try Store(folder: folder, version: "2").entry("a", modified: nil))
        XCTAssertNil(try Store(folder: folder, version: "1").entry("a", modified: nil))
    }

    func testCorruptFileIsIgnored() throws {
        let store = try Store(folder: folder, version: "1")
        try store.put("a", entry())
        try store.flush()
        try Data("hong".utf8).write(to: folder.appendingPathComponent("do-1-00000002.plist"))
        try Data("hong".utf8).write(to: folder.appendingPathComponent("lua-chon.plist"))
        XCTAssertNotNil(try Store(folder: folder, version: "1").entry("a", modified: nil))
    }

    func testCompactForgetsDeletedPhotos() throws {
        let store = try Store(folder: folder, version: "1")
        for id in ["a", "b"] { try store.put(id, entry()); try store.flush() }
        try store.compact(keeping: ["b"])
        let again = try Store(folder: folder, version: "1")
        XCTAssertNil(again.entry("a", modified: nil))
        XCTAssertNotNil(again.entry("b", modified: nil))
    }

    func testChoicesAndErase() throws {
        let store = try Store(folder: folder, version: "1")
        try store.setChoice(Plan.key(["b", "a"]), keep: ["a"])
        XCTAssertEqual(try Store(folder: folder, version: "1").choice(Plan.key(["a", "b"])), ["a"])
        try store.eraseAll()
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder.path), [])
        XCTAssertNil(try Store(folder: folder, version: "1").choice(Plan.key(["a", "b"])))
    }
}
