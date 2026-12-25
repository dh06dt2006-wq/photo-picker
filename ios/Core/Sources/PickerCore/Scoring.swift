import Foundation

public struct Ranked: Equatable, Sendable {
    public var index: Int
    public var score: Int
    public var reasons: [String]

    public init(index: Int, score: Int, reasons: [String]) {
        self.index = index
        self.score = score
        self.reasons = reasons
    }
}

public enum Scoring {
    static let closedEyes = 0.35

    /// Xếp ảnh trong một nhóm từ tốt nhất đến kém nhất.
    /// - Parameter named: mặt của những người đã đặt tên trong từng ảnh. Nhóm nào có họ thì chỉ xét mặt của họ.
    public static func rank(_ group: PhotoGroup, in photos: [Photo], named: [String: [Face]] = [:]) -> [Ranked] {
        var photos = photos
        if !named.isEmpty, group.members.contains(where: { named[photos[$0].id] != nil }) {
            for i in group.members { photos[i].info.faces = named[photos[i].id] ?? [] }
        }
        let items = group.members.map { ($0, photos[$0]) }
        let maxPixels = items.map(\.1.pixels).max() ?? 1
        if group.isCopy {
            return items.sorted { original($0.1, before: $1.1) }.enumerated().map { n, item in
                let p = item.1
                let why = n == 0 ? "Bản gốc/chất lượng cao nhất"
                    : p.pixels < maxPixels ? "Bản thu nhỏ \(p.width)×\(p.height)" : "Bản lưu lại của cùng bức ảnh"
                let score = 100 * (Double(p.pixels) / Double(max(1, maxPixels))).squareRoot()
                return Ranked(index: item.0, score: Int(score.rounded()), reasons: labels(p) + [why])
            }
        }

        let maxSharp = items.map(\.1.info.sharpness).max() ?? 0
        let maxFaces = items.map(\.1.info.faces.count).max() ?? 0
        let maxQuality = items.compactMap { quality($0.1) }.max() ?? 0
        let useFaces = items.filter { !$0.1.info.faces.isEmpty }.count * 2 >= items.count && maxFaces > 0
        let aesthetics = items.compactMap(\.1.info.aesthetic)
        let meanAesthetic = aesthetics.reduce(0, +) / Double(max(1, aesthetics.count))

        let rows = items.map { index, p -> (Int, Photo, Double, [String]) in
            let sharp = relative(p.info.sharpness, maxSharp, octaves: 3.5)
            let size = relative(Double(p.pixels), Double(maxPixels), octaves: 4)
            let beauty = p.info.aesthetic.map { clamp(0.5 + ($0 - meanAesthetic) / 0.6) } ?? 0.5
            var good: [String] = [], bad: [String] = []
            var total: Double
            if useFaces {
                let complete = Double(p.info.faces.count) / Double(maxFaces)
                let eyes = eyes(p) ?? (p.info.faces.isEmpty ? 0 : 0.6)
                let face = quality(p).map { maxQuality > 0 ? $0 / maxQuality : 0.5 } ?? (p.info.faces.isEmpty ? 0 : 0.5)
                total = 0.22 * sharp + 0.24 * eyes * (0.7 + 0.3 * complete) + 0.24 * face
                    + 0.12 * beauty + 0.10 * p.info.exposure + 0.08 * size
                let known = p.info.faces.compactMap(\.eyes)
                let closed = known.filter { $0 < closedEyes }.count
                if closed > 0 {
                    bad.append(p.info.faces.count == 1 ? "Nhắm mắt" : "\(closed)/\(p.info.faces.count) người nhắm mắt")
                } else if !known.isEmpty, known.count == p.info.faces.count {
                    good.append("Mắt mở")
                }
                if p.info.faces.count < maxFaces { bad.append("Thiếu/khuất mặt") }
                if maxQuality > 0, quality(p) == maxQuality { good.append("Khuôn mặt đẹp nhất") }
            } else {
                total = 0.46 * sharp + 0.28 * beauty + 0.14 * p.info.exposure + 0.12 * size
            }
            total *= 100
            if sharp >= 0.93 { good.append("Nét") } else if sharp < 0.65 { bad.append("Mờ hơn") }
            if p.info.exposure < 0.55 { bad.append("Sáng tối kém") }
            if size < 0.8 { bad.append("Độ phân giải thấp hơn") }
            if let a = p.info.aesthetic, a == aesthetics.max() { good.append("Bố cục đẹp nhất") }
            return (index, p, total, bad + good)
        }.sorted { a, b in
            a.2.rounded() != b.2.rounded() ? a.2 > b.2 : original(a.1, before: b.1)
        }
        return rows.enumerated().map { n, r in
            let reasons = labels(r.1) + (r.3.isEmpty ? [n == 0 ? "Điểm tổng cao nhất" : "Điểm tổng thấp hơn"] : r.3)
            return Ranked(index: r.0, score: Int(r.2.rounded()), reasons: reasons)
        }
    }

    static func labels(_ p: Photo) -> [String] {
        (p.isFavorite ? ["Yêu thích"] : []) + (p.isEdited ? ["Đã chỉnh sửa"] : []) + (p.isUserPick ? ["Bạn đã chọn"] : [])
    }

    static func original(_ a: Photo, before b: Photo) -> Bool {
        if a.pixels != b.pixels { return a.pixels > b.pixels }
        if a.isProtected != b.isProtected { return a.isProtected }
        let ta = a.taken ?? .distantFuture, tb = b.taken ?? .distantFuture
        if ta != tb { return ta < tb }
        if a.bytes != b.bytes { return a.bytes > b.bytes }
        return a.id < b.id
    }

    static func eyes(_ p: Photo) -> Double? {
        let known = p.info.faces.compactMap(\.eyes)
        guard let worst = known.min() else { return nil }
        return (worst + known.reduce(0, +) / Double(known.count)) / 2
    }

    static func quality(_ p: Photo) -> Double? {
        let known = p.info.faces.compactMap(\.quality)
        return known.isEmpty ? nil : known.reduce(0, +) / Double(known.count)
    }

    static func clamp(_ x: Double) -> Double { min(1, max(0, x)) }

    static func relative(_ value: Double, _ best: Double, octaves: Double) -> Double {
        clamp(1 + log2((value + 1e-6) / (best + 1e-6)) / octaves)
    }
}
