"""Chấm điểm các ảnh trong cùng một nhóm và chọn ảnh nên giữ."""
import math
import re
from dataclasses import replace
from pathlib import Path

WEIGHTS_FACES = {"sharp": .32, "eyes": .26, "smile": .07, "aesthetic": .15, "exposure": .10, "resolution": .10}
WEIGHTS_SCENE = {"sharp": .46, "aesthetic": .28, "exposure": .14, "resolution": .12}
BLINK_CLOSED = 0.5
COPY_NAME = re.compile(r"(\(\d+\)|copy|bản sao|- sao chép)", re.I)


def _clip(x):
    return max(0.0, min(1.0, x))


def _relative(value, best, octaves):
    """1 nếu bằng ảnh tốt nhất nhóm, 0 nếu kém hơn 2^octaves lần."""
    return _clip(1 + math.log2((value + 1e-6) / (best + 1e-6)) / octaves)


def _original_first(p):
    """Trong các bản sao: ưu tiên nhiều điểm ảnh, còn EXIF, ít nén, tên gốc.

    HEIC thường là file gốc của điện thoại và nén gọn hơn JPG, nên không so bằng dung lượng.
    """
    heic = Path(p.path).suffix.lower() in (".heic", ".heif")
    return (-p.pixels, not p.camera, p.taken is None, not heic, -p.size,
            bool(COPY_NAME.search(Path(p.path).name)), len(p.path), p.path)


def _eyes(p):
    opened = [_clip((0.6 - f["blink"]) / 0.35) for f in p.main if f["blink"] is not None]
    return (min(opened) + sum(opened) / len(opened)) / 2 if opened else None


def _smile(p):
    smiles = [f["smile"] for f in p.main if f["smile"] is not None]
    return sum(smiles) / len(smiles) if smiles else None


def _face_sharp(p):
    return sum(f["sharp"] for f in p.main) / len(p.main) if p.main else None


def rank(photos, kind):
    """Trả về [{"index", "score", "reasons"}] từ tốt nhất đến kém nhất."""
    best_pixels = max(p.pixels for p in photos)
    if kind == "copy":
        order = sorted(range(len(photos)), key=lambda i: _original_first(photos[i]))
        top = photos[order[0]]
        out = []
        for n, i in enumerate(order):
            p = photos[i]
            if n == 0:
                why = ["Bản gốc/chất lượng cao nhất"]
            elif p.sha == top.sha:
                why = ["Giống hệt từng byte"]
            elif p.pixels < best_pixels:
                why = [f"Bản thu nhỏ {p.width}×{p.height}"]
            else:
                why = ["Bản lưu lại của cùng bức ảnh"]
            out.append({"index": i, "score": round(100 * math.sqrt(p.pixels / best_pixels)), "reasons": why})
        return out

    # Trong nhóm có người đã đặt tên thì chỉ xét mặt của họ; ảnh không thấy họ coi như thiếu mặt.
    if any(p.focus is not None for p in photos):
        photos = [p if p.focus is not None else replace(p, focus=[]) for p in photos]
    with_faces = sum(bool(p.main) for p in photos) * 2 >= len(photos)
    weights = WEIGHTS_FACES if with_faces else WEIGHTS_SCENE
    max_faces = max(len(p.main) for p in photos)
    best_sharp = max(p.sharpness for p in photos)
    best_face = max((_face_sharp(p) or 0) for p in photos)
    mean_aes = sum(p.aesthetic for p in photos) / len(photos)

    rows = []
    for i, p in enumerate(photos):
        part = {
            "sharp": _relative(p.sharpness, best_sharp, 3.5),
            "aesthetic": _clip(0.5 + (p.aesthetic - mean_aes) / 1.5),
            "exposure": p.exposure,
            "resolution": _relative(p.pixels, best_pixels, 4),
        }
        if with_faces:
            fs = _face_sharp(p)
            part["sharp"] = 0.4 * part["sharp"] + 0.6 * (_relative(fs, best_face, 3.5) if fs is not None else 0)
            eyes, smile = _eyes(p), _smile(p)
            # Không đo được thì cho điểm giữa, không thưởng cũng không phạt.
            missing = 1 if not p.main else 0
            part["eyes"] = eyes if eyes is not None else (0.0 if missing else 0.6)
            part["smile"] = smile if smile is not None else 0.4
            part["eyes"] *= 0.7 + 0.3 * len(p.main) / max_faces
        rows.append({"index": i, "part": part, "score": 100 * sum(weights[k] * part[k] for k in weights)})

    # Điểm sát nhau (dưới 1 điểm) thì bản gốc thắng.
    rows.sort(key=lambda r: (-round(r["score"]), _original_first(photos[r["index"]])))
    for n, r in enumerate(rows):
        r["reasons"] = _reasons(photos[r["index"]], r.pop("part"), rows, n == 0, photos, with_faces)
        r["score"] = round(r["score"])
    return rows


def _reasons(p, part, rows, is_best, photos, with_faces):
    good, bad = [], []
    if with_faces:
        blinks = [f["blink"] for f in p.main if f["blink"] is not None]
        closed = sum(b >= BLINK_CLOSED for b in blinks)
        if closed:
            bad.append("Nhắm mắt" if len(p.main) == 1 else f"{closed}/{len(p.main)} người nhắm mắt")
        elif blinks and len(blinks) == len(p.main):
            good.append("Mắt mở")
        if (_smile(p) or 0) > 0.5:
            good.append("Đang cười")
        if len(p.main) < max(len(q.main) for q in photos):
            bad.append("Thiếu/khuất mặt")
    if part["sharp"] >= 0.93:
        good.append("Nét")
    elif part["sharp"] < 0.65:
        bad.append("Mờ hơn")
    if part["exposure"] < 0.55:
        bad.append("Sáng tối kém")
    if part["resolution"] < 0.8:
        bad.append("Độ phân giải thấp hơn")
    if p.aesthetic == max(q.aesthetic for q in photos):
        good.append("Bố cục đẹp nhất")
    if is_best:
        return (good + bad) or ["Điểm tổng cao nhất"]
    return (bad or ["Điểm tổng thấp hơn"]) + good
