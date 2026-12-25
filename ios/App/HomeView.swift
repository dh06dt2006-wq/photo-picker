import Photos
import PickerCore
import SwiftUI

struct HomeView: View {
    @EnvironmentObject private var scanner: Scanner
    @Environment(\.openURL) private var openURL
    @AppStorage("level") private var level = Level.normal
    @AppStorage("cloud") private var allowCloud = false
    @State private var period = Period.all
    @State private var album: String?
    @State private var albums: [Album] = []
    @State private var access = PHPhotoLibrary.authorizationStatus(for: .readWrite)
    @State private var confirming = false
    @State private var viewing: Viewing?

    struct Viewing: Identifiable {
        let result: GroupResult
        let index: Int
        var id: String { result.id }
    }

    var body: some View {
        TabView {
            duplicates.tabItem { Label("Ảnh trùng", systemImage: "square.on.square") }
            PeopleView(scan: scan).tabItem { Label("Mọi người", systemImage: "person.2") }
        }
        .alert("Thông báo", isPresented: .init(get: { scanner.message != nil && viewing == nil },
                                               set: { if !$0 { scanner.message = nil } })) {
            Button("Đóng", role: .cancel) {}
        } message: { Text(scanner.message ?? "") }
        .onAppear(perform: refresh)
    }

    private var duplicates: some View {
        NavigationStack {
            Group {
                switch scanner.phase {
                case .idle: start
                case .scanning: progress
                case .done, .deleting: list
                }
            }
            .navigationTitle("Lọc ảnh trùng")
            .toolbar {
                if scanner.phase == .done {
                    ToolbarItem(placement: .topBarTrailing) {
                        Button("Quét lại", action: scan)
                    }
                }
            }
            .safeAreaInset(edge: .bottom) { if !scanner.rejected.isEmpty { bar } }
        }
        .fullScreenCover(item: $viewing) { CompareView(result: $0.result, index: $0.index) }
    }

    private func refresh() {
        access = PHPhotoLibrary.authorizationStatus(for: .readWrite)
        if access == .authorized || access == .limited { albums = Library.albums() }
    }

    private func scan() {
        Task {
            access = await Library.requestAccess()
            guard access == .authorized || access == .limited else { return }
            if albums.isEmpty { albums = Library.albums() }
            scanner.scan(album: album, period: period, level: level, allowCloud: allowCloud)
        }
    }

    // MARK: Màn hình đầu

    private var start: some View {
        Form {
            Section {
                Text("App gom các ảnh trùng hoặc gần giống nhau rồi đề xuất ảnh nên giữ. Ảnh được xử lý ngay trên máy này, không gửi đi đâu.")
                if access == .denied || access == .restricted {
                    Text("App chưa được phép xem ảnh.").foregroundStyle(.red)
                    Button("Mở Cài đặt để cho phép") { openURL(URL(string: UIApplication.openSettingsURLString)!) }
                } else {
                    Button(action: scan) { Text("Quét ảnh").frame(maxWidth: .infinity).bold() }
                        .buttonStyle(.borderedProminent)
                        .accessibilityIdentifier("scan")
                }
                if access == .limited {
                    Text("App chỉ thấy những ảnh bạn đã chọn. Muốn quét tất cả, hãy đổi trong Cài đặt.")
                        .font(.footnote).foregroundStyle(.secondary)
                }
            }
            Section("Phạm vi") {
                Picker("Album", selection: $album) {
                    Text("Tất cả ảnh").tag(String?.none)
                    ForEach(albums) { Text($0.name).tag(Optional($0.id)) }
                }
                Picker("Thời gian", selection: $period) { ForEach(Period.allCases) { Text($0.rawValue).tag($0) } }
            }
            Section {
                Picker("Độ nhạy", selection: $level) {
                    Text("Chỉ gom ảnh rất giống").tag(Level.strict)
                    Text("Gom vừa phải").tag(Level.normal)
                    Text("Gom rộng tay").tag(Level.loose)
                }
                Toggle("Tải ảnh gốc từ iCloud để so", isOn: $allowCloud)
            } footer: {
                Text("Khi tắt, app không dùng mạng. Khi bật, iOS tải ảnh gốc từ iCloud của chính bạn về máy, có thể tốn dung lượng mạng.")
            }
            Section {
                Button("Xoá dữ liệu phân tích", role: .destructive) { scanner.eraseData() }
            } footer: { Text("Xoá kết quả app đã lưu, gồm cả tên và dữ liệu khuôn mặt. Không xoá ảnh.") }
        }
    }

    private var progress: some View {
        VStack(spacing: 16) {
            ProgressView(value: scanner.fraction)
            Text(scanner.status).monospacedDigit()
            Text("Hãy để app mở trong lúc quét. Lần sau app chỉ xem ảnh mới.")
                .font(.footnote).foregroundStyle(.secondary).multilineTextAlignment(.center)
            Button("Dừng", role: .cancel) { scanner.stop() }.buttonStyle(.bordered)
        }
        .padding(32)
        .frame(maxHeight: .infinity)
    }

    // MARK: Kết quả

