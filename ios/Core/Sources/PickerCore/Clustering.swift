import Accelerate
import Foundation

/// Gom các khuôn mặt thành từng người. Cùng thuật toán và ngưỡng với bản máy tính (photopicker/people.py).
public enum Clustering {
    static let join: Float = 0.45       // độ giống trung bình với cả nhóm để coi là một người
    static let joinPoor: Float = 0.52   // mặt mờ, nhỏ, nghiêng: phải giống hơn mới nhận
    static let ask: Float = 0.34        // từ đây đến join thì hỏi người dùng
    static let maxQuestions = 12

    public struct Item {
        public var vector: [Float]
        public var photo: String        // hai mặt trong cùng một ảnh là hai người khác nhau
        public var good: Bool
        public var quality: Double
        public var fixed: Int?          // mã người do người dùng xác nhận
        public var refused: Set<Int>    // các mã người mà người dùng đã gỡ mặt này ra
        public init(vector: [Float], photo: String, good: Bool, quality: Double, fixed: Int? = nil, refused: Set<Int> = []) {
            self.vector = vector
            self.photo = photo
            self.good = good
            self.quality = quality
            self.fixed = fixed
            self.refused = refused
        }
    }

    public struct Result: Equatable {
        public var groups: [(person: Int?, members: [Int])] = []
        public var loose: [Int] = []
        public var questions: [(Int, Int)] = []
        public static func == (a: Result, b: Result) -> Bool {
            a.loose == b.loose && a.groups.map(\.members) == b.groups.map(\.members)
                && a.groups.map(\.person) == b.groups.map(\.person) && a.questions.map { [$0.0, $0.1] } == b.questions.map { [$0.0, $0.1] }
        }
    }

    private struct Cluster {
        var person: Int?
        var members: [Int] = []
        var photos: Set<String> = []
        var count: Float = 0            // số mặt đã cộng vào tổng
        var alive = true
        var stamp = 0
    }

    private struct Edge {
        var score: Float
        var a: Int, b: Int, stampA: Int, stampB: Int
        func before(_ o: Edge) -> Bool { score != o.score ? score > o.score : (a, b) < (o.a, o.b) }
    }

