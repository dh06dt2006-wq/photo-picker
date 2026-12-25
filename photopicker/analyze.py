"""Đọc ảnh, trích đặc trưng, và lưu vào bộ nhớ đệm để lần quét sau không phải tính lại."""
import hashlib
import io
import json
import os
import sqlite3
import threading
import time
from concurrent.futures import ThreadPoolExecutor
from dataclasses import dataclass, field
from datetime import datetime
from pathlib import Path

import cv2
import numpy as np
from PIL import Image, ImageOps

from .models import HOME, Cancelled, Clip, Faces, private_dir

FORMATS = ["JPEG", "PNG", "WEBP", "BMP", "TIFF"]  # không mở định dạng lạ, dù đuôi file là .jpg (JPEG gồm cả MPO)
try:
    import pillow_heif
    pillow_heif.register_heif_opener()
    FORMATS.append("HEIF")
except ImportError:
    pass
MAX_FILE_BYTES = 500_000_000
MAX_PIXELS = 250_000_000        # chặn "bom ảnh": file nhỏ nhưng giải nén ra hàng chục GB
Image.MAX_IMAGE_PIXELS = None   # tự kiểm tra trong open_image()

EXTENSIONS = {".jpg", ".jpeg", ".png", ".webp", ".heic", ".heif", ".bmp", ".tif", ".tiff"}
TRASH_NAME = "_anh_da_loc"
# Kho ảnh của ứng dụng khác: dời file bên trong sẽ làm hỏng kho.
SKIP_DIRS = {TRASH_NAME, "@eaDir", "$RECYCLE.BIN", "node_modules"}
SKIP_SUFFIXES = (".photoslibrary", ".lrdata", ".aplibrary", ".app")
CACHE_VERSION = 3
CACHE_DAYS = 90                 # ảnh không gặp lại sau ngần này ngày thì bỏ khỏi bộ nhớ đệm
TINY = 32


@dataclass
class Photo:
    path: str
    size: int
    mtime_ns: int
    sha: str = ""
    width: int = 0
    height: int = 0
    taken: float | None = None      # giây, theo EXIF
    camera: bool = False
    graphic: bool = False           # ảnh chụp màn hình, đồ hoạ
    sharpness: float = 0.0
    exposure: float = 0.0
    aesthetic: float = 0.0
    faces: list = field(default_factory=list)
    embedding: np.ndarray | None = None
    tiny: bytes = b""               # ảnh xám 32×32, để tìm bản xoay/lật

    focus: list | None = None       # các mặt đã đặt tên; None = cả nhóm không có ai được đặt tên

    @property
    def main(self):
        """Các khuôn mặt dùng để chấm điểm."""
        return self.faces if self.focus is None else self.focus

    @property
    def pixels(self):
        return self.width * self.height


def find_photos(root):
    seen = set()
    result = []
    for folder, dirs, files in os.walk(root):
        dirs[:] = sorted(d for d in dirs if d not in SKIP_DIRS and not d.startswith(".")
                         and not d.lower().endswith(SKIP_SUFFIXES))
        for name in sorted(files):
            path = os.path.join(folder, name)
            if name.startswith(".") or Path(name).suffix.lower() not in EXTENSIONS or os.path.islink(path):
                continue
            try:
                st = os.stat(path)
            except OSError:
                continue
            # Hai tên của cùng một file (hardlink) không phải là ảnh trùng.
            if st.st_ino and (st.st_dev, st.st_ino) in seen:
                continue
            seen.add((st.st_dev, st.st_ino))
            result.append(Photo(path, st.st_size, st.st_mtime_ns))
    return result


def storable(text):
    """Tên file hỏng mã (gặp trên ổ đĩa cũ) không lưu hay hiển thị được."""
    try:
        text.encode("utf-8")
        return True
    except UnicodeEncodeError:
        return False


def open_image(source):
    im = Image.open(source, formats=FORMATS)
    if im.width * im.height > MAX_PIXELS:
        im.close()
        raise ValueError(f"ảnh quá lớn ({im.width}×{im.height})")
    return im


def _taken(exif):
    sub = exif.get_ifd(0x8769)
    text = sub.get(0x9003) or sub.get(0x9004)
    if not text:
        return None
    try:
        t = datetime.strptime(str(text).strip("\0 "), "%Y:%m:%d %H:%M:%S")
    except ValueError:
        return None
    frac = str(sub.get(0x9291) or "").strip("\0 ")
    # Tính theo giờ ghi trong ảnh, không phụ thuộc múi giờ của máy.
    return (t - datetime(1970, 1, 1)).total_seconds() + (float(f"0.{frac}") if frac.isdigit() else 0)


