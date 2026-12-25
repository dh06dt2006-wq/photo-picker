"""Nhận ra từng người trong ảnh. Mặc định tắt; chỉ chạy khi người dùng tự bật.

Vân mặt (128 số cho mỗi khuôn mặt) nằm riêng trong people.sqlite để tắt là xoá được sạch.
Khoá là mã băm nội dung ảnh, nên đổi tên hay dời ảnh không làm mất tên người đã đặt.
"""
import heapq
import io
import json
import os
import sqlite3
import threading
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path

import cv2
import numpy as np
from PIL import ImageOps

from .analyze import MAX_FILE_BYTES, open_image
from .models import HOME, Cancelled, face_detector, onnx_bytes, private_dir

# Đo trên ảnh có ghi nhãn: khác người cao nhất 0,36; cùng người thấp nhất 0,57 (từng cặp mặt).
JOIN = 0.45             # độ giống trung bình với cả nhóm để coi là một người
JOIN_POOR = 0.52        # mặt mờ, nhỏ, nghiêng: phải giống hơn mới nhận
ASK = 0.34              # từ đây đến JOIN thì hỏi người dùng
MIN_FACE = 40           # điểm ảnh, trên ảnh đã thu về 1600
MAX_QUESTIONS = 12


class Recognizer:
    """Mỗi luồng một bộ model riêng vì OpenCV không cho dùng chung."""

    def __init__(self):
        self.local = threading.local()

    def _nets(self):
        if not hasattr(self.local, "nets"):
            self.local.nets = (
                face_detector(),
                cv2.FaceRecognizerSF.create("onnx", onnx_bytes("sface.onnx"), np.empty(0, np.uint8)))
        return self.local.nets

    def __call__(self, rgb):
        detector, recognizer = self._nets()
        bgr = cv2.cvtColor(rgb, cv2.COLOR_RGB2BGR)
        # Tìm ở 1024 điểm ảnh cho nhanh, rồi cắt mặt từ ảnh lớn cho nét.
        s = min(1.0, 1024 / max(bgr.shape[:2]))
        small = cv2.resize(bgr, None, fx=s, fy=s, interpolation=cv2.INTER_AREA) if s < 1 else bgr
        detector.setInputSize(small.shape[1::-1])
        found = detector.detect(small)[1]
        out = []
        for f in [] if found is None else found:
            f = f.copy()
            f[:14] /= s
            size = float(min(f[2:4]))
            if size < MIN_FACE:
                continue
            crop = recognizer.alignCrop(bgr, f)
            vec = recognizer.feature(crop).ravel()
            norm = float(np.linalg.norm(vec))
            if not np.isfinite(norm) or norm < 1e-6:
                continue
            # Mặt nhìn thẳng thì mũi cách đều hai mắt.
            a, b = np.linalg.norm(f[8:10] - f[4:6]), np.linalg.norm(f[8:10] - f[6:8])
            frontal = float(min(a, b) / max(a, b, 1e-6))
            sharp = float(cv2.Laplacian(cv2.cvtColor(crop, cv2.COLOR_BGR2GRAY), cv2.CV_32F).var())
            good = size >= 56 and frontal >= 0.5 and sharp >= 40 and float(f[14]) >= 0.85
            quality = float(f[14]) * frontal * min(1.0, size / 160) * min(1.0, sharp / 300)
            x, y, w, h = f[:4]
            m = 0.35 * max(w, h)
            x0, y0 = max(0, int(x - m)), max(0, int(y - m))
            head = bgr[y0:int(y + h + m), x0:int(x + w + m)]
            ok, jpg = cv2.imencode(".jpg", cv2.resize(head, (160, round(160 * head.shape[0] / head.shape[1])),
                                                      interpolation=cv2.INTER_AREA), [cv2.IMWRITE_JPEG_QUALITY, 85])
            out.append({"box": [float(v) for v in f[:4]], "good": good, "quality": quality,
                        "vec": (vec / norm).astype(np.float32), "thumb": jpg.tobytes()})
        return out


def read_photo(path):
    if os.path.getsize(path) > MAX_FILE_BYTES:
        raise ValueError("file quá lớn")
    with open_image(io.BytesIO(Path(path).read_bytes())) as im:
        im.draft("RGB", (1600, 1600))
        im = ImageOps.exif_transpose(im)
        im.thumbnail((1600, 1600))
        return np.asarray(im.convert("RGB"))


