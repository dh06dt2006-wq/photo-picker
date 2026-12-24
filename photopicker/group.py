"""Gom ảnh trùng / gần giống thành nhóm.

Hai ảnh được nối khi thoả một trong các điều kiện:
  1. cùng nội dung file, hoặc cùng điểm ảnh (bản nén lại, bản đổi cỡ);
  2. CLIP thấy rất giống VÀ khớp hình học bằng ORB (cùng khung cảnh);
  3. CLIP thấy rất giống, đều có mặt người, VÀ chụp sát giờ nhau (hoặc giống gần tuyệt đối).
CLIP một mình không đủ: nó coi hai bức khác nhau cùng chủ đề là giống nhau.
"""
from collections import defaultdict

import cv2
import numpy as np

LEVELS = {"chat": 0.95, "vua": 0.90, "rong": 0.85}
BURST_SECONDS = 20      # chụp sát nhau thế này thì hạ ngưỡng xuống một chút
BURST_BONUS = 0.04
LINK_SLACK = 0.07       # cặp xa nhất trong nhóm được phép thấp hơn ngưỡng bao nhiêu
MIN_INLIERS = 18
PEOPLE_SURE = 0.96


def _gray(photo):
    return cv2.imdecode(np.frombuffer(photo.thumb, np.uint8), cv2.IMREAD_GRAYSCALE)


class Matcher:
    def __init__(self, photos):
        self.photos = photos
        self.orb = cv2.ORB_create(700, fastThreshold=10)
        self.bf = cv2.BFMatcher(cv2.NORM_HAMMING)
        self.small, self.features = {}, {}

    def same_pixels(self, i, j):
        """Cùng một bức, chỉ khác cỡ hay độ nén."""
        a, b = self.photos[i], self.photos[j]
        if abs(np.log((a.width / a.height) / (b.width / b.height))) > 0.02:
            return False
        for k in (i, j):
            if k not in self.small:
                g = cv2.resize(_gray(self.photos[k]), (96, 96), interpolation=cv2.INTER_AREA).astype(np.float32)
                g -= cv2.GaussianBlur(g, (0, 0), 6)  # so chi tiết, bỏ qua sáng tối tổng thể
                self.small[k] = (g - g.mean()) / (g.std() + 1e-3)
        x, y = self.small[i], self.small[j]
        if (x * y).mean() < 0.95:
            return False
        # Khác nhau tập trung ở một chỗ (một dòng chữ, một nét mặt) thì không phải bản sao.
        return cv2.blur((x - y) ** 2, (9, 9)).max() < 1.0

    def same_scene(self, i, j):
        for k in (i, j):
            if k not in self.features:
                kp, d = self.orb.detectAndCompute(_gray(self.photos[k]), None)
                self.features[k] = (np.float32([p.pt for p in kp]), d)
        (pa, da), (pb, db) = self.features[i], self.features[j]
        if da is None or db is None or len(da) < 12 or len(db) < 12:
            return False
        good = [m[0] for m in self.bf.knnMatch(da, db, k=2) if len(m) == 2 and m[0].distance < 0.78 * m[1].distance]
        if len(good) < MIN_INLIERS:
            return False
        _, mask = cv2.findHomography(pa[[m.queryIdx for m in good]], pb[[m.trainIdx for m in good]], cv2.RANSAC, 6.0,
                                     maxIters=300)
        return mask is not None and int(mask.sum()) >= MIN_INLIERS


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
    return s[order], a[order], b[order]


def group_photos(photos, threshold=LEVELS["vua"]):
    """Trả về [{"kind": "copy" | "similar", "members": [chỉ số ảnh]}], chỉ gồm nhóm từ 2 ảnh."""
    if len(photos) < 2:
        return []
    emb = np.stack([p.embedding for p in photos])
    matcher = Matcher(photos)
    root = list(range(len(photos)))
    members = {i: [i] for i in root}
    similar = set()  # gốc của các nhóm có ít nhất một liên kết "gần giống"

    def merge(a, b, is_similar):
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

    by_sha = defaultdict(list)
    for i, p in enumerate(photos):
        by_sha[p.sha].append(i)
    for same in by_sha.values():
        for i in same[1:]:
            merge(same[0], i, False)

    floor = min(threshold - BURST_BONUS, 0.90)
    pairs = list(zip(*(x.tolist() for x in _candidates(emb, floor))))
    for s, a, b in pairs:
        if s >= 0.90 and root[a] != root[b] and matcher.same_pixels(a, b):
            merge(a, b, False)
    for s, a, b in pairs:
        ra, rb = root[a], root[b]
        pa, pb = photos[a], photos[b]
        # Hai ảnh chụp màn hình khác nhau vẫn "giống" vì chung giao diện: chỉ nhận bản sao thật.
        if ra == rb or pa.graphic or pb.graphic:
            continue
        burst = pa.taken is not None and pb.taken is not None and abs(pa.taken - pb.taken) <= BURST_SECONDS
        if s < threshold - (BURST_BONUS if burst else 0):
            continue
        # Mọi cặp trong nhóm mới đều phải đủ giống, để A~B~C~D không kéo A và D về một nhóm.
        if (emb[members[ra]] @ emb[members[rb]].T).min() < threshold - LINK_SLACK:
            continue
        # Người cử động nên hình học có thể lệch; còn cảnh vật, giấy tờ thì phải khớp ORB,
        # nếu không các trang tài liệu chụp liên tiếp sẽ bị gom làm một.
        people = pa.faces and pb.faces and (burst or s >= PEOPLE_SURE)
        if people or matcher.same_scene(a, b):
            merge(a, b, True)

    return [{"kind": "similar" if r in similar else "copy", "members": sorted(m)}
            for r, m in sorted(members.items(), key=lambda kv: min(kv[1])) if len(m) > 1]
