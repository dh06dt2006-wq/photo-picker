import Photos
import PickerCore
import PickerVision
import SwiftUI

struct GroupResult: Identifiable {
    let group: PhotoGroup
    let photos: [Photo]
    let ranking: [Ranked]
    var id: String { Plan.key(photos.map(\.id)) }
}

@MainActor
final class Scanner: ObservableObject {
    enum Phase: Equatable { case idle, scanning, done, deleting }

    @Published private(set) var phase = Phase.idle
    @Published private(set) var status = ""
    @Published private(set) var fraction = 0.0
    @Published private(set) var results: [GroupResult] = []
    @Published private(set) var keep: [String: Set<String>] = [:]
    @Published private(set) var scanned = 0
    @Published private(set) var unreadable = 0
    /// AI của máy trả lời sai ở bài thử, nên chỉ tìm bản sao thật.
    @Published private(set) var copiesOnly = false
    @Published private(set) var isSlowDelete = false
    @Published var message: String?

    // Nhận diện người, mặc định tắt
    @Published private(set) var peopleOn: Bool
    @Published private(set) var people: PeopleStore.People?
    /// Model cho đáp án sai trên máy này nên không được dùng.
    @Published private(set) var peopleBroken = false
    /// Chỉ xem (và chỉ xoá trong) các nhóm có người này.
    @Published var filter: Int?
    private let crowd: PeopleStore
    private var scannedIDs: Set<String> = []

    private var task: Task<Void, Never>?
    private var deletion = 0
    private let store: Store?

    init() {
        let folder = URL.applicationSupportDirectory.appendingPathComponent("KetQua", isDirectory: true)
        store = try? Store(folder: folder, version: Measurer.version)
        crowd = PeopleStore(folder: URL.applicationSupportDirectory.appendingPathComponent("Nguoi", isDirectory: true),
                            version: FaceReader.version)
        peopleOn = crowd.isEnabled
    }

    // MARK: Quét

    func scan(album: String?, period: Period, level: Level, allowCloud: Bool) {
        guard phase != .scanning, phase != .deleting else { return }
        phase = .scanning
        status = "Đang mở thư viện ảnh…"
        fraction = 0
        results = []
        people = nil
        filter = nil
        message = nil
        UIApplication.shared.isIdleTimerDisabled = true
        task = Task {
            do {
                try await run(album: album, period: period, level: level, allowCloud: allowCloud)
                phase = .done
            } catch {
                phase = .idle
                message = "Đã dừng. Phần đã phân tích được lưu lại, bấm Quét ảnh để làm tiếp."
            }
            try? store?.flush()
            try? crowd.flush()
            UIApplication.shared.isIdleTimerDisabled = false
        }
    }

    func stop() { task?.cancel() }

    private func run(album: String?, period: Period, level: Level, allowCloud: Bool) async throws {
        let assets = await Task.detached { Library.assets(album: album, period: period) }.value
        let store = store
        let share = peopleOn ? 0.6 : 0.9
        let trusted = await Task.detached(priority: .userInitiated) { Measurer.isTrustworthy() }.value
        Self.debug("AI đáng tin: \(trusted)")
        copiesOnly = !trusted
        var photos: [Photo] = []
        unreadable = 0
        photos.reserveCapacity(assets.count)
        for start in stride(from: 0, to: assets.count, by: 8) {
            try Task.checkCancellation()
            try await cool()
            let batch = Array(assets[start..<min(start + 8, assets.count)])
            // Hai việc song song: đủ nhanh mà không làm máy nóng và đầy bộ nhớ.
            let done = await withTaskGroup(of: [Photo].self) { group in
                for part in [batch.prefix(batch.count / 2), batch.suffix(batch.count - batch.count / 2)] {
                    group.addTask(priority: .userInitiated) {
                        var out: [Photo] = []
                        for asset in part { if let p = await Self.measure(asset, store, allowCloud, trusted) { out.append(p) } }
                        return out
                    }
                }
                return await group.reduce(into: [Photo]()) { $0 += $1 }
            }
            photos += done
            unreadable += batch.count - done.count
            fraction = Double(start + batch.count) / Double(assets.count) * share
            status = "Đang phân tích ảnh \(start + batch.count)/\(assets.count)"
        }
        scanned = photos.count
        scannedIDs = Set(photos.map(\.id))
        if peopleOn { try await findPeople(photos, allowCloud: allowCloud) }
        status = "Đang so sánh ảnh…"
        if album == nil, period == .all {
            let ids = Set(assets.map(\.localIdentifier))
            let crowd = crowd
            // Khi chỉ được xem một phần thư viện thì ảnh "vắng mặt" chưa chắc đã bị xoá: giữ tên người.
            let full = PHPhotoLibrary.authorizationStatus(for: .readWrite) == .authorized
            try? await Task.detached {
                try store?.compact(keeping: ids)
                if full, !ids.isEmpty { try crowd.compact(keeping: ids) }
            }.value
        }
        let all = photos
        let named = people.map(crowd.namedFaces) ?? [:]
        let work = Task.detached(priority: .userInitiated) { () throws -> [GroupResult] in
            let groups = try Grouping.groups(all, level: level) { _ in try Task.checkCancellation() }
            // Dung lượng file đọc khá chậm nên chỉ hỏi cho các ảnh nằm trong nhóm.
            var sized = all
            let members = groups.flatMap(\.members)
            let assets = Library.fetch(members.map { all[$0].id })
            for i in members { if let a = assets[all[i].id] { sized[i].bytes = Library.bytes(a) } }
            return groups.map { g in
                let ranking = Scoring.rank(g, in: sized, named: named)
                return GroupResult(group: g, photos: ranking.map { sized[$0.index] }, ranking: ranking)
            }
        }
        let found = try await withTaskCancellationHandler { try await work.value } onCancel: { work.cancel() }
        suggest(for: found)
        results = found
        fraction = 1
    }

