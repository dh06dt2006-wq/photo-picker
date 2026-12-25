"""Gom ảnh trùng / gần giống thành nhóm.

Hai ảnh được nối khi thoả một trong các điều kiện:
  1. cùng nội dung file, hoặc cùng điểm ảnh (bản nén lại, đổi cỡ, xoay, lật gương);
  2. CLIP thấy rất giống VÀ khớp hình học bằng ORB (cùng khung cảnh);
  3. CLIP thấy rất giống, đều có mặt người, VÀ chụp sát giờ nhau (hoặc giống gần tuyệt đối).
CLIP một mình không đủ: nó coi hai bức khác nhau cùng chủ đề là giống nhau.
"""
from collections import defaultdict
from functools import lru_cache

import cv2
import numpy as np

from .analyze import TINY

LEVELS = {"chat": 0.95, "vua": 0.90, "rong": 0.85}
BURST_SECONDS = 20      # chụp sát nhau thế này thì hạ ngưỡng xuống một chút
BURST_BONUS = 0.04
LINK_SLACK = 0.07       # cặp xa nhất trong nhóm được phép thấp hơn ngưỡng bao nhiêu
MIN_INLIERS = 22
MIN_SPREAD = 0.06
PEOPLE_SURE = 0.96
UNSURE_MARGIN = 0.015   # vừa đủ qua ngưỡng: vẫn gom nhưng để người dùng quyết định
HASH_BITS = 6           # số bit khác nhau tối đa giữa hai bản xoay/lật


def turn(a, k):
    """8 cách xoay và lật một ảnh vuông; k = 0 là giữ nguyên."""
    a = np.rot90(a, k % 4)
    return a[:, ::-1] if k >= 4 else a


class Matcher:
    def __init__(self, photos, thumb):
        self.photos, self.thumb = photos, thumb
        self.orb = cv2.ORB_create(700, fastThreshold=10)
        self.bf = cv2.BFMatcher(cv2.NORM_HAMMING)
        # Giới hạn số ảnh giữ trong RAM để thư viện lớn không làm đầy bộ nhớ.
        self.small = lru_cache(2000)(self._small)
        self.features = lru_cache(2000)(self._features)

    def _gray(self, i):
        return cv2.imdecode(np.frombuffer(self.thumb(self.photos[i]), np.uint8), cv2.IMREAD_GRAYSCALE)

    def _small(self, i):
        g = cv2.resize(self._gray(i), (96, 96), interpolation=cv2.INTER_AREA).astype(np.float32)
        g -= cv2.GaussianBlur(g, (0, 0), 6)  # so chi tiết, bỏ qua sáng tối tổng thể
        return (g - g.mean()) / (g.std() + 1e-3)

    def _features(self, i):
        kp, d = self.orb.detectAndCompute(self._gray(i), None)
        return np.float32([p.pt for p in kp]), d

    def same_pixels(self, i, j, k=0):
        """Cùng một bức, chỉ khác cỡ hay độ nén (và cách xoay k)."""
        a, b = self.photos[i], self.photos[j]
        ratio = a.height / a.width if k % 2 else a.width / a.height
        if abs(np.log(ratio / (b.width / b.height))) > 0.02:
            return False
        x, y = turn(self.small(i), k), self.small(j)
        if (x * y).mean() < 0.95:
            return False
        # Khác nhau tập trung ở một chỗ (một dòng chữ, một nét mặt) thì không phải bản sao.
        return cv2.blur((x - y) ** 2, (9, 9)).max() < 1.0

    def same_scene(self, i, j):
        (pa, da), (pb, db) = self.features(i), self.features(j)
        if da is None or db is None or len(da) < 12 or len(db) < 12:
            return False
        good = [m[0] for m in self.bf.knnMatch(da, db, k=2) if len(m) == 2 and m[0].distance < 0.78 * m[1].distance]
        if len(good) < MIN_INLIERS:
            return False
        src, dst = pa[[m.queryIdx for m in good]], pb[[m.trainIdx for m in good]]
        h, mask = cv2.findHomography(src, dst, cv2.RANSAC, 6.0, maxIters=300)
        if mask is None or h is None:
            return False
        kept = mask.ravel() > 0
        # Vân lặp lại (cỏ, gạch, bóng golf) cũng cho nhiều điểm khớp, nhưng khớp lộn xộn,
        # dồn vào một góc, hoặc cần bóp méo ảnh vô lý.
        if kept.sum() < MIN_INLIERS or kept.mean() < 0.4:
            return False
        scale = np.linalg.det(h[:2, :2])
        return 0.15 < scale < 7 and min(_spread(src[kept]), _spread(dst[kept])) > MIN_SPREAD


def _spread(points):
    """Các điểm khớp trải rộng bao nhiêu trên ảnh 480 điểm ảnh (0..1)."""
    return float(points.std(axis=0).min()) / 480


