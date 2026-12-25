# Lọc ảnh trùng 📷

Có hai bản: **máy tính** (hướng dẫn ở trang này) và **[iPhone](ios/README.md)**.

App chạy **ngay trên máy của bạn**: gom các ảnh trùng hoặc gần giống nhau thành nhóm, rồi dùng AI chấm điểm để
đề xuất ảnh đẹp nhất nên giữ. Ảnh không được gửi đi đâu.

## Cài và chạy

Cần [Python](https://www.python.org/downloads/) 3.11 đến 3.14 (nên dùng 3.13) và khoảng 1 GB ổ đĩa. Không cần card đồ hoạ.

- **Mac / Linux:** `./chay.sh`
- **Windows:** bấm đúp `chay.bat`

Lần đầu app tự cài thư viện, rồi tải model (khoảng 360 MB) khi bạn quét ảnh lần đầu. Sau đó dùng được khi không có mạng.

1. Bấm **Chọn thư mục…** rồi **Quét ảnh**.
2. Xem từng nhóm. Ảnh viền xanh là ảnh app đề xuất giữ. Bấm **Giữ / Loại** để đổi, bấm vào ảnh để phóng to và so sánh.
3. Bấm **Chuyển ảnh bị loại**. Ảnh được chuyển vào thư mục `_anh_da_loc` nằm trong thư mục ảnh.
   Nhóm nào app chưa chắc chắn thì mặc định giữ hết, bạn tự chọn. Lựa chọn được nhớ lại nếu bạn đóng app giữa chừng.
4. Đổi ý thì bấm **Hoàn tác**. Hài lòng rồi thì tự xoá thư mục `_anh_da_loc` để lấy lại dung lượng.

### Dùng bằng dòng lệnh

```sh
./chay.sh quet ~/Pictures                    # chỉ xem kết quả, không đụng vào file
./chay.sh quet ~/Pictures --do-nhay chat     # chat | vua | rong
./chay.sh quet ~/Pictures --json
./chay.sh quet ~/Pictures --chuyen           # chuyển luôn ảnh bị loại, không hỏi lại
./chay.sh hoan-tac ~/Pictures                # trả lại lần dọn gần nhất
```

## Nhận diện từng người (tuỳ chọn)

Mặc định tắt. Mở mục **Mọi người**, bấm **Bật nhận diện người** (tải thêm model 39 MB ở lần đầu), app sẽ gom ảnh theo từng người để bạn:

- đặt tên, gộp hai nhóm là cùng một người, gỡ khuôn mặt bị nhận nhầm; app nhớ các quyết định này ở những lần quét sau;
- chỉ xem các nhóm ảnh trùng có một người nào đó;
- chọn ảnh đẹp theo người đã đặt tên: ảnh họ mở mắt, rõ mặt được ưu tiên hơn người lạ trong khung hình.

Mặt quá nhỏ, mờ hoặc quay ngang thì app không đoán bừa. Trẻ em, ảnh cách nhau nhiều năm và các cặp sinh đôi dễ bị nhầm hơn.

## App chọn ảnh thế nào

**Gom nhóm.** Mỗi ảnh được model CLIP biến thành một vector mô tả nội dung. Hai ảnh có vector rất gần nhau còn phải qua
một bước kiểm tra nữa: khớp hình học (ORB), hoặc cùng có mặt người và chụp cách nhau không quá 20 giây.
Bản sao bị xoay hoặc lật gương cũng được nhận ra.
Ảnh chụp màn hình chỉ được gom khi là bản sao thật, vì các ảnh chụp cùng một app trông rất giống nhau.

**Chấm điểm** (so với các ảnh khác trong cùng nhóm, nên không so điểm giữa hai nhóm):

| Tiêu chí | Ảnh có người | Ảnh khác | Cách đo |
|---|---|---|---|
| Độ nét | 32% | 46% | Laplacian; ảnh có người thì ưu tiên nét ở mặt |
| Mắt mở, đủ mặt | 26% | – | YuNet + FaceMesh |
| Nụ cười | 7% | – | FaceMesh |
| Thẩm mỹ | 15% | 28% | LAION Aesthetic trên CLIP |
| Độ sáng | 10% | 14% | Vùng cháy sáng, tối đen |
| Độ phân giải | 10% | 12% | Số điểm ảnh |

Nhóm chỉ gồm **bản sao** của một ảnh thì giữ bản nhiều điểm ảnh nhất, còn thông tin máy ảnh, ít nén nhất.
Trọng số nằm ở đầu `photopicker/score.py`, ngưỡng gom nhóm ở đầu `photopicker/group.py`.

## An toàn cho ảnh

- App không xoá file nào, chỉ chuyển chỗ, và ghi sổ trước mỗi lần chuyển để hoàn tác được.
- Mỗi nhóm luôn còn ít nhất một ảnh. Ảnh đã bị sửa hoặc ảnh định giữ đã mất kể từ lúc quét thì cả nhóm được để yên.
- File đi kèm cùng tên (video Live Photo, RAW, `.xmp`, `.aae`) được chuyển cùng ảnh, trừ khi còn ảnh cùng tên ở lại.
- Không đụng vào thư viện của Apple Photos (`.photoslibrary`) và Lightroom. Muốn lọc thì xuất ảnh ra thư mục thường.

Phần chống lộ dữ liệu được mô tả trong [BAO-MAT.md](BAO-MAT.md).

## Hạn chế

- Điểm thẩm mỹ là ý kiến của một model, hãy xem lại trước khi chuyển. Người đang cười híp mắt có thể bị đoán là nhắm mắt.
- Ảnh cùng cảnh nhưng bị cắt hay nghiêng nhiều, lại không còn giờ chụp, có thể bị bỏ sót: khi phân vân app chọn không gom.
- Mac Intel không có thư viện nhận diện mắt nhắm và nụ cười, app vẫn chạy nhưng bỏ qua hai mục này.
- Chưa đọc trực tiếp ảnh RAW và chưa xử lý video.

Model và bộ nhớ đệm nằm ở `~/.photopicker` (đổi bằng biến `PHOTOPICKER_HOME`). Bộ nhớ đệm có ảnh thu nhỏ của ảnh đã quét;
xoá `cache.sqlite` ở đó lúc nào cũng được.

## Phát triển

```sh
.venv/bin/python -m pip install --require-hashes -r requirements-dev.lock
.venv/bin/python -m pytest
```

| File | Việc |
|---|---|
| `photopicker/models.py` | Tải và chạy các model |
| `photopicker/analyze.py` | Đọc ảnh, trích đặc trưng, bộ nhớ đệm |
| `photopicker/group.py` | Gom nhóm |
| `photopicker/score.py` | Chấm điểm, chọn ảnh |
| `photopicker/actions.py` | Chuyển ảnh, hoàn tác |
| `photopicker/people.py` | Nhận diện từng người: vân mặt, gom người, lưu tên |
| `photopicker/netguard.py` | Khoá kết nối ra ngoài máy |
| `tools/danh_gia.py` | Đo độ chính xác từ file "Xuất số liệu" |
| `ios/` | App iPhone |
| `photopicker/server.py`, `web/index.html` | Giao diện |

Thêm thư viện thì sửa `requirements.txt` rồi tạo lại hai file `.lock` bằng `uv pip compile --universal --generate-hashes`.

**Đo trên 4.000 ảnh** (3.000 ảnh khác nhau của bộ Imagenette, thêm 4 biến thể cho 250 ảnh), mức "Gom vừa phải": tìm đủ 250/250
bản thu nhỏ, 250/250 bản xoay, 250/250 bản lật gương, 192/250 bản bị cắt và nghiêng; 3 nhóm có lẫn ảnh khác nguồn.

Không dùng gói `mediapipe` vì nó có sẵn phần gửi thống kê về Google; app chạy thẳng file model bằng LiteRT.