    /// Lựa chọn đã lưu, nếu chưa có thì theo đề xuất.
    private func suggest(for found: [GroupResult]) {
        keep = [:]
        for r in found {
            // PhotoGroup trỏ theo số thứ tự cũ nên tính gợi ý trên danh sách đã xếp hạng.
            let local = PhotoGroup(members: Array(r.photos.indices), isCopy: r.group.isCopy, doubt: r.group.doubt)
            let first = Ranked(index: 0, score: r.ranking[0].score, reasons: [])
            let ids = Set(r.photos.map(\.id))
            let saved = store?.choice(r.id)?.intersection(ids) ?? []
            keep[r.id] = saved.isEmpty ? Plan.suggestedKeep(local, ranking: [first], in: r.photos) : saved
        }
    }

    // MARK: Nhận diện người

    func face(_ id: PeopleStore.FaceID) -> FaceRecord? { crowd.record(id) }

    func enablePeople() {
        do {
            try crowd.enable()
            peopleOn = true
        } catch { message = "Chưa bật được: \(error.localizedDescription)" }
    }

    func disablePeople() {
        guard phase != .scanning, phase != .deleting else { return }
        do {
            try crowd.erase()
            peopleOn = false
            people = nil
            filter = nil
            rerank()
        } catch { message = "Chưa xoá được dữ liệu khuôn mặt: \(error.localizedDescription)" }
    }

    func rename(_ p: PeopleStore.Person, _ name: String) { change { try $0.rename(p, name) } }
    func hide(_ p: PeopleStore.Person, _ hidden: Bool) { change { try $0.hide(p, hidden) } }
    func merge(_ a: PeopleStore.Person, _ b: PeopleStore.Person) { change { try $0.merge(a, b) } }
    func keepApart(_ a: PeopleStore.Person, _ b: PeopleStore.Person) { change { try $0.keepApart(a, b) } }
    func remove(_ f: PeopleStore.FaceID, from p: PeopleStore.Person) { change { try $0.remove(f, from: p) } }

    private func change(_ work: (PeopleStore) throws -> Void) {
        guard phase != .scanning, phase != .deleting, !peopleBroken else { return }
        do { try work(crowd) } catch { message = "Chưa lưu được: \(error.localizedDescription)" }
        people = crowd.group(scannedIDs)
        rerank()
    }

    /// Danh sách người đổi thì điểm ảnh trong nhóm cũng đổi.
    private func rerank() {
        let named = people.map(crowd.namedFaces) ?? [:]
        if let filter, people?.named.contains(where: { $0.person == filter }) != true { self.filter = nil }
        results = results.map { r in
            let local = PhotoGroup(members: Array(r.photos.indices), isCopy: r.group.isCopy, doubt: r.group.doubt)
            let ranking = Scoring.rank(local, in: r.photos, named: named)
            return GroupResult(group: r.group, photos: ranking.map { r.photos[$0.index] }, ranking: ranking)
        }
        suggest(for: results)
    }