    private var list: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 28) {
                if scanner.results.isEmpty {
                    Text(scanner.scanned == 0 ? "Không có ảnh nào đọc được trong phạm vi này."
                        : "Đã xem \(scanner.scanned) ảnh, không còn ảnh nào trùng hay gần giống nhau.")
                        .padding()
                }
                if scanner.copiesOnly {
                    Text("AI của máy đang trả kết quả không đáng tin, nên lần này app chỉ tìm bản sao của cùng một ảnh. Hãy khởi động lại máy rồi quét lại.")
                        .font(.footnote).foregroundStyle(.orange).padding(.horizontal)
                }
                if scanner.unreadable > 0 {
                    Text("Không đọc được \(scanner.unreadable) ảnh, có thể vì chúng chỉ nằm trên iCloud.")
                        .font(.footnote).foregroundStyle(.secondary).padding(.horizontal)
                }
                if let named = scanner.people?.named, !named.isEmpty, !scanner.results.isEmpty {
                    Picker("Chỉ xem nhóm có", selection: $scanner.filter) {
                        Text("Mọi nhóm").tag(Int?.none)
                        ForEach(named) { Text("Nhóm có \($0.name ?? "")").tag($0.person) }
                    }
                    .padding(.horizontal)
                    if scanner.visible.isEmpty { Text("Không có nhóm ảnh trùng nào có người này.").padding(.horizontal) }
                }
                ForEach(Array(scanner.visible.enumerated()), id: \.element.id) { n, r in section(n, r) }
            }
            .padding(.vertical)
        }
        .disabled(scanner.phase == .deleting)
        .overlay { if scanner.phase == .deleting { waiting } }
    }

    private var waiting: some View {
        VStack(spacing: 12) {
            ProgressView("Đang chờ iOS…")
            if scanner.isSlowDelete { Button("Không chờ nữa") { scanner.giveUpWaiting() } }
        }
        .padding(24)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12))
    }

    private func section(_ n: Int, _ r: GroupResult) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .firstTextBaseline) {
                VStack(alignment: .leading) {
                    Text("Nhóm \(n + 1)").font(.headline).accessibilityIdentifier("group\(n + 1)")
                    Text(r.group.isCopy ? "Bản sao của cùng một ảnh" : "Ảnh gần giống nhau")
                        .font(.subheadline).foregroundStyle(.secondary)
                }
                Spacer()
                Button("Giữ cả nhóm") { scanner.keepAll(r) }.font(.subheadline)
            }
            if let doubt = r.group.doubt {
                Text("\(doubt). Hãy tự chọn.").font(.footnote).foregroundStyle(.orange)
            }
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(alignment: .top, spacing: 12) {
                    ForEach(Array(r.photos.enumerated()), id: \.element.id) { i, p in
                        card(p, r.ranking[i], r) { viewing = Viewing(result: r, index: i) }
                    }
                }
            }
        }
        .padding(.horizontal)
    }

    private func card(_ p: Photo, _ rank: Ranked, _ r: GroupResult, open: @escaping () -> Void) -> some View {
        let kept = scanner.isKept(p, in: r)
        return VStack(alignment: .leading, spacing: 6) {
            Button(action: open) {
                AssetImage(id: p.id, side: 480)
                    .frame(width: 168, height: 200)
                    .background(Color(.secondarySystemBackground))
                    .opacity(kept ? 1 : 0.5)
                    .overlay(alignment: .topTrailing) {
                        Text("\(rank.score)").font(.caption.bold()).monospacedDigit().foregroundStyle(.white)
                            .padding(.horizontal, 6).background(.black.opacity(0.65), in: Capsule()).padding(6)
                    }
                    .clipShape(RoundedRectangle(cornerRadius: 8))
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Phóng to ảnh, \(rank.score) điểm, \(rank.reasons.joined(separator: ", "))")
            Text(rank.reasons.joined(separator: ", ")).font(.caption)
            Text(verbatim: "\(p.width)×\(p.height), \(p.bytes.formatted(.byteCount(style: .file)))")
                .font(.caption2).foregroundStyle(.secondary)
            Button { scanner.toggle(p, in: r) } label: {
                Text(kept ? "Giữ" : "Xoá").bold().frame(maxWidth: .infinity)
            }
            .buttonStyle(.bordered)
            .tint(kept ? .keep : .red)
            .accessibilityLabel(kept ? "Đang giữ, bấm để đổi sang xoá" : "Sẽ xoá, bấm để giữ")
        }
        .frame(width: 168)
    }

    private var bar: some View {
        let photos = scanner.rejected
        let size = photos.reduce(0) { $0 + $1.bytes }.formatted(.byteCount(style: .file))
        return HStack {
            Text("\(photos.count) ảnh, khoảng \(size)").font(.subheadline)
            Spacer()
            Button("Xoá \(photos.count) ảnh") { confirming = true }
                .buttonStyle(.borderedProminent).tint(.red)
                .accessibilityIdentifier("delete")
                .confirmationDialog("Ảnh sẽ vào mục Đã xoá gần đây trong app Ảnh, bạn khôi phục được từ đó. Nếu dùng iCloud, ảnh cũng bị xoá trên các máy khác.",
                                    isPresented: $confirming, titleVisibility: .visible) {
                    Button("Xoá \(photos.count) ảnh", role: .destructive) { scanner.deleteRejected() }
                    Button("Thôi", role: .cancel) {}
                }
        }
        .padding()
        .background(.bar)
        .disabled(scanner.phase != .done)
    }
}