    /// - Parameter apart: các cặp mã người mà người dùng bảo là khác nhau.
    public static func run(_ items: [Item], apart: Set<Set<Int>> = []) -> Result {
        guard let size = items.first?.vector.count, size > 0 else { return Result() }
        let valid = items.indices.filter { items[$0].vector.count == size }
        var clusters: [Cluster] = []
        var sums = [Float](repeating: 0, count: max(64, items.count) * size)

        func add(_ i: Int, to c: Int, counted: Bool = true) {
            clusters[c].members.append(i)
            clusters[c].photos.insert(items[i].photo)
            guard counted else { return }
            clusters[c].count += 1
            for k in 0..<size { sums[c * size + k] += items[i].vector[k] }
        }
        /// Độ giống trung bình của một vector với từng nhóm.
        func scores(_ v: [Float], weight: Float = 1) -> [Float] {
            var out = [Float](repeating: 0, count: clusters.count)
            guard !out.isEmpty else { return out }
            vDSP_mmul(sums, 1, v, 1, &out, 1, vDSP_Length(clusters.count), 1, vDSP_Length(size))
            for c in out.indices { out[c] = clusters[c].count > 0 ? out[c] / (clusters[c].count * weight) : -1 }
            return out
        }
        func nearest(_ i: Int, _ need: Float) -> Int? {
            let s = scores(items[i].vector)
            var best: Int?
            for c in s.indices where clusters[c].alive && s[c] >= need && s[c] > (best.map { s[$0] } ?? -2) {
                if clusters[c].photos.contains(items[i].photo) { continue }
                if let p = clusters[c].person, items[i].refused.contains(p) { continue }
                best = c
            }
            return best
        }

        var byPerson: [Int: Int] = [:]
        for i in valid {
            guard let p = items[i].fixed else { continue }
            if byPerson[p] == nil {
                clusters.append(Cluster(person: p))
                byPerson[p] = clusters.count - 1
            }
            add(i, to: byPerson[p]!)
        }
        let order = valid.filter { items[$0].fixed == nil }.sorted {
            items[$0].quality != items[$1].quality ? items[$0].quality > items[$1].quality : $0 < $1
        }
        for i in order where items[i].good {
            if let c = nearest(i, join) {
                add(i, to: c)
            } else {
                clusters.append(Cluster(person: nil))
                add(i, to: clusters.count - 1)
            }
        }

        // Gộp các nhóm gần nhau nhất trước.
        func refuses(_ a: Int, _ b: Int) -> Bool {
            guard let p = clusters[a].person else { return false }
            return clusters[b].members.contains { items[$0].refused.contains(p) }
        }
        func allowed(_ a: Int, _ b: Int) -> Bool {
            // Chỉ người dùng mới được gộp hai người đã xác nhận.
            !(clusters[a].person != nil && clusters[b].person != nil)
                && clusters[a].photos.isDisjoint(with: clusters[b].photos) && !refuses(a, b) && !refuses(b, a)
        }
        func row(_ c: Int) -> [Float] { Array(sums[c * size..<(c + 1) * size]) }
        var heap: [Edge] = []
        func push(_ e: Edge) {
            heap.append(e)
            var i = heap.count - 1
            while i > 0, heap[i].before(heap[(i - 1) / 2]) {
                heap.swapAt(i, (i - 1) / 2)
                i = (i - 1) / 2
            }
        }
        func pop() -> Edge? {
            guard let top = heap.first else { return nil }
            let last = heap.removeLast()
            if heap.isEmpty { return top }
            heap[0] = last
            var i = 0
            while true {
                var m = i
                for c in [2 * i + 1, 2 * i + 2] where c < heap.count && heap[c].before(heap[m]) { m = c }
                if m == i { return top }
                heap.swapAt(i, m)
                i = m
            }
        }
        func link(_ a: Int, from first: Int) {
            let s = scores(row(a), weight: clusters[a].count)
            for b in first..<max(first, s.count) where b != a && clusters[b].alive && s[b] >= join {
                let (x, y) = (min(a, b), max(a, b))
                push(Edge(score: s[b], a: x, b: y, stampA: clusters[x].stamp, stampB: clusters[y].stamp))
            }
        }
        for a in clusters.indices { link(a, from: a + 1) }
        while let e = pop() {
            guard clusters[e.a].alive, clusters[e.b].alive, clusters[e.a].stamp == e.stampA,
                  clusters[e.b].stamp == e.stampB, allowed(e.a, e.b) else { continue }
            clusters[e.a].members += clusters[e.b].members
            clusters[e.a].photos.formUnion(clusters[e.b].photos)
            clusters[e.a].count += clusters[e.b].count
            clusters[e.a].person = clusters[e.a].person ?? clusters[e.b].person
            for k in 0..<size { sums[e.a * size + k] += sums[e.b * size + k] }
            clusters[e.b].alive = false
            clusters[e.a].stamp += 1
            link(e.a, from: 0)
        }

        var result = Result()
        for i in order where !items[i].good {
            // Không cộng vào tổng: mặt mờ không được làm lệch cả nhóm.
            if let c = nearest(i, joinPoor) { add(i, to: c, counted: false) } else { result.loose.append(i) }
        }
        let live = clusters.indices.filter { clusters[$0].alive }
        let place = Dictionary(uniqueKeysWithValues: live.enumerated().map { ($1, $0) })
        var asks: [(Float, Int, Int)] = []
        for a in live where clusters[a].members.count > 1 {
            let s = scores(row(a), weight: clusters[a].count)
            for b in live where b > a && s[b] >= ask && clusters[b].members.count > 1 {
                if !clusters[a].photos.isDisjoint(with: clusters[b].photos) { continue }
                if let p = clusters[a].person, let q = clusters[b].person, apart.contains([p, q]) { continue }
                asks.append((s[b], place[a]!, place[b]!))
            }
        }
        result.questions = asks.sorted { $0.0 != $1.0 ? $0.0 > $1.0 : ($0.1, $0.2) < ($1.1, $1.2) }
            .prefix(maxQuestions).map { ($0.1, $0.2) }
        result.groups = live.map { c in
            (clusters[c].person, clusters[c].members.sorted {
                items[$0].quality != items[$1].quality ? items[$0].quality > items[$1].quality : $0 < $1
            })
        }
        return result
    }
}
