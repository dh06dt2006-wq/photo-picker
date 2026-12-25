import Foundation

public enum Level: String, CaseIterable, Codable, Sendable {
    case strict, normal, loose

    /// Khoảng cách tối đa giữa hai vector ảnh. Số đo của Vision bản 2, chỉnh bằng VisionTests.
    var maxDistance: Float {
        switch self {
        case .strict: return 0.35
        case .normal: return 0.50
        case .loose: return 0.65
        }
    }
}

public struct PhotoGroup: Identifiable, Equatable, Sendable {
    public var members: [Int]
    public var isCopy: Bool
    /// Lý do app không dám tự chọn; khi có thì mặc định giữ cả nhóm.
    public var doubt: String?
    public var id: Int { members[0] }

    public init(members: [Int], isCopy: Bool, doubt: String?) {
        self.members = members
        self.isCopy = isCopy
        self.doubt = doubt
    }
}

public struct Stopped: Error {
    public init() {}
}

public enum Grouping {
    static let burstSeconds: TimeInterval = 20
    static let nearbySeconds: TimeInterval = 180
    static let hashBits = 6
    static let doubtMargin: Float = 0.04
    static let linkSlack: Float = 0.12

    public static func groups(_ photos: [Photo], level: Level) -> [PhotoGroup] {
        groups(photos, level: level, tick: { _ in })
    }

    /// Hai loại liên kết: bản sao thật (so điểm ảnh, bất kể ngày chụp) và ảnh gần giống
    /// (chụp gần giờ nhau và Vision thấy giống). Ảnh chụp màn hình, giấy tờ chỉ nhận loại đầu.
    public static func groups(_ photos: [Photo], level: Level,
                              tick: (Double) throws -> Void) rethrows -> [PhotoGroup] {
        let n = photos.count
        guard n > 1 else { return [] }
        var root = Array(0..<n)
        var members = root.map { [$0] }
        var similar = Set<Int>()
        var doubt: [Int: String] = [:]

        func merge(_ a: Int, _ b: Int, similar isSimilar: Bool, doubt why: String? = nil) {
            var a = root[a], b = root[b]
            if a == b { return }
            if members[a].count < members[b].count { swap(&a, &b) }
            for m in members[b] { root[m] = a }
            members[a] += members[b]
            members[b] = []
            if similar.remove(b) != nil || isSimilar { similar.insert(a) }
            if let d = why ?? doubt.removeValue(forKey: b), doubt[a] == nil { doubt[a] = d }
        }

        // 1. Bản sao
        let hashes = photos.map(\.info.hash)
        for i in 0..<n {
            if i % 256 == 0 { try tick(0.5 * Double(i) / Double(n)) }
            let h = hashes[i]
            for j in (i + 1)..<max(n, i + 1) where (h ^ hashes[j]).nonzeroBitCount <= hashBits {
                if root[i] != root[j], isCopy(photos[i], photos[j]) { merge(i, j, similar: false) }
            }
        }

        // 2. Ảnh gần giống, cặp giống nhất được nối trước
        let prints = photos.map { Vector($0.info.print) }
        let limit = level.maxDistance
        let order = (0..<n).filter { photos[$0].taken != nil && !copiesOnly(photos[$0]) }
            .sorted { photos[$0].taken! < photos[$1].taken! }
        var pairs: [(d: Float, need: Float, a: Int, b: Int)] = []
        for (k, a) in order.enumerated() {
            if k % 256 == 0 { try tick(0.5 + 0.4 * Double(k) / Double(max(1, order.count))) }
            for b in order[(k + 1)...] {
                let gap = photos[b].taken!.timeIntervalSince(photos[a].taken!)
                if gap > nearbySeconds { break }
                let together = gap <= burstSeconds || (photos[a].burst != nil && photos[a].burst == photos[b].burst)
                let need = together ? limit : limit * 0.75
                let d = prints[a].distance(prints[b])
                if d <= need { pairs.append((d, need, a, b)) }
            }
        }
        pairs.sort { ($0.d, $0.a, $0.b) < ($1.d, $1.a, $1.b) }
        for (k, p) in pairs.enumerated() {
            if k % 256 == 0 { try tick(0.9 + 0.1 * Double(k) / Double(pairs.count)) }
            let ra = root[p.a], rb = root[p.b]
            if ra == rb { continue }
            // Mọi cặp trong nhóm mới đều phải đủ giống, để A~B~C~D không kéo A và D về một nhóm.
            let fits = members[ra].allSatisfy { x in
                members[rb].allSatisfy { prints[x].distance(prints[$0]) <= limit + linkSlack }
            }
            if fits { merge(p.a, p.b, similar: true, doubt: p.d > p.need - doubtMargin ? "Chỉ hơi giống nhau" : nil) }
        }

        return (0..<n).filter { members[$0].count > 1 }.map { r in
            let m = members[r].sorted()
            var why = doubt[r]
            if similar.contains(r), m.contains(where: { photos[$0].isReduced }) {
                why = why ?? "Có ảnh gốc nằm trên iCloud nên chưa so được độ nét"
            }
            return PhotoGroup(members: m, isCopy: !similar.contains(r), doubt: why)
        }.sorted { $0.id < $1.id }
    }

