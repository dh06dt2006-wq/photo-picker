import Foundation

/// Một khuôn mặt tìm thấy trong ảnh.
public struct FaceRecord: Codable, Equatable, Sendable {
    /// Vị trí theo tỉ lệ 0...1, gốc ở góc trên bên trái.
    public var x: Double, y: Double, width: Double, height: Double
    /// Đủ rõ để tạo thành một người mới.
    public var good: Bool
    public var quality: Double
    /// 128 số Float32, độ dài 1.
    public var vector: Data
    /// Mắt và chất lượng, để chấm điểm ảnh theo người này.
    public var face: Face

    public init(x: Double, y: Double, width: Double, height: Double, good: Bool, quality: Double, vector: Data, face: Face) {
        self.x = x
        self.y = y
        self.width = width
        self.height = height
        self.good = good
        self.quality = quality
        self.vector = vector
        self.face = face
    }

    public var values: [Float] { Vector(vector).values }
}

/// Dữ liệu nhận diện người. Chỉ tồn tại khi người dùng bật; tắt là xoá cả thư mục.
/// iOS mã hoá các file này, chỉ mở được khi máy đã mở khoá, và không đưa vào bản sao lưu.
public final class PeopleStore: @unchecked Sendable {
    public struct FaceID: Codable, Hashable, Sendable {
        public var photo: String
        public var index: Int
        public init(photo: String, index: Int) {
            self.photo = photo
            self.index = index
        }
    }

    public struct Person: Identifiable, Equatable, Sendable {
        /// Vị trí trong lần gom này; đổi sau mỗi lần gom lại.
        public var id: Int
        public var person: Int?
        public var name: String?
        public var isHidden: Bool
        public var faces: [FaceID]
    }

    public struct People: Equatable, Sendable {
        public var all: [Person] = []
        public var loose = 0
        public var questions: [[Int]] = []
        public init() {}
        /// Người xuất hiện từ hai ảnh trở lên hoặc đã có tên; có tên đứng trước, người bị ẩn đứng cuối.
        public var shown: [Person] {
            all.filter { $0.faces.count > 1 || $0.name != nil }.sorted {
                if $0.isHidden != $1.isHidden { return !$0.isHidden }
                if ($0.name == nil) != ($1.name == nil) { return $0.name != nil }
                return $0.faces.count != $1.faces.count ? $0.faces.count > $1.faces.count : $0.id < $1.id
            }
        }
        public var named: [Person] { shown.filter { $0.name != nil && !$0.isHidden } }
    }

    private struct Entry: Codable {
        var modified: Date?
        var reduced: Bool
        var faces: [FaceRecord]
    }

    private struct Label: Codable { var name: String?, hidden = false }
    private struct Link: Codable, Hashable { var face: FaceID, person: Int }
    private struct Decisions: Codable {
        var next = 1
        var people: [Int: Label] = [:]
        var confirmed: [Link] = []
        var refused: [Link] = []
        var apart: [[Int]] = []
    }

    private let folder: URL
    private let version: String
    private let lock = NSRecursiveLock()
    private var entries: [String: Entry] = [:]
    private var decisions = Decisions()
    private var unsaved = 0
    private var on = false

    public init(folder: URL, version: String) {
        self.folder = folder
        self.version = version
        guard FileManager.default.fileExists(atPath: folder.path) else { return }
        on = true
        if let d = try? Data(contentsOf: decisionsFile),
           let saved = try? PropertyListDecoder().decode(Decisions.self, from: d) { decisions = saved }
        if let d = try? Data(contentsOf: facesFile),
           let saved = try? PropertyListDecoder().decode([String: Entry].self, from: d) { entries = saved }
    }

    private var facesFile: URL { folder.appendingPathComponent("mat-\(version).plist") }
    private var decisionsFile: URL { folder.appendingPathComponent("quyet-dinh.plist") }

    private func locked<T>(_ work: () throws -> T) rethrows -> T {
        lock.lock()
        defer { lock.unlock() }
        return try work()
    }

    public var isEnabled: Bool { locked { on } }

    public func enable() throws {
        try locked {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            var url = folder
            var values = URLResourceValues()
            values.isExcludedFromBackup = true
            try url.setResourceValues(values)
            on = true
        }
    }

    /// Tắt và xoá toàn bộ đặc điểm khuôn mặt, tên người.
    public func erase() throws {
        try locked {
            on = false
            entries = [:]
            decisions = Decisions()
            unsaved = 0
            if FileManager.default.fileExists(atPath: folder.path) { try FileManager.default.removeItem(at: folder) }
        }
    }

    private func write<T: Encodable>(_ value: T, to url: URL) throws {
        guard on else { return }
        let encoder = PropertyListEncoder()
        encoder.outputFormat = .binary
        var options: Data.WritingOptions = [.atomic]
        #if os(iOS)
        options.insert(.completeFileProtection)
        #endif
        try encoder.encode(value).write(to: url, options: options)
    }

    // MARK: Khuôn mặt

    public func isKnown(_ photo: String, modified: Date?, wantsFull: Bool) -> Bool {
        locked { entries[photo].map { $0.modified == modified && !($0.reduced && wantsFull) } ?? false }
    }

    public func put(_ photo: String, modified: Date?, reduced: Bool, faces: [FaceRecord]) throws {
        try locked {
            guard on else { return }
            if let old = entries[photo]?.faces { carry(photo, old, faces) }
            entries[photo] = Entry(modified: modified, reduced: reduced, faces: faces)
            unsaved += 1
            if unsaved >= 500 { try flush() }
        }
    }

