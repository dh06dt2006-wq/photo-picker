import Photos
import PickerCore
import UIKit

struct Album: Identifiable, Hashable {
    let id: String
    let name: String
}

enum Period: String, CaseIterable, Identifiable {
    case all = "Mọi lúc", month = "30 ngày qua", year = "1 năm qua"
    var id: Self { self }
    var start: Date? {
        switch self {
        case .all: return nil
        case .month: return Calendar.current.date(byAdding: .day, value: -30, to: .now)
        case .year: return Calendar.current.date(byAdding: .year, value: -1, to: .now)
        }
    }
}

/// Mọi việc với thư viện Ảnh của máy.
enum Library {
    static func requestAccess() async -> PHAuthorizationStatus {
        await PHPhotoLibrary.requestAuthorization(for: .readWrite)
    }

    static func albums() -> [Album] {
        var found: [Album] = []
        PHAssetCollection.fetchAssetCollections(with: .album, subtype: .any, options: nil).enumerateObjects { c, _, _ in
            found.append(Album(id: c.localIdentifier, name: c.localizedTitle ?? "Album"))
        }
        return found.sorted { $0.name.localizedCompare($1.name) == .orderedAscending }
    }

    static func assets(album: String?, period: Period) -> [PHAsset] {
        let options = PHFetchOptions()
        options.includeAllBurstAssets = true
        options.sortDescriptors = [NSSortDescriptor(key: "creationDate", ascending: false)]
        var rules = [NSPredicate(format: "mediaType == %d", PHAssetMediaType.image.rawValue)]
        if let start = period.start { rules.append(NSPredicate(format: "creationDate >= %@", start as NSDate)) }
        options.predicate = NSCompoundPredicate(andPredicateWithSubpredicates: rules)
        let result: PHFetchResult<PHAsset>
        if let album {
            guard let c = PHAssetCollection.fetchAssetCollections(withLocalIdentifiers: [album], options: nil).firstObject
            else { return [] }
            result = PHAsset.fetchAssets(in: c, options: options)
        } else {
            result = PHAsset.fetchAssets(with: options)
        }
        return result.objects(at: IndexSet(integersIn: 0..<result.count))
    }

    /// Lấy ảnh cỡ vừa đủ. Chỉ tải từ iCloud khi người dùng cho phép.
    /// reduced = true khi máy chỉ có bản thu nhỏ.
    static func image(_ asset: PHAsset, side: CGFloat, allowCloud: Bool) async -> (image: UIImage, reduced: Bool)? {
        let options = PHImageRequestOptions()
        options.deliveryMode = .highQualityFormat  // chỉ gọi lại đúng một lần
        options.resizeMode = .exact
        options.isNetworkAccessAllowed = allowCloud
        if let good = await request(asset, side, options) { return (good, false) }
        options.deliveryMode = .fastFormat
        options.isNetworkAccessAllowed = false
        return await request(asset, side, options).map { ($0, true) }
    }

    private static func request(_ asset: PHAsset, _ side: CGFloat, _ options: PHImageRequestOptions) async -> UIImage? {
        await withCheckedContinuation { done in
            var answered = false  // PhotoKit gọi lại tuần tự; phòng khi gọi hai lần
            PHImageManager.default().requestImage(for: asset, targetSize: CGSize(width: side, height: side),
                                                  contentMode: .aspectFit, options: options) { image, _ in
                if !answered {
                    answered = true
                    done.resume(returning: image)
                }
            }
        }
    }

    static func bytes(_ asset: PHAsset) -> Int {
        let main = PHAssetResource.assetResources(for: asset).first { $0.type == .photo || $0.type == .fullSizePhoto }
        // Thuộc tính này không có trong tài liệu, nên hỏi trước khi đọc; không có thì ước lượng.
        if let main, main.responds(to: Selector(("fileSize"))), let n = main.value(forKey: "fileSize") as? Int { return n }
        return asset.pixelWidth * asset.pixelHeight / 4
    }

    static func photo(_ asset: PHAsset, info: Measurements, reduced: Bool) -> Photo {
        Photo(id: asset.localIdentifier, modified: asset.modificationDate, taken: asset.creationDate,
              width: asset.pixelWidth, height: asset.pixelHeight, bytes: 0,
              isFavorite: asset.isFavorite, isEdited: asset.hasAdjustments,
              isUserPick: asset.burstSelectionTypes.contains(.userPick),
              isScreenshot: asset.mediaSubtypes.contains(.photoScreenshot),
              burst: asset.burstIdentifier, isReduced: reduced, info: info)
    }

    static func fetch(_ ids: [String]) -> [String: PHAsset] {
        let options = PHFetchOptions()
        options.includeAllBurstAssets = true
        var found: [String: PHAsset] = [:]
        PHAsset.fetchAssets(withLocalIdentifiers: ids, options: options).enumerateObjects { a, _, _ in
            found[a.localIdentifier] = a
        }
        return found
    }

    /// iOS luôn tự hỏi người dùng trước khi chuyển ảnh vào "Đã xoá gần đây".
    static func delete(_ ids: [String]) async throws {
        let assets = Array(fetch(ids).values).filter { $0.canPerform(.delete) }
        try await PHPhotoLibrary.shared().performChanges {
            PHAssetChangeRequest.deleteAssets(assets as NSArray)
        }
    }
}