    private func findPeople(_ photos: [Photo], allowCloud: Bool) async throws {
        status = "Đang mở model nhận diện…"
        let reader = await Task.detached(priority: .userInitiated) { () -> FaceReader? in
            guard let url = Bundle.main.url(forResource: "SFace", withExtension: "mlmodelc") else { return nil }
            return try? FaceReader(model: url)
        }.value
        Self.debug("model khuôn mặt chạy đúng: \(reader != nil)")
        peopleBroken = reader == nil
        guard let reader else {
            people = PeopleStore.People()
            return
        }
        let crowd = crowd
        // Bước đo ảnh đã biết ảnh nào không có mặt người, khỏi xem lại.
        let todo = photos.filter { !$0.info.faces.isEmpty && !crowd.isKnown($0.id, modified: $0.modified, wantsFull: allowCloud) }
        var misread = 0
        for start in stride(from: 0, to: todo.count, by: 8) {
            try Task.checkCancellation()
            try await cool()
            let batch = Array(todo[start..<min(start + 8, todo.count)])
            misread += await withTaskGroup(of: Int.self) { group in
                for part in [batch.prefix(batch.count / 2), batch.suffix(batch.count - batch.count / 2)] {
                    group.addTask(priority: .userInitiated) {
                        let assets = Library.fetch(part.map(\.id))
                        var wrong = 0
                        for p in part {
                            if Task.isCancelled { return wrong }
                            guard let asset = assets[p.id],
                                  let (image, reduced) = await Library.image(asset, side: FaceReader.imageSide, allowCloud: allowCloud)
                            else { continue }
                            autoreleasepool {
                                guard let cg = image.upright else { return }
                                do {
                                    let faces = try reader.read(cg)
                                    try? crowd.put(p.id, modified: p.modified, reduced: reduced, faces: faces)
                                } catch { wrong += 1 }
                            }
                        }
                        return wrong
                    }
                }
                return await group.reduce(0, +)
            }
            let done = start + batch.count
            fraction = 0.6 + 0.3 * Double(done) / Double(todo.count)
            status = "Đang nhận diện khuôn mặt \(done)/\(todo.count)"
        }
        // Phần lớn ảnh đọc ra vô lý thì đừng gom từ phần còn lại.
        if misread * 2 > todo.count {
            peopleBroken = true
            people = PeopleStore.People()
            return
        }
        status = "Đang gom từng người…"
        let ids = scannedIDs
        people = await Task.detached(priority: .userInitiated) { crowd.group(ids) }.value
    }

    /// Máy nóng thì chậm lại, rất nóng thì nghỉ.
    private func cool() async throws {
        while ProcessInfo.processInfo.thermalState == .critical {
            status = "Máy đang nóng, tạm nghỉ một chút…"
            try await Task.sleep(for: .seconds(5))
        }
        if ProcessInfo.processInfo.thermalState == .serious { try await Task.sleep(for: .milliseconds(600)) }
    }

    nonisolated private static func measure(_ asset: PHAsset, _ store: Store?, _ allowCloud: Bool,
                                            _ trusted: Bool) async -> Photo? {
        let id = asset.localIdentifier, modified = asset.modificationDate
        if trusted, let e = store?.entry(id, modified: modified), !(e.reduced && allowCloud) {
            return Library.photo(asset, info: e.info, reduced: e.reduced)
        }
        if Task.isCancelled { return nil }
        let start = Date()
        guard let (image, reduced) = await Library.image(asset, side: 1024, allowCloud: allowCloud) else {
            debug("không lấy được ảnh")
            return nil
        }
        let loaded = Date()
        return autoreleasepool {
            guard let cg = image.upright else { return nil }
            let info: Measurements
            do { info = try Measurer.measure(cg, trusted: trusted) } catch {
                debug("không đo được: \(error)")
                return nil
            }
            debug("lấy \(loaded.timeIntervalSince(start)) s, đo \(Date().timeIntervalSince(loaded)) s")
            if trusted { try? store?.put(id, .init(modified: modified, reduced: reduced, info: info)) }
            return Library.photo(asset, info: info, reduced: reduced)
        }
    }

    /// Chỉ ghi nhật ký trong bản thử, bản cài thật không ghi gì.
    nonisolated private static func debug(_ text: @autoclosure () -> String) {
        #if DEBUG
        NSLog("LOCANH %@", text())
        #endif
    }

    // MARK: Chọn