# ---- Gom mặt thành người

def cluster(vecs, photo, good, quality, fixed=None, banned=None, apart=()):
    """Gom các mặt thành người theo độ giống TRUNG BÌNH với cả nhóm.

    Nối theo từng cặp thì chỉ cần một cặp nhầm là hai người dính làm một.
      photo[i]: ảnh chứa mặt i; hai mặt trong cùng một ảnh là hai người khác nhau.
      fixed: {mặt: mã người} do người dùng xác nhận. banned: {(mặt, mã người)} người dùng đã gỡ.
      apart: {(mã người, mã người)} người dùng bảo là khác nhau.
    Trả về ([(mã người | None, [mặt])], [mặt chưa rõ của ai], [(nhóm, nhóm)] cần hỏi).
    """
    fixed, banned = fixed or {}, banned or set()
    apart = {frozenset(p) for p in apart}
    n = len(vecs)
    if not n:
        return [], [], []
    sums = np.zeros((max(64, n), vecs.shape[1]), np.float32)
    person, members, photos, refused = [], [], [], []

    def new(pid):
        person.append(pid)
        members.append([])
        photos.append(set())
        refused.append({f for f, p in banned if p == pid} if pid is not None else set())
        return len(person) - 1

    def add(c, i):
        members[c].append(i)
        photos[c].add(photo[i])
        sums[c] += vecs[i]

    by_person = {}
    for i, pid in sorted(fixed.items()):
        if pid not in by_person:
            by_person[pid] = new(pid)
        add(by_person[pid], i)

    def nearest(i, need):
        k = len(person)
        if not k:
            return None
        score = sums[:k] @ vecs[i] / np.array([len(m) for m in members], np.float32)
        for c in np.argsort(-score)[:8]:
            if score[c] < need:
                return None
            if photo[i] not in photos[c] and i not in refused[c]:
                return int(c)
        return None

    order = [i for i in sorted(range(n), key=lambda i: (-quality[i], i)) if i not in fixed]
    for i in (i for i in order if good[i]):
        c = nearest(i, JOIN)
        add(new(None) if c is None else c, i)

    # Gộp các nhóm gần nhau nhất trước.
    k = len(person)
    alive, stamp = [True] * k, [0] * k

    def allowed(a, b):
        if person[a] is not None and person[b] is not None:
            return False  # chỉ người dùng mới được gộp hai người đã xác nhận
        return (not photos[a] & photos[b] and not refused[a].intersection(members[b])
                and not refused[b].intersection(members[a]))

    counts = np.array([len(m) for m in members], np.float32)
    heap = []

    def push(a, first, floor):
        score = sums[first:k] @ sums[a] / (counts[first:k] * counts[a])
        for b in np.nonzero(score >= floor)[0] + first:
            if b != a and alive[b]:
                heapq.heappush(heap, (-float(score[b - first]), min(a, int(b)), max(a, int(b)),
                                      stamp[min(a, b)], stamp[max(a, b)]))

    for a in range(k):
        push(a, a + 1, JOIN)
    while heap:
        _, a, b, sa, sb = heapq.heappop(heap)
        if not (alive[a] and alive[b]) or (stamp[a], stamp[b]) != (sa, sb) or not allowed(a, b):
            continue
        members[a] += members[b]
        photos[a] |= photos[b]
        refused[a] |= refused[b]
        sums[a] += sums[b]
        counts[a] += counts[b]
        person[a] = person[a] if person[a] is not None else person[b]
        alive[b] = False
        stamp[a] += 1
        push(a, 0, JOIN)

    loose = []
    for i in (i for i in order if not good[i]):
        c = None
        score = sums[:k] @ vecs[i] / counts if k else np.zeros(0)
        for j in np.argsort(-score)[:8]:
            if score[j] < JOIN_POOR:
                break
            if alive[j] and photo[i] not in photos[j] and i not in refused[j]:
                c = int(j)
                break
        if c is None:
            loose.append(i)
        else:  # không cộng vào tổng: mặt mờ không được làm lệch cả nhóm
            members[c].append(i)
            photos[c].add(photo[i])

    live = [c for c in range(k) if alive[c]]
    place = {c: r for r, c in enumerate(live)}
    questions = []
    for a in live:
        score = sums[:k] @ sums[a] / (counts * counts[a])
        for b in np.nonzero(score >= ASK)[0]:
            b = int(b)
            if b <= a or not alive[b] or photos[a] & photos[b]:
                continue
            if len(members[a]) < 2 or len(members[b]) < 2 or frozenset((person[a], person[b])) in apart:
                continue
            questions.append((float(score[b]), place[a], place[b]))
    questions.sort(reverse=True)
    return ([(person[c], sorted(members[c], key=lambda i: (-quality[i], i))) for c in live], loose,
            [(a, b) for _, a, b in questions[:MAX_QUESTIONS]])