def _candidates(emb, floor):
    pairs = []
    for start in range(0, len(emb), 1024):
        sims = emb[start:start + 1024] @ emb.T
        rows, cols = np.nonzero(sims >= floor)
        keep = cols > rows + start
        rows, cols = rows[keep], cols[keep]
        pairs.append((sims[rows, cols], rows + start, cols))
    s, a, b = (np.concatenate(x) for x in zip(*pairs))
    order = np.argsort(-s, kind="stable")
    return list(zip(s[order].tolist(), a[order].tolist(), b[order].tolist()))


def _hash(tiny):
    """pHash 64 bit cho cả loạt ảnh 32×32."""
    n = np.arange(TINY)
    dct = np.cos(np.pi * (2 * n[None] + 1) * np.arange(1, 9)[:, None] / (2 * TINY)).astype(np.float32)
    c = (dct @ tiny @ dct.T).reshape(len(tiny), 64)
    bits = c > np.median(c, axis=1, keepdims=True)
    return np.packbits(bits, axis=1).copy().view(np.uint64).ravel()


def _turned_pairs(photos):
    """Các cặp có thể là bản xoay/lật của nhau: (i, j, k)."""
    tiny = np.stack([np.frombuffer(p.tiny, np.uint8).reshape(TINY, TINY) for p in photos]).astype(np.float32)
    textured = tiny.std(axis=(1, 2)) > 6  # ảnh trơn thì mã băm vô nghĩa
    base = _hash(tiny)
    for k in range(1, 8):
        turned = _hash(np.stack([turn(t, k) for t in tiny]))
        for start in range(0, len(photos), 1024):
            near = np.bitwise_count(turned[start:start + 1024, None] ^ base[None]) <= HASH_BITS
            for i, j in zip(*np.nonzero(near)):
                i += start
                if i != j and textured[i] and textured[j]:
                    yield int(i), int(j), k


def group_photos(photos, thumb, threshold=LEVELS["vua"], progress=lambda done, total: None):
    """Trả về [{"kind": "copy" | "similar", "members": [chỉ số ảnh], "unsure": lý do | None}].

    thumb(photo) trả về JPEG thu nhỏ. progress được gọi đều đặn và có thể ném lỗi để dừng.
    """
    if len(photos) < 2:
        return []
    emb = np.stack([p.embedding for p in photos])
    matcher = Matcher(photos, thumb)
    root = list(range(len(photos)))
    members = {i: [i] for i in root}
    similar = set()  # gốc của các nhóm có ít nhất một liên kết "gần giống"
    unsure = {}

    def merge(a, b, is_similar=False, doubt=None):
        a, b = root[a], root[b]
        if a == b:
            return
        if len(members[a]) < len(members[b]):
            a, b = b, a
        for m in members[b]:
            root[m] = a
        members[a] += members.pop(b)
        if is_similar or b in similar:
            similar.add(a)
        similar.discard(b)
        doubt = doubt or unsure.pop(b, None)
        if doubt:
            unsure.setdefault(a, doubt)

    by_sha = defaultdict(list)
    for i, p in enumerate(photos):
        by_sha[p.sha].append(i)
    for same in by_sha.values():
        for i in same[1:]:
            merge(same[0], i)

    pairs = _candidates(emb, min(threshold - BURST_BONUS, 0.90))
    total = 2 * len(pairs)
    for n, (s, a, b) in enumerate(pairs):
        if n % 64 == 0:
            progress(n, total)
        if s >= 0.90 and root[a] != root[b] and matcher.same_pixels(a, b):
            merge(a, b)
    for i, j, k in _turned_pairs(photos):
        if root[i] != root[j] and matcher.same_pixels(i, j, k):
            merge(i, j, doubt="Có bản bị xoay hoặc lật gương, app không biết chiều nào đúng")
    for n, (s, a, b) in enumerate(pairs):
        if n % 64 == 0:
            progress(len(pairs) + n, total)
        ra, rb = root[a], root[b]
        pa, pb = photos[a], photos[b]
        # Hai ảnh chụp màn hình khác nhau vẫn "giống" vì chung giao diện: chỉ nhận bản sao thật.
        if ra == rb or pa.graphic or pb.graphic:
            continue
        burst = pa.taken is not None and pb.taken is not None and abs(pa.taken - pb.taken) <= BURST_SECONDS
        need = threshold - (BURST_BONUS if burst else 0)
        if s < need:
            continue
        # Mọi cặp trong nhóm mới đều phải đủ giống, để A~B~C~D không kéo A và D về một nhóm.
        if (emb[members[ra]] @ emb[members[rb]].T).min() < threshold - LINK_SLACK:
            continue
        # Người cử động nên hình học có thể lệch; còn cảnh vật, giấy tờ thì phải khớp ORB,
        # nếu không các trang tài liệu chụp liên tiếp sẽ bị gom làm một.
        people = pa.faces and pb.faces and (burst or s >= PEOPLE_SURE)
        if people or matcher.same_scene(a, b):
            merge(a, b, True, "Chỉ hơi giống nhau" if s < need + UNSURE_MARGIN else None)

    return [{"kind": "similar" if r in similar else "copy", "members": sorted(m), "unsure": unsure.get(r)}
            for r, m in sorted(members.items(), key=lambda kv: min(kv[1])) if len(m) > 1]
