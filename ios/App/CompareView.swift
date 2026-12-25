import PickerCore
import SwiftUI

/// Ảnh trong thư viện, tải khi cần. Không dùng mạng.
struct AssetImage: View {
    let id: String
    let side: CGFloat
    @State private var image: UIImage?

    var body: some View {
        ZStack {
            Color.clear
            if let image { Image(uiImage: image).resizable().scaledToFit().accessibilityHidden(true) }
        }
        .task(id: id) {
            image = nil
            guard let asset = Library.fetch([id])[id] else { return }
            image = await Library.image(asset, side: side, allowCloud: false)?.image
        }
    }
}

/// Xem lớn từng ảnh trong nhóm; mức phóng được giữ nguyên khi chuyển ảnh để so cùng một chỗ.
struct CompareView: View {
    @EnvironmentObject private var scanner: Scanner
    @Environment(\.dismiss) private var dismiss
    let result: GroupResult
    @State var index: Int
    @State private var scale: CGFloat = 1
    @State private var offset = CGSize.zero
    @GestureState private var pinch: CGFloat = 1
    @GestureState private var drag = CGSize.zero

    private var photo: Photo { result.photos[index] }

    var body: some View {
        let kept = scanner.isKept(photo, in: result)
        VStack(spacing: 0) {
            AssetImage(id: photo.id, side: 2400)
                .scaleEffect(scale * pinch)
                .offset(x: offset.width + drag.width, y: offset.height + drag.height)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .clipped()
                .contentShape(Rectangle())
                .gesture(DragGesture().updating($drag) { v, s, _ in if scale > 1 { s = v.translation } }
                    .onEnded { v in
                        if scale > 1 {
                            offset.width += v.translation.width
                            offset.height += v.translation.height
                        } else if abs(v.translation.width) > 60 {
                            move(v.translation.width < 0 ? 1 : -1)
                        }
                    })
                .simultaneousGesture(MagnifyGesture().updating($pinch) { v, s, _ in s = v.magnification }
                    .onEnded { v in zoom(scale * v.magnification) })
                .onTapGesture(count: 2) { withAnimation { zoom(scale > 1 ? 1 : 3) } }
            VStack(spacing: 12) {
                Text("\(index + 1)/\(result.photos.count): \(result.ranking[index].score) điểm. "
                    + result.ranking[index].reasons.joined(separator: ", "))
                    .font(.subheadline).multilineTextAlignment(.center)
                HStack {
                    Button("Trước", systemImage: "chevron.left") { move(-1) }.labelStyle(.iconOnly)
                    Spacer()
                    Button(kept ? "Đang giữ" : "Sẽ xoá, bấm để giữ") { scanner.toggle(photo, in: result) }
                        .buttonStyle(.borderedProminent).tint(kept ? .keep : .red)
                    Spacer()
                    Button("Sau", systemImage: "chevron.right") { move(1) }.labelStyle(.iconOnly)
                }
                .font(.title3)
                Button("Đóng") { dismiss() }.accessibilityIdentifier("close")
            }
            .padding()
            .background(.bar)
        }
        .background(.black)
        .alert("Thông báo", isPresented: .init(get: { scanner.message != nil }, set: { if !$0 { scanner.message = nil } })) {
            Button("Đóng", role: .cancel) {}
        } message: { Text(scanner.message ?? "") }
    }

    private func move(_ step: Int) { index = (index + step + result.photos.count) % result.photos.count }

    private func zoom(_ value: CGFloat) {
        scale = min(8, max(1, value))
        if scale == 1 { offset = .zero }
    }
}
