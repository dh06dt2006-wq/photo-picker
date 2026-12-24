# Lọc ảnh trùng 📷

App chạy **ngay trên máy tính của bạn**: gom các ảnh trùng hoặc gần giống nhau thành nhóm, rồi dùng AI chấm điểm để
đề xuất ảnh đẹp nhất nên giữ. Ảnh không được gửi đi đâu.

## Cài và chạy

Cần [Python 3.11 trở lên](https://www.python.org/downloads/) và khoảng 1 GB ổ đĩa. Không cần card đồ hoạ.

- **Mac / Linux:** `./chay.sh`
- **Windows:** bấm đúp `chay.bat`

Lần đầu app tự cài thư viện, rồi tải model (khoảng 360 MB) khi bạn quét ảnh lần đầu. Sau đó dùng được khi không có mạng.

1. Bấm **Chọn thư mục…** rồi **Quét ảnh**.
2. Xem từng nhóm. Ảnh viền xanh là ảnh app đề xuất giữ. Bấm **Giữ / Loại** để đổi, bấm vào ảnh để phóng to và so sánh.
3. Bấm **Chuyển ảnh bị loại**. Ảnh được chuyển vào thư mục `_anh_da_loc` nằm trong thư mục ảnh.
4. Đổi ý thì bấm **Hoàn tác**. Hài lòng rồi thì tự xoá thư mục `_anh_da_loc` để lấy lại dung lượng.

### Dùng bằng dòng lệnh

```sh
./chay.sh quet ~/Pictures                    # chỉ xem kết quả, không đụng vào file
./chay.sh quet ~/Pictures --do-nhay chat     # chat | vua | rong
./chay.sh quet ~/Pictures --json
./chay.sh quet ~/Pictures --chuyen           # chuyển luôn ảnh bị loại, không hỏi lại
./chay.sh hoan-tac ~/Pictures                # trả lại lần dọn gần nhất
```

## App chọn ảnh thế nào

**Gom nhóm.** Mỗi ảnh được model CLIP biến thành một vector mô tả nội dung. Hai ảnh có vector rất gần nhau còn phải qua
một bước kiểm tra nữa: khớp hình học (ORB), hoặc cùng có mặt người và chụp cách nhau không quá 20 giây.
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
- Giao diện chỉ mở trên `127.0.0.1` và cần mã riêng trong đường dẫn, nên trang web khác không đọc được ảnh.

## Hạn chế

- Điểm thẩm mỹ là ý kiến của một model, hãy xem lại trước khi chuyển. Người đeo kính râm hay đang cười híp mắt có thể bị đoán sai.
- Chưa gom được ảnh bị lật gương, hoặc bị xoay mà không có thông tin EXIF.
- Mac Intel không có thư viện nhận diện mắt nhắm và nụ cười, app vẫn chạy nhưng bỏ qua hai mục này.
- Chưa đọc trực tiếp ảnh RAW và chưa xử lý video.

Model và bộ nhớ đệm nằm ở `~/.photopicker` (đổi bằng biến `PHOTOPICKER_HOME`). Bộ nhớ đệm có ảnh thu nhỏ của ảnh đã quét;
xoá `cache.sqlite` ở đó lúc nào cũng được.

## Phát triển

```sh
.venv/bin/python -m pip install pytest && .venv/bin/python -m pytest
```

| File | Việc |
|---|---|
| `photopicker/models.py` | Tải và chạy các model |
| `photopicker/analyze.py` | Đọc ảnh, trích đặc trưng, bộ nhớ đệm |
| `photopicker/group.py` | Gom nhóm |
| `photopicker/score.py` | Chấm điểm, chọn ảnh |
| `photopicker/actions.py` | Chuyển ảnh, hoàn tác |
| `photopicker/server.py`, `web/index.html` | Giao diện |

Không dùng gói `mediapipe` vì nó có sẵn phần gửi thống kê về Google; app chạy thẳng file model bằng LiteRT.
