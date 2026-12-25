import PickerCore
import SwiftUI

/// Khuôn mặt cắt từ ảnh gốc ngay lúc xem; app không lưu thêm bản ảnh nào của khuôn mặt.
struct FaceImage: View {
    @EnvironmentObject private var scanner: Scanner
    let id: PeopleStore.FaceID
    let size: CGFloat
    @State private var image: UIImage?

    var body: some View {
        ZStack {
            Color(.secondarySystemFill)
            if let image { Image(uiImage: image).resizable().scaledToFill().accessibilityHidden(true) }
        }
        .frame(width: size, height: size)
        .clipShape(Circle())
        .contentShape(Circle())
        .task(id: id) {
            image = nil
            guard let face = scanner.face(id), let asset = Library.fetch([id.photo])[id.photo] else { return }
            let side = min(2400, max(400, 300 / max(0.05, min(face.width, face.height))))
            guard let full = await Library.image(asset, side: side, allowCloud: false)?.image.upright else { return }
            let w = Double(full.width), h = Double(full.height)
            // Khung vuông quanh mặt, rộng hơn một chút để thấy tóc và cằm.
            let edge = max(face.width * w, face.height * h) * 1.5
            let left: Double = (face.x + face.width / 2) * w - edge / 2
            let top: Double = (face.y + face.height / 2) * h - edge / 2
            let box = CGRect(x: left, y: top, width: edge, height: edge).intersection(CGRect(x: 0, y: 0, width: w, height: h))
            image = full.cropping(to: box).map { UIImage(cgImage: $0) }
        }
    }
}

struct PeopleView: View {
    @EnvironmentObject private var scanner: Scanner
    let scan: () -> Void
    @State private var erasing = false

    var body: some View {
        NavigationStack {
            Group {
                if !scanner.peopleOn {
                    intro
                } else if scanner.phase == .scanning {
                    ProgressView(scanner.status).frame(maxHeight: .infinity)
                } else if let people = scanner.people {
                    grid(people)
                } else {
                    empty
                }
            }
            .navigationTitle("Mọi người")
            .navigationDestination(for: Int.self) { PersonView(index: $0) }
            .toolbar {
                if scanner.peopleOn, scanner.phase != .scanning {
                    ToolbarItem(placement: .topBarTrailing) {
                        Button("Tắt", role: .destructive) { erasing = true }.accessibilityIdentifier("peopleOff")
                    }
                }
            }
            .confirmationDialog("Xoá mọi tên và dữ liệu khuôn mặt trên máy này? Ảnh của bạn không bị ảnh hưởng.",
                                isPresented: $erasing, titleVisibility: .visible) {
                Button("Tắt và xoá dữ liệu khuôn mặt", role: .destructive) { scanner.disablePeople() }
                Button("Thôi", role: .cancel) {}
            }
        }
    }

    private var intro: some View {
        Form {
            Section {
                Text("App có thể nhận ra từng người trong ảnh để bạn đặt tên, lọc ảnh theo người, và ưu tiên ảnh mà họ mở mắt, rõ mặt khi chọn ảnh đẹp nhất.")
                Text("Để làm vậy, app lưu đặc điểm khuôn mặt trên máy này. Dữ liệu được iOS mã hoá, không gửi đi đâu, không vào bản sao lưu, và bị xoá sạch khi bạn tắt tính năng.")
                Button {
                    scanner.enablePeople()
                    scan()
                } label: { Text("Bật và quét ảnh").frame(maxWidth: .infinity).bold() }
                    .buttonStyle(.borderedProminent)
                    .accessibilityIdentifier("peopleOn")
            } footer: { Text("Hãy hỏi ý kiến người khác trước khi nhận diện họ.") }
        }
    }

    private var empty: some View {
        VStack(spacing: 16) {
            Text("Đã bật. Quét ảnh để app tìm từng người.").multilineTextAlignment(.center)
            Button("Quét ảnh", action: scan).buttonStyle(.borderedProminent)
        }
        .padding(32)
        .frame(maxHeight: .infinity)
    }

