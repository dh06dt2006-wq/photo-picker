import Foundation

/// Luật an toàn: quyết định ảnh nào được phép xoá.
public enum Plan {
    /// Ảnh nên giữ: ảnh điểm cao nhất cùng mọi ảnh được bảo vệ. Nhóm chưa chắc chắn thì giữ hết.
    public static func suggestedKeep(_ group: PhotoGroup, ranking: [Ranked], in photos: [Photo]) -> Set<String> {
        if group.doubt != nil { return Set(group.members.map { photos[$0].id }) }
        var keep = Set(group.members.map { photos[$0] }.filter(\.isProtected).map(\.id))
        if let best = ranking.first { keep.insert(photos[best.index].id) }
        return keep
    }

    public struct Current: Equatable, Sendable {
        public var modified: Date?
        public var isFavorite: Bool
        public init(modified: Date?, isFavorite: Bool) {
            self.modified = modified
            self.isFavorite = isFavorite
        }
    }

    public struct Result: Equatable, Sendable {
        public var delete: [String] = []
        /// Số ảnh được giữ lại vì đã đổi khác so với lúc quét.
        public var skipped = 0
    }

    /// Kiểm tra lại lần cuối với thư viện ảnh ngay trước khi xoá.
    /// - Parameter current: tình trạng hiện tại của từng ảnh; thiếu nghĩa là ảnh không còn.
    public static func deletions(groups: [[Photo]], keep: [Set<String>], current: [String: Current]) -> Result {
        var result = Result()
        for (group, keep) in zip(groups, keep) {
            let reject = group.filter { !keep.contains($0.id) }
            let kept = group.filter { keep.contains($0.id) }
            if reject.isEmpty { continue }
            // Phải còn ít nhất một ảnh giữ lại, và ảnh đó không bị sửa hay mất từ lúc quét.
            guard !kept.isEmpty, kept.allSatisfy({ current[$0.id]?.modified == $0.modified && current[$0.id] != nil })
            else {
                result.skipped += reject.count
                continue
            }
            for p in reject {
                guard let now = current[p.id] else { continue }
                if now.modified == p.modified, now.isFavorite == p.isFavorite {
                    result.delete.append(p.id)
                } else {
                    result.skipped += 1
                }
            }
        }
        return result
    }

    /// Mã nhận ra cùng một nhóm ở lần quét sau.
    public static func key(_ ids: [String]) -> String { ids.sorted().joined(separator: "|") }
}
