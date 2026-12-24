import Foundation

/// Kết quả đo và lựa chọn của người dùng, lưu trong thư mục riêng của app.
/// iOS mã hoá các file này và chỉ mở được khi máy đã mở khoá.
public final class Store: @unchecked Sendable {
    public struct Entry: Codable, Equatable, Sendable {
        public var modified: Date?
        public var reduced: Bool
        public var info: Measurements
        public init(modified: Date?, reduced: Bool, info: Measurements) {
            self.modified = modified
            self.reduced = reduced
            self.info = info
        }
    }

    private let folder: URL
    private let version: String
    private let lock = NSLock()
    private var entries: [String: Entry] = [:]
    private var pending: [String: Entry] = [:]
    private var choices: [String: [String]] = [:]

    /// - Parameter version: đổi khi cách đo thay đổi, để bỏ kết quả cũ.
    public init(folder: URL, version: String) throws {
        self.folder = folder
        self.version = version
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        var url = folder
        var values = URLResourceValues()
        values.isExcludedFromBackup = true  // không theo bản sao lưu lên iCloud
        try? url.setResourceValues(values)
        for file in parts() {
            // File hỏng (máy tắt đột ngột) thì bỏ, chỉ tốn công đo lại.
            if let data = try? Data(contentsOf: file),
               let part = try? PropertyListDecoder().decode([String: Entry].self, from: data) {
                entries.merge(part) { _, new in new }
            } else {
                try? FileManager.default.removeItem(at: file)
            }
        }
        for old in (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? []
        where old.lastPathComponent.hasPrefix("do-") && !old.lastPathComponent.hasPrefix("do-\(version)-") {
            try? FileManager.default.removeItem(at: old)
        }
        if let data = try? Data(contentsOf: choicesFile),
           let saved = try? PropertyListDecoder().decode([String: [String]].self, from: data) {
            choices = saved
        }
    }

    private var choicesFile: URL { folder.appendingPathComponent("lua-chon.plist") }

    private func parts() -> [URL] {
        ((try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? [])
            .filter { $0.lastPathComponent.hasPrefix("do-\(version)-") }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
    }

    private func write<T: Encodable>(_ value: T, to url: URL) throws {
        let encoder = PropertyListEncoder()
        encoder.outputFormat = .binary
        var options: Data.WritingOptions = [.atomic]
        #if os(iOS)
        options.insert(.completeFileProtection)
        #endif
        try encoder.encode(value).write(to: url, options: options)
    }

    public func entry(_ id: String, modified: Date?) -> Entry? {
        lock.lock()
        defer { lock.unlock() }
        guard let e = entries[id], e.modified == modified else { return nil }
        return e
    }

    /// Ghi xuống đĩa theo đợt, để dừng giữa chừng vẫn giữ được phần đã làm.
    public func put(_ id: String, _ entry: Entry) throws {
        lock.lock()
        defer { lock.unlock() }
        entries[id] = entry
        pending[id] = entry
        if pending.count >= 200 { try flushLocked() }
    }

    public func flush() throws {
        lock.lock()
        defer { lock.unlock() }
        try flushLocked()
    }

    private func flushLocked() throws {
        if pending.isEmpty { return }
        let next = (parts().last.flatMap { Int($0.deletingPathExtension().lastPathComponent.split(separator: "-").last ?? "") } ?? 0) + 1
        try write(pending, to: folder.appendingPathComponent("do-\(version)-\(String(format: "%08d", next)).plist"))
        pending = [:]
    }

    /// Bỏ kết quả của ảnh không còn trong thư viện và dồn các file nhỏ làm một.
    public func compact(keeping ids: Set<String>) throws {
        lock.lock()
        defer { lock.unlock() }
        try flushLocked()
        let old = parts()
        let stale = entries.keys.contains { !ids.contains($0) }
        guard stale || old.count > 8 else { return }
        entries = entries.filter { ids.contains($0.key) }
        pending = entries
        try flushLocked()
        for file in old { try? FileManager.default.removeItem(at: file) }
    }

    public func choice(_ key: String) -> Set<String>? {
        lock.lock()
        defer { lock.unlock() }
        return choices[key].map(Set.init)
    }

    public func setChoice(_ key: String, keep: Set<String>) throws {
        lock.lock()
        defer { lock.unlock() }
        choices[key] = keep.sorted()
        try write(choices, to: choicesFile)
    }

    public func eraseAll() throws {
        lock.lock()
        defer { lock.unlock() }
        for file in try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil) {
            try FileManager.default.removeItem(at: file)
        }
        entries = [:]
        pending = [:]
        choices = [:]
    }
}