    /// Ảnh vừa được sửa hay bấm yêu thích thì đọc lại; quyết định cũ đi theo đúng khuôn mặt, không theo số thứ tự.
    private func carry(_ photo: String, _ old: [FaceRecord], _ new: [FaceRecord]) {
        func move(_ links: [Link]) -> [Link] {
            links.compactMap { l in
                guard l.face.photo == photo else { return l }
                guard l.face.index < old.count else { return nil }
                let v = old[l.face.index].values
                let scores = new.map { n in zip(v, n.values).reduce(Float(0)) { $0 + $1.0 * $1.1 } }
                guard let best = scores.indices.max(by: { scores[$0] < scores[$1] }), scores[best] > 0.8 else { return nil }
                return Link(face: FaceID(photo: photo, index: best), person: l.person)
            }
        }
        decisions.confirmed = move(decisions.confirmed)
        decisions.refused = move(decisions.refused)
    }

    public func flush() throws {
        try locked {
            guard unsaved > 0 else { return }
            try write(entries, to: facesFile)
            try write(decisions, to: decisionsFile)
            unsaved = 0
        }
    }

    /// Bỏ dữ liệu khuôn mặt của những ảnh không còn trong thư viện.
    public func compact(keeping ids: Set<String>) throws {
        try locked {
            guard entries.keys.contains(where: { !ids.contains($0) }) else { return }
            entries = entries.filter { ids.contains($0.key) }
            decisions.confirmed.removeAll { !ids.contains($0.face.photo) }
            decisions.refused.removeAll { !ids.contains($0.face.photo) }
            let used = Set(decisions.confirmed.map(\.person))
            decisions.people = decisions.people.filter { used.contains($0.key) }
            decisions.apart.removeAll { !used.isSuperset(of: $0) }
            unsaved += 1
            try flush()
        }
    }

    public func record(_ id: FaceID) -> FaceRecord? {
        locked {
            guard let faces = entries[id.photo]?.faces, faces.indices.contains(id.index) else { return nil }
            return faces[id.index]
        }
    }

    // MARK: Gom người

    public func group(_ photos: Set<String>) -> People {
        let (entries, decisions) = locked { (self.entries, self.decisions) }
        var ids: [FaceID] = [], items: [Clustering.Item] = []
        let fixed = Dictionary(decisions.confirmed.map { ($0.face, $0.person) }, uniquingKeysWith: { _, b in b })
        let refused = Dictionary(grouping: decisions.refused, by: \.face)
        for photo in entries.keys.sorted() where photos.contains(photo) {
            for (i, f) in entries[photo]!.faces.enumerated() {
                let id = FaceID(photo: photo, index: i)
                ids.append(id)
                items.append(.init(vector: f.values, photo: photo, good: f.good, quality: f.quality, fixed: fixed[id],
                                   refused: Set((refused[id] ?? []).map(\.person))))
            }
        }
        let r = Clustering.run(items, apart: Set(decisions.apart.map(Set.init)))
        var out = People()
        out.loose = r.loose.count
        out.questions = r.questions.map { [$0.0, $0.1] }
        out.all = r.groups.enumerated().map { n, g in
            let label = g.person.flatMap { decisions.people[$0] }
            return Person(id: n, person: g.person, name: label?.name, isHidden: label?.hidden ?? false, faces: g.members.map { ids[$0] })
        }
        return out
    }

    /// Mặt của những người đã đặt tên trong từng ảnh.
    public func namedFaces(_ people: People) -> [String: [Face]] {
        var out: [String: [Face]] = [:]
        for f in people.named.flatMap(\.faces) { if let r = record(f) { out[f.photo, default: []].append(r.face) } }
        return out
    }

    // MARK: Quyết định của người dùng

    private func change(_ work: (inout Decisions) -> Void) throws {
        try locked {
            guard on else { return }
            work(&decisions)
            unsaved += 1
            try flush()
        }
    }

    /// Mỗi lần người dùng quyết định về một nhóm tự gom, các mặt trong nhóm được ghi là đã xác nhận.
    private static func code(_ p: Person, _ d: inout Decisions) -> Int {
        if let known = p.person { return known }
        let new = d.next
        d.next += 1
        d.people[new] = Label()
        let faces = Set(p.faces)
        d.confirmed.removeAll { faces.contains($0.face) }
        d.confirmed += p.faces.map { Link(face: $0, person: new) }
        return new
    }

    public func rename(_ p: Person, _ name: String) throws {
        let clean = String(name.split(whereSeparator: \.isWhitespace).joined(separator: " ").prefix(60))
        try change { d in d.people[Self.code(p, &d), default: Label()].name = clean.isEmpty ? nil : clean }
    }

    public func hide(_ p: Person, _ hidden: Bool) throws {
        try change { d in d.people[Self.code(p, &d), default: Label()].hidden = hidden }
    }

    /// Gộp b vào a.
    public func merge(_ a: Person, _ b: Person) throws {
        guard a.id != b.id else { return }
        try change { d in
            let x = Self.code(a, &d), y = Self.code(b, &d)
            let moving = Set(d.confirmed.filter { $0.person == y }.map(\.face))
            d.refused.removeAll { ($0.person == x && moving.contains($0.face)) || $0.person == y }
            for i in d.confirmed.indices where d.confirmed[i].person == y { d.confirmed[i].person = x }
            if d.people[x]?.name == nil { d.people[x, default: Label()].name = d.people[y]?.name }
            d.people[y] = nil
            d.apart.removeAll { $0.contains(y) }
        }
    }

    public func keepApart(_ a: Person, _ b: Person) throws {
        try change { d in d.apart.append([Self.code(a, &d), Self.code(b, &d)].sorted()) }
    }

    public func remove(_ face: FaceID, from p: Person) throws {
        try change { d in
            let link = Link(face: face, person: Self.code(p, &d))
            d.confirmed.removeAll { $0 == link }
            if !d.refused.contains(link) { d.refused.append(link) }
        }
    }
}