def _fit(rgb, edge, upscale=False):
    h, w = rgb.shape[:2]
    s = edge / max(h, w)
    if s >= 1 and not upscale:
        return rgb
    return cv2.resize(rgb, (max(1, round(w * s)), max(1, round(h * s))),
                      interpolation=cv2.INTER_AREA if s < 1 else cv2.INTER_LINEAR)


def _laplacian(gray):
    return cv2.Laplacian(cv2.GaussianBlur(gray, (3, 3), 0), cv2.CV_32F)


def sharpness(gray):
    """Độ nét của vùng nét nhất, để ảnh xoá phông không bị coi là mờ."""
    lap = _laplacian(gray)
    tiles = [t.var() for row in np.array_split(lap, 6) for t in np.array_split(row, 6, axis=1) if t.size]
    return float(np.percentile(tiles, 85))


def exposure(gray):
    """1 = sáng vừa, 0 = cháy sáng hoặc tối thui."""
    clipped = float((gray <= 3).mean() + (gray >= 252).mean())
    mean = float(gray.mean())
    off = max(0.0, 70 - mean, mean - 185) / 70
    return max(0.0, 1 - 2 * clipped - off)


def is_graphic(gray):
    """Ảnh chụp màn hình có các mảng phẳng tuyệt đối; ảnh máy ảnh luôn có nhiễu hạt."""
    dx = np.abs(np.diff(gray.astype(np.int16), axis=1))
    return float((dx == 0).mean()) > 0.6


def prepare(photo, faces):
    """Phần chạy trong luồng phụ. Trả về (đầu vào của CLIP, ảnh thu nhỏ)."""
    if photo.size > MAX_FILE_BYTES:
        raise ValueError("file quá lớn")
    data = Path(photo.path).read_bytes()
    photo.sha = hashlib.sha256(data).hexdigest()
    with open_image(io.BytesIO(data)) as im:
        photo.width, photo.height = im.size
        exif = im.getexif()
        photo.camera = bool(exif.get(0x010F) or exif.get(0x0110))
        try:
            photo.taken = _taken(exif)
        except Exception:  # EXIF hỏng thì coi như không có giờ chụp
            photo.taken = None
        im.draft("RGB", (1600, 1600))  # giải mã JPEG nhanh hơn nhiều
        im = ImageOps.exif_transpose(im)
        if im.mode in ("RGBA", "LA", "PA") or "transparency" in im.info:
            im = im.convert("RGBA")
            im = Image.alpha_composite(Image.new("RGBA", im.size, "white"), im)
        rgb = np.asarray(im.convert("RGB"))
    if (rgb.shape[1] > rgb.shape[0]) != (photo.width > photo.height):
        photo.width, photo.height = photo.height, photo.width
    rgb = _fit(rgb, 1600)

    # Đo mọi ảnh ở cùng cỡ thì độ nét mới so sánh được với nhau.
    gray = cv2.cvtColor(_fit(rgb, 1024, upscale=True), cv2.COLOR_RGB2GRAY)
    photo.sharpness = sharpness(gray)
    photo.exposure = exposure(gray)
    photo.graphic = not photo.camera and is_graphic(cv2.cvtColor(rgb, cv2.COLOR_RGB2GRAY))
    photo.faces = faces(rgb)
    for f in photo.faces:
        x0, y0, x1, y1 = f["box"]
        face = cv2.cvtColor(rgb[y0:y1, x0:x1], cv2.COLOR_RGB2GRAY)
        f["sharp"] = float(_laplacian(cv2.resize(face, (160, 160), interpolation=cv2.INTER_AREA)).var())
    ok, jpg = cv2.imencode(".jpg", cv2.cvtColor(_fit(rgb, 480), cv2.COLOR_RGB2BGR), [cv2.IMWRITE_JPEG_QUALITY, 82])
    photo.tiny = cv2.resize(gray, (TINY, TINY), interpolation=cv2.INTER_AREA).tobytes()
    return Clip.preprocess(rgb), jpg.tobytes()


