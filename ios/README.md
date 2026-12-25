# Lọc ảnh trùng cho iPhone

Quét thư viện Ảnh, gom ảnh trùng và gần giống, đề xuất ảnh nên giữ. Cần **iOS 17 trở lên** (iOS 18 có thêm điểm thẩm mỹ).
App dùng AI có sẵn của iOS và một model nhận diện khuôn mặt nằm sẵn trong app, nên không phải tải gì thêm.

## Cài lên iPhone

1. Mở tab **Actions** của repo → lần chạy **iPhone** mới nhất → tải `LocAnh-unsigned`, giải nén ra file `.ipa`.
2. Cài [Sideloadly](https://sideloadly.io) trên máy tính, cắm iPhone, kéo file `.ipa` vào, nhập Apple ID rồi bấm **Start**.
3. Trên iPhone: Cài đặt → Cài đặt chung → VPN & Quản lý thiết bị → tin cậy Apple ID của bạn. Bật **Chế độ nhà phát triển** nếu được hỏi.

Apple ID miễn phí thì phải cài lại sau mỗi 7 ngày. Kết quả phân tích vẫn còn nếu cài đè lên bản cũ.

Có máy Mac: `brew install xcodegen && cd ios && xcodegen generate`, mở `LocAnh.xcodeproj` bằng Xcode rồi bấm Run.

## An toàn cho ảnh

- iOS luôn hỏi bạn trước khi xoá. Ảnh vào mục **Đã xoá gần đây**, khôi phục được từ app Ảnh.
- Nếu bạn dùng Ảnh iCloud, xoá trên iPhone cũng là xoá trên các thiết bị khác.
- Ảnh yêu thích, đã chỉnh sửa, hay đã được bạn chọn trong loạt chụp liên tục luôn được đề xuất giữ.
- Ngay trước khi xoá, app hỏi lại thư viện: ảnh đã đổi từ lúc quét thì để yên, ảnh định giữ không còn thì bỏ qua cả nhóm.
- Xoá Live Photo thì mất cả phần video đi kèm.
- Trước mỗi lần quét, app thử AI của máy bằng hai hình khác hẳn nhau. Nếu AI trả lời sai, app chỉ tìm bản sao thật và báo cho bạn.

## Nhận diện từng người (tuỳ chọn)

Mặc định tắt. Mở mục **Mọi người**, bấm **Bật và quét ảnh**. App gom ảnh theo từng người để bạn đặt tên, gộp, ẩn, gỡ khuôn mặt bị nhận nhầm,
chỉ xem nhóm ảnh trùng có một người, và ưu tiên ảnh mà người đã đặt tên mở mắt, rõ mặt.

- Đặc điểm khuôn mặt và tên chỉ nằm trên iPhone, được iOS mã hoá, không vào bản sao lưu. App không lưu thêm ảnh khuôn mặt nào.
- Bấm **Tắt** là xoá sạch. Xoá ảnh khỏi thư viện thì dữ liệu khuôn mặt của ảnh đó cũng bị xoá ở lần quét toàn bộ tiếp theo.
- Dữ liệu này không dùng chung với bản máy tính hay với mục Mọi người của app Ảnh.
- Trẻ em, ảnh cách nhau nhiều năm và các cặp sinh đôi dễ bị nhầm hơn.

## Hạn chế

- App phải mở trong lúc quét. Dừng hay thoát thì lần sau làm tiếp.
- Bật "Tối ưu hoá dung lượng iPhone" thì ảnh gốc nằm trên iCloud: app chỉ so bản nhỏ và để bạn tự chọn, trừ khi bật tải ảnh gốc.
- Ảnh gần giống chỉ được gom khi chụp cách nhau không quá 3 phút. Bản sao thì không giới hạn ngày.
- Chưa tìm bản bị xoay hay lật gương, và chưa xử lý video.

## Phát triển

| Thư mục | Việc |
|---|---|
| `Core/Sources/PickerCore` | Gom nhóm, chấm điểm, luật an toàn khi xoá, lưu kết quả |
| `Core/Sources/PickerVision` | Đo ảnh bằng Vision |
| `App/SFace.mlpackage` | Model nhận diện khuôn mặt, tạo bằng `tools/doi_model_coreml.py` (Apache 2.0, xem `SFace-LICENSE.txt`) |
| `App` | Thư viện Ảnh và giao diện |
| `UITests` | Chạy trọn luồng quét, so sánh, xoá trên máy ảo |

`swift test --package-path ios/Core` chạy test phần lõi trên Mac. Test AI cần ảnh mẫu: `sh ios/samples.sh /tmp/anh && sh ios/samples_nguoi.sh /tmp/anh`, rồi đặt `SAMPLES=/tmp/anh`.