    func isKept(_ p: Photo, in r: GroupResult) -> Bool { keep[r.id]?.contains(p.id) ?? true }

    func toggle(_ p: Photo, in r: GroupResult) {
        var ids = keep[r.id] ?? []
        if ids.contains(p.id) {
            guard ids.count > 1 else {
                message = "Mỗi nhóm phải giữ ít nhất một ảnh. Hãy chọn ảnh khác để giữ trước."
                return
            }
            ids.remove(p.id)
        } else {
            ids.insert(p.id)
        }
        save(ids, r)
    }

    func keepAll(_ r: GroupResult) { save(Set(r.photos.map(\.id)), r) }

    private func save(_ ids: Set<String>, _ r: GroupResult) {
        keep[r.id] = ids
        try? store?.setChoice(r.id, keep: ids)
    }

    /// Các nhóm đang hiện theo bộ lọc người.
    var visible: [GroupResult] {
        guard let filter, let p = people?.named.first(where: { $0.person == filter }) else { return results }
        let photos = Set(p.faces.map(\.photo))
        return results.filter { $0.photos.contains { photos.contains($0.id) } }
    }

    var rejected: [Photo] { visible.flatMap { r in r.photos.filter { !isKept($0, in: r) } } }

    // MARK: Xoá

    func deleteRejected() {
        guard phase == .done else { return }
        phase = .deleting
        isSlowDelete = false
        deletion += 1
        let turn = deletion
        // iOS có lỗi đôi khi không trả lời lệnh xoá; không để app kẹt mãi.
        Task {
            try? await Task.sleep(for: .seconds(45))
            if phase == .deleting, turn == deletion { isSlowDelete = true }
        }
        Task {
            let groups = visible, keeps = groups.map { keep[$0.id] ?? [] }
            let plan = await Task.detached { () -> Plan.Result in
                let now = Library.fetch(groups.flatMap { $0.photos.map(\.id) })
                return Plan.deletions(groups: groups.map(\.photos), keep: keeps, current: now.mapValues {
                    .init(modified: $0.modificationDate, isFavorite: $0.isFavorite)
                })
            }.value
            var note = plan.skipped > 0 ? " Để yên \(plan.skipped) ảnh vì đã thay đổi từ lúc quét." : ""
            do {
                if !plan.delete.isEmpty { try await Library.delete(plan.delete) }
                note = "Đã chuyển \(plan.delete.count) ảnh vào Đã xoá gần đây." + note
            } catch {
                note = "Chưa xoá ảnh nào."
            }
            guard turn == deletion else { return }
            finishDelete(note)
        }
    }

    func giveUpWaiting() {
        deletion += 1
        finishDelete("iOS chưa trả lời lệnh xoá. Hãy mở app Ảnh để xem ảnh đã được xoá chưa.")
    }

    /// Hỏi lại thư viện xem ảnh nào thật sự còn, không đoán theo kết quả của lệnh xoá.
    private func finishDelete(_ note: String) {
        let asked = Set(results.flatMap { $0.photos.map(\.id) })
        let alive = Set(Library.fetch(Array(asked)).keys)
        scannedIDs.subtract(asked.subtracting(alive))
        if people != nil, !peopleBroken { people = crowd.group(scannedIDs) }
        results = results.compactMap { r in
            if r.photos.allSatisfy({ alive.contains($0.id) }) { return r }
            let left = r.photos.map(\.id).filter(alive.contains)
            // Các ảnh còn lại là ảnh bạn đã chọn giữ, lần quét sau đừng hỏi lại.
            if left.count > 1 { try? store?.setChoice(Plan.key(left), keep: Set(left)) }
            return nil
        }
        message = note
        phase = .done
    }

    func eraseData() {
        guard phase != .scanning, phase != .deleting else { return }
        try? store?.eraseAll()
        disablePeople()
        results = []
        keep = [:]
        phase = .idle
        message = "Đã xoá dữ liệu phân tích của app. Ảnh của bạn không bị ảnh hưởng."
    }
}

extension UIImage {
    /// CGImage đã xoay đúng chiều.
    var upright: CGImage? {
        if imageOrientation == .up, let cgImage { return cgImage }
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let pixels = CGSize(width: size.width * scale, height: size.height * scale)
        return UIGraphicsImageRenderer(size: pixels, format: format).image { _ in
            draw(in: CGRect(origin: .zero, size: pixels))
        }.cgImage
    }
}