class Cache:
    """Kết quả phân tích, ảnh thu nhỏ và lựa chọn của người dùng, lưu trong một file SQLite."""
    FIELDS = ("sha", "width", "height", "taken", "camera", "graphic", "sharpness", "exposure", "aesthetic", "faces")

    def __init__(self, path=None):
        path = Path(path or HOME / "cache.sqlite")
        private_dir(path.parent)
        self.lock = threading.Lock()
        self.today = int(time.time() // 86400)
        self.db = sqlite3.connect(path, check_same_thread=False, timeout=30)
        try:
            os.chmod(path, 0o600)
        except OSError:
            pass
        with self.lock, self.db:
            self.db.execute("DROP TABLE IF EXISTS photos")  # bản 1
            self.db.execute("CREATE TABLE IF NOT EXISTS photos2 (path TEXT PRIMARY KEY, stamp TEXT, info TEXT, "
                            "embedding BLOB, tiny BLOB, thumb BLOB, used INTEGER)")
            self.db.execute("CREATE TABLE IF NOT EXISTS choices (key TEXT PRIMARY KEY, keep TEXT, used INTEGER)")
            for table in ("photos2", "choices"):
                self.db.execute(f"DELETE FROM {table} WHERE used < ?",  # nosec B608: tên bảng cố định
                                (self.today - CACHE_DAYS,))

    @staticmethod
    def _stamp(p, tag):
        return f"{CACHE_VERSION}:{tag}:{p.size}:{p.mtime_ns}"

    def load(self, p, tag):
        with self.lock:
            row = self.db.execute("SELECT stamp, info, embedding, tiny, used FROM photos2 WHERE path=?",
                                  (p.path,)).fetchone()
            if not row or row[0] != self._stamp(p, tag):
                return False
            if row[4] != self.today:
                self.db.execute("UPDATE photos2 SET used=? WHERE path=?", (self.today, p.path))
        for k, v in json.loads(row[1]).items():
            setattr(p, k, v)
        p.embedding = np.frombuffer(row[2], np.float32)
        p.tiny = row[3]
        return True

    def save(self, items, tag):
        rows = [(p.path, self._stamp(p, tag), json.dumps({k: getattr(p, k) for k in self.FIELDS}),
                 p.embedding.tobytes(), p.tiny, thumb, self.today) for p, thumb in items]
        with self.lock, self.db:
            self.db.executemany("INSERT OR REPLACE INTO photos2 VALUES (?,?,?,?,?,?,?)", rows)

    def commit(self):
        with self.lock:
            self.db.commit()

    def thumb(self, photo):
        with self.lock:
            row = self.db.execute("SELECT thumb FROM photos2 WHERE path=?", (photo.path,)).fetchone()
        if row is None:
            raise LookupError("Không còn ảnh thu nhỏ, hãy quét lại.")
        return row[0]

    def load_choice(self, key):
        with self.lock:
            row = self.db.execute("SELECT keep FROM choices WHERE key=?", (key,)).fetchone()
        return json.loads(row[0]) if row else False

    def save_choice(self, key, keep):
        with self.lock, self.db:
            self.db.execute("INSERT OR REPLACE INTO choices VALUES (?,?,?)", (key, json.dumps(keep), self.today))

    def close(self):
        with self.lock:
            self.db.commit()
            self.db.close()


class Analyzer:
    BATCH = 16

    def __init__(self):
        self.clip = Clip()
        self.faces = Faces()
        # Cài thêm phần nhận diện biểu cảm thì kết quả đệm cũ phải được tính lại.
        self.tag = "expr" if self.faces.has_expressions else "noexpr"

    def run(self, root, cache, progress=lambda done, total: None, stop=lambda: False):
        """Trả về (các ảnh đọc được, [(đường dẫn, lỗi)]). Dừng giữa chừng thì phần đã xong vẫn được lưu."""
        photos = find_photos(root)
        errors, good, todo = [], [], []

        def safe(p):
            try:
                return p, prepare(p, self.faces), None
            except Exception as e:  # một file hỏng không được làm dừng cả lần quét
                return p, None, f"{type(e).__name__}: {e}"

        for p in photos:
            if not storable(p.path):
                errors.append((p.path.encode("utf-8", "replace").decode(), "tên file có ký tự hỏng, hãy đổi tên"))
                continue
            (good if cache.load(p, self.tag) else todo).append(p)
        cache.commit()
        progress(len(good) + len(errors), len(photos))
        with ThreadPoolExecutor(max(2, min(8, os.cpu_count() or 2))) as pool:
            for i in range(0, len(todo), self.BATCH):
                if stop():
                    raise Cancelled
                results = list(pool.map(safe, todo[i:i + self.BATCH]))
                errors += [(p.path, err) for p, _, err in results if err]
                ready = [(p, *out) for p, out, err in results if not err]
                if ready:
                    vectors, aesthetic = self.clip([x for _, x, _ in ready])
                    for (p, _, _), v, a in zip(ready, vectors, aesthetic):
                        p.embedding, p.aesthetic = v, float(a)
                    cache.save([(p, thumb) for p, _, thumb in ready], self.tag)
                    good += [p for p, _, _ in ready]
                progress(len(good) + len(errors), len(photos))
        good.sort(key=lambda p: p.path)
        return good, errors