    static func copiesOnly(_ p: Photo) -> Bool { p.isScreenshot || p.info.isTextual }

    /// Cùng một bức, chỉ khác cỡ hay độ nén.
    static func isCopy(_ a: Photo, _ b: Photo) -> Bool {
        let ratio = log((Double(a.width) / Double(a.height)) / (Double(b.width) / Double(b.height)))
        guard abs(ratio) < 0.02 else { return false }
        if a.info.tiny == b.info.tiny { return true }
        guard let x = detail(a.info.tiny), let y = detail(b.info.tiny) else { return false }
        let careful = copiesOnly(a) || copiesOnly(b)
        let same = zip(x, y).reduce(0) { $0 + $1.0 * $1.1 } / Float(x.count)
        guard same >= (careful ? 0.985 : 0.95) else { return false }
        // Khác nhau tập trung ở một chỗ (một dòng chữ, một nét mặt) thì không phải bản sao.
        let difference = zip(x, y).map { ($0 - $1) * ($0 - $1) }
        return blur(difference, radius: 3).max()! < (careful ? 0.25 : 1)
    }

    /// Chi tiết ảnh sau khi bỏ sáng tối tổng thể, chuẩn hoá về trung bình 0 và độ lệch 1.
    static func detail(_ tiny: Data) -> [Float]? {
        let side = GrayImage.tinySide
        guard tiny.count == side * side else { return nil }
        let raw = tiny.map(Float.init)
        var v = zip(raw, blur(blur(raw, radius: 5), radius: 5)).map { $0 - $1 }
        let mean = v.reduce(0, +) / Float(v.count)
        let std = (v.reduce(0) { $0 + ($1 - mean) * ($1 - mean) } / Float(v.count)).squareRoot()
        // Ảnh trơn một màu: không có gì để so, coi là không giống cho an toàn.
        guard std > 1 else { return nil }
        for i in v.indices { v[i] = (v[i] - mean) / std }
        return v
    }

    private static func blur(_ v: [Float], radius r: Int) -> [Float] {
        let side = GrayImage.tinySide
        func pass(_ v: [Float], step: Int, line: Int) -> [Float] {
            var out = v
            for l in 0..<side {
                for i in 0..<side {
                    let lo = max(0, i - r), hi = min(side - 1, i + r)
                    var s: Float = 0
                    for k in lo...hi { s += v[l * line + k * step] }
                    out[l * line + i * step] = s / Float(hi - lo + 1)
                }
            }
            return out
        }
        return pass(pass(v, step: 1, line: side), step: side, line: 1)
    }
}

/// Vector đã giải mã sẵn để tính khoảng cách nhanh.
struct Vector {
    let values: [Float]

    init(_ data: Data) {
        values = data.withUnsafeBytes { raw in
            (0..<raw.count / 4).map { raw.loadUnaligned(fromByteOffset: $0 * 4, as: Float.self) }
        }
    }

    func distance(_ other: Vector) -> Float {
        guard values.count == other.values.count, !values.isEmpty else { return .infinity }
        var s: Float = 0
        values.withUnsafeBufferPointer { a in
            other.values.withUnsafeBufferPointer { b in
                for i in 0..<a.count {
                    let d = a[i] - b[i]
                    s += d * d
                }
            }
        }
        return s.squareRoot()
    }
}
