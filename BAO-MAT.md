# Bảo mật và riêng tư

Không phần mềm nào chắc chắn 100% không thể bị tấn công. Trang này ghi rõ app chống những gì, bằng cách nào, và những gì nằm ngoài khả năng của app.

## Dữ liệu nào đi đâu

| | Máy tính | iPhone |
|---|---|---|
| Ảnh | Không rời máy | Không rời máy |
| Mạng | Chỉ tải model AI ở lần đầu | Không dùng; trừ khi bạn bật "Tải ảnh gốc từ iCloud", lúc đó iOS lấy ảnh từ iCloud của chính bạn |
| Tài khoản, quảng cáo, thống kê | Không có | Không có |
| Lưu trên máy | `~/.photopicker`: điểm số và ảnh thu nhỏ, chỉ tài khoản của bạn đọc được | Điểm số trong vùng riêng của app, được iOS mã hoá khi khoá máy, không vào bản sao lưu |

**Khuôn mặt (mặc định tắt):** chỉ khi bạn bật nhận diện người, app mới lưu đặc điểm khuôn mặt và tên bạn đặt. Dữ liệu không rời máy và bị xoá khi bạn tắt tính năng.

- **Máy tính:** nằm trong `~/.photopicker/people.sqlite`, kèm ảnh nhỏ của từng khuôn mặt. Chỉ tài khoản của bạn đọc được, nhưng file không được mã hoá riêng,
  nên hãy bật mã hoá ổ đĩa (BitLocker, FileVault) nếu máy có thể bị mất. Dữ liệu không nằm trong file "Xuất số liệu". Xoá ảnh gốc không tự xoá dữ liệu khuôn mặt của ảnh đó.
- **iPhone:** được iOS mã hoá, không vào bản sao lưu, không kèm ảnh khuôn mặt. Dữ liệu của ảnh đã xoá được dọn ở lần quét toàn bộ tiếp theo.

Hãy hỏi ý kiến người khác trước khi nhận diện họ.

## Chống những gì (máy tính)

| Nguy cơ | Cách chống |
|---|---|
| Thư viện hoặc lỗi trong app gửi dữ liệu ra ngoài | Khoá mạng trong `netguard.py`, chỉ mở lúc tải model. Trên Linux, test dùng `strace` soi cả thư viện C++ trong một lần quét thật |
| Trang web lạ gọi vào app qua trình duyệt (CSRF, DNS rebinding) | Chỉ nghe trên `127.0.0.1`, kiểm tra Host, Origin, Sec-Fetch-Site, bắt buộc mã phiên |
| Lộ mã truy cập qua lịch sử duyệt web | Mã mở app dùng được một lần và bị xoá khỏi thanh địa chỉ |
| Tên file chứa mã HTML hoặc mã điều khiển | Giao diện không ghép HTML, có CSP; dòng lệnh lọc ký tự điều khiển |
| Model bị tráo khi tải | HTTPS và mã SHA-256 ghi sẵn, kiểm tra lại mỗi lần mở app |
| Thư viện bị cài mã độc | Khoá phiên bản và mã băm trong `requirements.lock`; CI dò lỗ hổng đã công bố |
| File ảnh độc | Chỉ mở các định dạng cần thiết, giới hạn dung lượng và số điểm ảnh |
| Sổ hoàn tác bị sửa để ghi đè file khác | Từ chối đường dẫn ra ngoài thư mục ảnh và lối tắt |

## Ngoài khả năng của app

- Máy đã nhiễm mã độc, hoặc người khác dùng chung tài khoản máy tính của bạn.
- Lỗ hổng chưa ai biết trong Python, thư viện đọc ảnh, trình duyệt hay iOS. Hãy cập nhật thường xuyên.
- Khoá mạng chỉ chặn phần viết bằng Python; phần C++ được kiểm tra bằng test trên Linux chứ không bị chặn khi chạy.

`CVE-2026-137940` của Pillow được bỏ qua khi dò vì chỉ nằm trong `ImageMath`, app không dùng (có test canh).

Thấy lỗi bảo mật? Hãy báo riêng ở mục **Security → Report a vulnerability** của repo, đừng mở issue công khai.