# ---- Lưu trữ

class PeopleStore:
    def __init__(self, path=None):
        self.path = Path(path or HOME / "people.sqlite")
        self.lock = threading.RLock()
        self.db = None
        if self.path.exists():
            self._open()

    @property
    def enabled(self):
        return self.db is not None

    def _open(self):
        private_dir(self.path.parent)
        self.path.touch(mode=0o600)
        os.chmod(self.path, 0o600)
        self.db = sqlite3.connect(self.path, check_same_thread=False, timeout=30)
        with self.db:
            self.db.execute("PRAGMA secure_delete = ON")
            self.db.execute("CREATE TABLE IF NOT EXISTS photos (sha TEXT PRIMARY KEY)")
            self.db.execute("CREATE TABLE IF NOT EXISTS faces (id INTEGER PRIMARY KEY, sha TEXT, box TEXT, "
                            "good INTEGER, quality REAL, vec BLOB, thumb BLOB)")
            self.db.execute("CREATE INDEX IF NOT EXISTS faces_sha ON faces (sha)")
            self.db.execute("CREATE TABLE IF NOT EXISTS persons (id INTEGER PRIMARY KEY AUTOINCREMENT, name TEXT, "
                            "hidden INTEGER DEFAULT 0)")
            # yes = 1: người dùng xác nhận mặt này là người đó; 0: đã gỡ ra
            self.db.execute("CREATE TABLE IF NOT EXISTS links (face INTEGER, person INTEGER, yes INTEGER, "
                            "PRIMARY KEY (face, person))")
            self.db.execute("CREATE TABLE IF NOT EXISTS apart (a INTEGER, b INTEGER, PRIMARY KEY (a, b))")

    def enable(self):
        with self.lock:
            if not self.enabled:
                self._open()

    def erase(self):
        """Tắt và xoá toàn bộ vân mặt, tên người."""
        with self.lock:
            if self.db is not None:
                with self.db:
                    for table in ("faces", "links", "persons", "apart", "photos"):
                        self.db.execute(f"DELETE FROM {table}")  # nosec B608: tên bảng cố định
                self.db.close()
                self.db = None
            for suffix in ("", "-journal", "-wal", "-shm"):
                Path(f"{self.path}{suffix}").unlink(missing_ok=True)

    def close(self):
        with self.lock:
            if self.db is not None:
                self.db.close()
                self.db = None

    def _all(self, sql, args=()):
        with self.lock:
            if self.db is None:
                raise ValueError("Tính năng nhận diện người đang tắt.")
            return self.db.execute(sql, args).fetchall()

    def index(self, photos, recognizer, progress=lambda done, total: None, stop=lambda: False):
        """Tìm mặt trong các ảnh chưa xem. Mỗi ảnh chỉ làm một lần."""
        known = {s for s, in self._all("SELECT sha FROM photos")}
        todo = list({p.sha: p for p in photos if p.sha not in known}.values())

        def look(p):
            try:
                rgb = read_photo(p.path)
            except Exception:  # ảnh vừa bị xoá hay hỏng: lần sau thử lại
                return p, None
            return p, recognizer(rgb)  # lỗi ở model thì phải báo, không được coi như ảnh không có mặt

        with ThreadPoolExecutor(max(2, min(8, os.cpu_count() or 2))) as pool:
            for i in range(0, len(todo), 32):
                if stop():
                    raise Cancelled
                rows = [r for r in pool.map(look, todo[i:i + 32]) if r[1] is not None]
                with self.lock:
                    if self.db is None:  # vừa bị tắt giữa chừng
                        raise Cancelled
                    with self.db:
                        self.db.executemany("INSERT OR IGNORE INTO photos VALUES (?)", [(p.sha,) for p, _ in rows])
                        self.db.executemany(
                            "INSERT INTO faces (sha, box, good, quality, vec, thumb) VALUES (?,?,?,?,?,?)",
                            [(p.sha, json.dumps(f["box"]), int(f["good"]), f["quality"], f["vec"].tobytes(), f["thumb"])
                             for p, faces in rows for f in faces])
                progress(min(i + 32, len(todo)), len(todo))

    def group(self, shas):
        """Gom lại từ đầu, giữ mọi xác nhận của người dùng."""
        rows = [r for r in self._all("SELECT id, sha, good, quality, vec, box FROM faces ORDER BY id") if r[1] in shas]
        ids = [r[0] for r in rows]
        at = {f: i for i, f in enumerate(ids)}
        links = self._all("SELECT face, person, yes FROM links")
        names = {i: (name, bool(hidden)) for i, name, hidden in self._all("SELECT id, name, hidden FROM persons")}
        vecs = np.frombuffer(b"".join(r[4] for r in rows), np.float32).reshape(len(rows), -1) if rows else np.zeros((0, 1))
        groups, loose, questions = cluster(
            vecs, [r[1] for r in rows], [bool(r[2]) for r in rows], [r[3] for r in rows],
            {at[f]: p for f, p, yes in links if yes and f in at}, {(at[f], p) for f, p, yes in links if not yes and f in at},
            self._all("SELECT a, b FROM apart"))
        people = [{"person": pid, "name": names.get(pid, (None, False))[0], "hidden": names.get(pid, (None, False))[1],
                   "faces": [ids[i] for i in m]} for pid, m in groups]
        return {"people": people, "loose": len(loose), "questions": questions,
                "sha": {ids[i]: r[1] for i, r in enumerate(rows)}, "box": {ids[i]: json.loads(r[5]) for i, r in enumerate(rows)}}

    def thumb(self, face):
        rows = self._all("SELECT thumb FROM faces WHERE id=?", (face,))
        if not rows:
            raise ValueError("Không có khuôn mặt này.")
        return rows[0][0]

    # Mỗi lần người dùng quyết định điều gì, các mặt liên quan được ghi là đã xác nhận.
    def confirm(self, person, faces):
        """person: mã đã có, hoặc None để tạo người mới. Trả về mã người."""
        with self.lock, self.db:
            if person is None:
                person = self.db.execute("INSERT INTO persons (name) VALUES (NULL)").lastrowid
            self.db.executemany("DELETE FROM links WHERE face=? AND yes=1", [(f,) for f in faces])
            self.db.executemany("INSERT OR REPLACE INTO links VALUES (?,?,1)", [(f, person) for f in faces])
        return person

    def rename(self, person, name):
        with self.lock, self.db:
            self.db.execute("UPDATE persons SET name=? WHERE id=?", (name, person))

    def hide(self, person, hidden):
        with self.lock, self.db:
            self.db.execute("UPDATE persons SET hidden=? WHERE id=?", (int(hidden), person))

    def merge(self, a, b):
        """Gộp người b vào người a."""
        with self.lock, self.db:
            self.db.execute("DELETE FROM links WHERE person=? AND yes=0 AND face IN "
                            "(SELECT face FROM links WHERE person=? AND yes=1)", (a, b))
            self.db.execute("UPDATE OR IGNORE links SET person=? WHERE person=?", (a, b))
            self.db.execute("DELETE FROM links WHERE person=?", (b,))
            self.db.execute("UPDATE persons SET name = COALESCE(name, (SELECT name FROM persons WHERE id=?)) WHERE id=?", (b, a))
            self.db.execute("DELETE FROM persons WHERE id=?", (b,))
            self.db.execute("DELETE FROM apart WHERE a=? OR b=?", (b, b))

    def remove(self, person, face):
        with self.lock, self.db:
            self.db.execute("INSERT OR REPLACE INTO links VALUES (?,?,0)", (face, person))

    def keep_apart(self, a, b):
        with self.lock, self.db:
            self.db.execute("INSERT OR IGNORE INTO apart VALUES (?,?)", (min(a, b), max(a, b)))
