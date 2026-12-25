import XCTest
@testable import PickerCore

/// Vân mặt trong test là số tự tạo: mỗi "người" là một trục, cộng chút nhiễu.
private func vec(_ person: Int, mix: Int? = nil, amount: Float = 0, noise: Float = 0.03, dice: inout Dice) -> [Float] {
    var v = [Float](repeating: 0, count: 128)
    for i in 0..<128 { v[i] = (Float(dice.next(2001)) / 1000 - 1) * noise }
    v[person] += 1
    if let mix { v[mix] += amount }
    let n = v.reduce(0) { $0 + $1 * $1 }.squareRoot()
    return v.map { $0 / n }
}

private func dot(_ a: [Float], _ b: [Float]) -> Float { zip(a, b).reduce(0) { $0 + $1.0 * $1.1 } }

final class ClusteringTests: XCTestCase {
    var dice = Dice(7)

    func v(_ p: Int, mix: Int? = nil, amount: Float = 0, noise: Float = 0.03) -> [Float] {
        vec(p, mix: mix, amount: amount, noise: noise, dice: &dice)
    }
    func items(_ vectors: [[Float]], photo: [String]? = nil, good: [Bool]? = nil) -> [Clustering.Item] {
        vectors.enumerated().map { i, v in .init(vector: v, photo: photo?[i] ?? "\(i)", good: good?[i] ?? true, quality: 1) }
    }
    func sets(_ r: Clustering.Result) -> [[Int]] { r.groups.map { $0.members.sorted() }.sorted { $0[0] < $1[0] } }

    func testPeopleAreSeparated() {
        let r = Clustering.run(items((0..<15).map { v($0 / 5) }))
        XCTAssertEqual(sets(r), [Array(0..<5), Array(5..<10), Array(10..<15)])
        XCTAssertTrue(r.loose.isEmpty && r.questions.isEmpty)
    }

    func testOneLookalikeDoesNotGlueTwoPeople() {
        let bridge = v(0, mix: 1, amount: 1, noise: 0)
        let vectors = (0..<12).map { v($0 / 6) } + [bridge]
        XCTAssertGreaterThan(min(dot(bridge, vectors[0]), dot(bridge, vectors[6])), Clustering.join)
        XCTAssertFalse(Clustering.run(items(vectors)).groups.contains { $0.members.contains(0) && $0.members.contains(6) })
    }

    func testTwoFacesInOnePhotoAreTwoPeople() {
        XCTAssertEqual(sets(Clustering.run(items([v(0), v(0)], photo: ["a", "a"]))), [[0], [1]])
    }

    func testPoorFacesNeverFoundAPerson() {
        let r = Clustering.run(items([v(0), v(0), v(0), v(3)], good: [true, true, false, false]))
        XCTAssertEqual(sets(r), [[0, 1, 2]])
        XCTAssertEqual(r.loose, [3])
    }

    func testUnsurePairIsAskedUntilToldApart() {
        var all = items((0..<3).map { _ in v(0) } + (0..<3).map { _ in v(1, mix: 0, amount: 0.44, noise: 0.01) })
        let r = Clustering.run(all)
        XCTAssertEqual(r.groups.count, 2)
        XCTAssertEqual(r.questions.count, 1)
        for i in all.indices { all[i].fixed = i < 3 ? 10 : 11 }
        XCTAssertEqual(Clustering.run(all).questions.count, 1)
        XCTAssertEqual(Clustering.run(all, apart: [[10, 11]]).questions.count, 0)
    }

    func testUserDecisionsWin() {
        var same = items((0..<4).map { _ in v(0) })
        for i in same.indices { same[i].fixed = i / 2 }
        XCTAssertEqual(sets(Clustering.run(same)), [[0, 1], [2, 3]])
        same[2].fixed = nil
        same[3].fixed = nil
        same[0].fixed = 5
        same[1].fixed = 5
        same[3].refused = [5]
        XCTAssertFalse(Clustering.run(same).groups.contains { $0.person == 5 && $0.members.contains(3) })
    }

    func testEmptyAndBrokenVectors() {
        XCTAssertEqual(Clustering.run([]), Clustering.Result())
        XCTAssertEqual(sets(Clustering.run(items([v(0), [], v(0)]))), [[0, 2]])
    }

    func testTwentyThousandFacesAreFast() {
        let all = items((0..<20_000).map { i in
            var x = vec(i % 100, noise: 0.05, dice: &dice)
            // 1.500 người: 100 trục, mỗi trục 15 biến thể ở phần còn lại.
            x[100 + i / 100 % 15] += 1.3
            let n = x.reduce(0) { $0 + $1 * $1 }.squareRoot()
            return x.map { $0 / n }
        })
        let start = Date()
        let r = Clustering.run(all)
        print("CALIBRATE gom 20000 mặt", Date().timeIntervalSince(start), "s,", r.groups.count, "nhóm")
        XCTAssertLessThan(Date().timeIntervalSince(start), 30)
    }
}

final class PeopleStoreTests: XCTestCase {
    var folder: URL!
    var store: PeopleStore!
    var dice = Dice(9)

