import SwiftUI

@main
struct LocAnhApp: App {
    @Environment(\.scenePhase) private var scenePhase
    @StateObject private var scanner = Scanner()

    var body: some Scene {
        WindowGroup {
            HomeView()
                .environmentObject(scanner)
                .tint(.keep)
                .overlay {
                    // Che ảnh trong màn hình chuyển app và trong ảnh chụp nền mà iOS lưu lại.
                    if scenePhase == .background || (scenePhase == .inactive && scanner.phase != .deleting) {
                        ZStack {
                            Color(.systemBackground)
                            Image(systemName: "photo.on.rectangle.angled").font(.largeTitle).foregroundStyle(.secondary)
                        }
                        .ignoresSafeArea()
                    }
                }
        }
    }
}

extension Color {
    static let keep = Color(UIColor { $0.userInterfaceStyle == .dark
        ? UIColor(red: 0.24, green: 0.77, blue: 0.58, alpha: 1) : UIColor(red: 0.04, green: 0.48, blue: 0.33, alpha: 1) })
}
