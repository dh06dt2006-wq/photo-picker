// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "Core",
    platforms: [.iOS(.v17), .macOS(.v14)],
    products: [.library(name: "Core", targets: ["PickerCore", "PickerVision"])],
    targets: [
        // Gom nhóm, chấm điểm, luật an toàn khi xoá: Swift thuần, không đụng tới ảnh thật.
        .target(name: "PickerCore"),
        // Đo ảnh bằng AI có sẵn của Apple.
        .target(name: "PickerVision", dependencies: ["PickerCore"]),
        .testTarget(name: "PickerCoreTests", dependencies: ["PickerCore"]),
        .testTarget(name: "PickerVisionTests", dependencies: ["PickerVision"]),
    ]
)