    override func setUpWithError() throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString).appendingPathComponent("Nguoi")
        store = PeopleStore(folder: folder, version: "1")
        try store.enable()
    }
    override func tearDown() { try? FileManager.default.removeItem(at: folder.deletingLastPathComponent()) }

    func face(_ person: Int, eyes: Double = 0.9) -> FaceRecord {
        FaceRecord(x: 0, y: 0, width: 0.2, height: 0.2, good: true, quality: 1,
                   vector: vector(vec(person, dice: &dice)), face: Face(eyes: eyes, quality: 0.5))
    }
    func fill(_ cast: [String: [Int]]) throws -> Set<String> {
        for (photo, people) in cast { try store.put(photo, modified: nil, reduced: false, faces: people.map { face($0) }) }
        return Set(cast.keys)
    }
    func photos(_ p: PeopleStore.Person) -> Set<String> { Set(p.faces.map(\.photo)) }

    func testOffByDefaultAndErasedCompletely() throws {
        try store.erase()
        XCTAssertFalse(FileManager.default.fileExists(atPath: folder.path))
        XCTAssertFalse(PeopleStore(folder: folder, version: "1").isEnabled)
        try store.put("a", modified: nil, reduced: false, faces: [face(0)])
        try store.flush()
        XCTAssertFalse(FileManager.default.fileExists(atPath: folder.path), "đang tắt thì không được ghi gì")
        try store.enable()
        XCTAssertEqual(store.group(["a"]).all, [])
    }

    func testNamesSurviveRestartAndNewPhotos() throws {
        var all = try fill(["a": [0], "b": [0], "c": [1]])
        let an = try XCTUnwrap(store.group(all).shown.first)
        try store.rename(an, "  Bà \n Ngoại ")
        all.formUnion(try fill(["d": [0], "e": [1]]))
        try store.flush()
        let again = PeopleStore(folder: folder, version: "1")
        let named = again.group(all).named
        XCTAssertEqual(named.map(\.name), ["Bà Ngoại"])
        XCTAssertEqual(photos(named[0]), ["a", "b", "d"])
        XCTAssertEqual(Set(again.namedFaces(again.group(all)).keys), ["a", "b", "d"])
    }

    func testMergeRemoveHide() throws {
        let all = try fill(["a": [0], "b": [0], "c": [1], "d": [1]])
        var people = store.group(all).shown
        try store.rename(try XCTUnwrap(people.first { photos($0).contains("c") }), "Bình")
        people = store.group(all).shown
        let binh = try XCTUnwrap(people.first { $0.name == "Bình" }), an = try XCTUnwrap(people.first { $0.name == nil })
        try store.merge(an, binh)
        people = store.group(all).shown
        XCTAssertEqual(people.map(\.name), ["Bình"])
        XCTAssertEqual(photos(people[0]), all)
        try store.remove(PeopleStore.FaceID(photo: "d", index: 0), from: people[0])
        try store.hide(store.group(all).shown[0], true)
        people = store.group(all).shown
        XCTAssertEqual(photos(people[0]), ["a", "b", "c"])
        XCTAssertTrue(people[0].isHidden)
        XCTAssertEqual(store.group(all).named, [])
    }

    func testDecisionsFollowTheFaceWhenAPhotoIsReadAgain() throws {
        let all = try fill(["a": [0, 1], "b": [0]])
        try store.rename(try XCTUnwrap(store.group(all).shown.first), "An")
        // Bấm yêu thích làm ngày sửa đổi; lần đọc lại Vision trả các mặt theo thứ tự khác.
        try store.put("a", modified: Date(), reduced: false, faces: [face(1), face(0)])
        let an = try XCTUnwrap(store.group(all).named.first)
        XCTAssertTrue(an.faces.contains(PeopleStore.FaceID(photo: "a", index: 1)))
        XCTAssertFalse(an.faces.contains(PeopleStore.FaceID(photo: "a", index: 0)))
    }

    func testDeletedPhotosLeaveNothingBehind() throws {
        let all = try fill(["a": [0], "b": [0], "c": [1]])
        try store.rename(try XCTUnwrap(store.group(all).shown.first), "An")
        try store.compact(keeping: ["c"])
        let again = PeopleStore(folder: folder, version: "1")
        XCTAssertEqual(again.group(all).named, [])
        XCTAssertEqual(again.group(all).all.count, 1)
        XCTAssertFalse(again.isKnown("a", modified: nil, wantsFull: false))
        XCTAssertTrue(again.isKnown("c", modified: nil, wantsFull: false))
    }

    func testNamedPersonDecidesTheBestPhoto() {
        let stranger = Face(eyes: 0.05, quality: 0.5), open = Face(eyes: 0.95, quality: 0.5)
        let photos = [photo("a", scene(1), faces: [open, open]), photo("b", scene(1), faces: [open, stranger])]
        let group = PhotoGroup(members: [0, 1], isCopy: false, doubt: nil)
        XCTAssertEqual(Scoring.rank(group, in: photos)[0].index, 0)
        // Con tôi mở mắt ở ảnh b và nhắm mắt ở ảnh a.
        XCTAssertEqual(Scoring.rank(group, in: photos, named: ["a": [stranger], "b": [open]])[0].index, 1)
        XCTAssertEqual(Scoring.rank(group, in: photos, named: ["b": [open]])[0].index, 1, "ảnh không thấy con tôi thì xếp sau")
        XCTAssertEqual(Scoring.rank(group, in: photos, named: ["x": [open]])[0].index, 0, "nhóm khác không bị ảnh hưởng")
    }
}