    private func grid(_ people: PeopleStore.People) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                if scanner.peopleBroken {
                    Text("Model nhận diện không chạy đúng trên máy này nên app không gom người, để tránh nhận nhầm.")
                        .foregroundStyle(.orange)
                }
                ForEach(people.questions, id: \.self) { q in question(people.all[q[0]], people.all[q[1]]) }
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 104), spacing: 12, alignment: .top)], spacing: 20) {
                    ForEach(people.shown) { p in
                        NavigationLink(value: p.id) {
                            VStack(spacing: 6) {
                                if let cover = p.faces.first { FaceImage(id: cover, size: 96) }
                                Text(p.name ?? "Đặt tên").lineLimit(1).foregroundStyle(p.name == nil ? .secondary : .primary)
                                Text("\(p.faces.count) ảnh").font(.caption).foregroundStyle(.secondary)
                            }
                            .opacity(p.isHidden ? 0.5 : 1)
                        }
                        .buttonStyle(.plain)
                        .accessibilityElement(children: .ignore)
                        .accessibilityAddTraits(.isButton)
                        .accessibilityLabel("\(p.name ?? "Chưa đặt tên"), \(p.faces.count) ảnh")
                        .accessibilityIdentifier("person")
                    }
                }
                if people.shown.isEmpty, !scanner.peopleBroken { Text("Chưa thấy ai xuất hiện từ hai ảnh trở lên.") }
                let single = people.all.count - people.shown.count
                if single + people.loose > 0 {
                    Text("Ngoài ra có \(single) người chỉ xuất hiện một lần và \(people.loose) khuôn mặt quá mờ hoặc bị khuất để nhận ra.")
                        .font(.footnote).foregroundStyle(.secondary)
                }
            }
            .padding()
        }
    }

    private func question(_ a: PeopleStore.Person, _ b: PeopleStore.Person) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                ForEach([a, b]) { p in if let f = p.faces.first { FaceImage(id: f, size: 72) } }
                Text((a.name ?? b.name).map { "Đây cũng là \($0)?" } ?? "Hai nhóm này có phải cùng một người?")
            }
            HStack {
                Button("Cùng một người") { scanner.merge(a, b) }.buttonStyle(.borderedProminent)
                Button("Khác người") { scanner.keepApart(a, b) }.buttonStyle(.bordered)
            }
        }
        .padding()
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color(.secondarySystemBackground), in: RoundedRectangle(cornerRadius: 10))
    }
}

/// Mọi khuôn mặt của một người.
struct PersonView: View {
    @EnvironmentObject private var scanner: Scanner
    @Environment(\.dismiss) private var dismiss
    let index: Int
    @State private var person: PeopleStore.Person?
    @State private var name = ""

    var body: some View {
        ScrollView {
            if let person {
                VStack(alignment: .leading, spacing: 20) {
                    HStack {
                        TextField("Đặt tên", text: $name).textFieldStyle(.roundedBorder).submitLabel(.done)
                            .onSubmit(save).accessibilityIdentifier("name")
                        Button("Lưu", action: save).buttonStyle(.borderedProminent).accessibilityIdentifier("saveName")
                    }
                    HStack {
                        let others = scanner.people?.named.filter { $0.id != person.id } ?? []
                        if !others.isEmpty {
                            Menu("Gộp với…") {
                                ForEach(others) { o in Button(o.name ?? "") { leave { scanner.merge(o, person) } } }
                            }
                        }
                        Spacer()
                        Button(person.isHidden ? "Hiện lại" : "Ẩn người này") { leave { scanner.hide(person, !person.isHidden) } }
                    }
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 104), spacing: 12, alignment: .top)], spacing: 20) {
                        ForEach(person.faces, id: \.self) { f in
                            VStack(spacing: 6) {
                                FaceImage(id: f, size: 96)
                                Button("Gỡ ra") { leave { scanner.remove(f, from: person) } }.font(.caption)
                                    .accessibilityLabel("Không phải người này, gỡ ra")
                            }
                        }
                    }
                }
                .padding()
            }
        }
        .navigationTitle(person?.name ?? "Chưa đặt tên")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear {
            guard person == nil, let all = scanner.people?.all, all.indices.contains(index) else { return }
            person = all[index]
            name = all[index].name ?? ""
        }
    }

    private func save() { if let person { leave { scanner.rename(person, name) } } }

    /// Sau mỗi thay đổi app gom lại từ đầu nên quay về danh sách mới.
    private func leave(_ work: () -> Void) {
        work()
        dismiss()
    }
}
