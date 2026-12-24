import Foundation

public struct Face: Codable, Equatable, Sendable {
    /// Mắt mở bao nhiêu, 0 (nhắm) đến 1; nil khi không đo được.
    public var eyes: Double?
    /// Điểm chất lượng khuôn mặt của Apple, 0...1 (nét, đủ sáng, biểu cảm).
    public var quality: Double?

    public init(eyes: Double?, quality: Double?) {
        self.eyes = eyes
        self.quality = quality
    }
}

/// Những gì đo được từ điểm ảnh. Được lưu lại để lần quét sau không phải tính nữa.
public struct Measurements: Codable, Equatable, Sendable {
    /// Vector mô tả nội dung ảnh (Vision feature print), các số Float32 liền nhau.
    public var print: Data
    public var tiny: Data
    public var hash: UInt64
    public var sharpness: Double
    public var exposure: Double
    /// Điểm thẩm mỹ của Apple, -1...1; nil trên iOS 17.
    public var aesthetic: Double?
    public var faces: [Face]
    /// Giấy tờ, ảnh nhiều chữ: chỉ được gom khi là bản sao thật.
    public var isTextual: Bool

    public init(print: Data, tiny: Data, hash: UInt64, sharpness: Double, exposure: Double,
                aesthetic: Double?, faces: [Face], isTextual: Bool) {
        self.print = print
        self.tiny = tiny
        self.hash = hash
        self.sharpness = sharpness
        self.exposure = exposure
        self.aesthetic = aesthetic
        self.faces = faces
        self.isTextual = isTextual
    }
}

public struct Photo: Identifiable, Equatable, Sendable {
    public var id: String
    public var modified: Date?
    public var taken: Date?
    public var width: Int
    public var height: Int
    public var bytes: Int
    public var isFavorite: Bool
    public var isEdited: Bool
    /// Ảnh người dùng đã tự chọn trong một loạt chụp liên tục.
    public var isUserPick: Bool
    public var isScreenshot: Bool
    public var burst: String?
    /// Bản gốc nằm trên iCloud, máy chỉ có bản nhỏ: không so độ nét được.
    public var isReduced: Bool
    public var info: Measurements

    public init(id: String, modified: Date? = nil, taken: Date? = nil, width: Int, height: Int, bytes: Int = 0,
                isFavorite: Bool = false, isEdited: Bool = false, isUserPick: Bool = false,
                isScreenshot: Bool = false, burst: String? = nil, isReduced: Bool = false, info: Measurements) {
        self.id = id
        self.modified = modified
        self.taken = taken
        self.width = width
        self.height = height
        self.bytes = bytes
        self.isFavorite = isFavorite
        self.isEdited = isEdited
        self.isUserPick = isUserPick
        self.isScreenshot = isScreenshot
        self.burst = burst
        self.isReduced = isReduced
        self.info = info
    }

    public var pixels: Int { width * height }
    /// Không bao giờ được đề xuất xoá.
    public var isProtected: Bool { isFavorite || isEdited || isUserPick }
}
