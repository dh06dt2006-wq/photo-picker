"""Chạy: python -m pytest  (cần model đã tải; không có thì các test AI được bỏ qua)."""
import json
import os
import shutil
import threading
import time
import urllib.error
import urllib.request

import cv2
import numpy as np
import pytest
from PIL import Image, ImageDraw

from photopicker import actions, models
from photopicker.analyze import Analyzer, Cache, Photo, find_photos
from photopicker.group import LEVELS, group_photos
from photopicker.score import rank
from photopicker.server import App, build_groups, make_server

needs_models = pytest.mark.skipif(
    not all((models.MODEL_DIR / m).exists() for m in models.MODELS), reason="chưa tải model")


def scene(seed, size=(1200, 900)):
    """Một khung cảnh giả có hình khối, vân và nhiễu hạt như ảnh thật."""
    rng = np.random.default_rng(seed)
    w, h = size
    img = np.full((h, w, 3), rng.integers(60, 200, 3), np.uint8)
    for _ in range(70):
        c = tuple(int(v) for v in rng.integers(0, 255, 3))
        x, y, r = int(rng.integers(0, w)), int(rng.integers(0, h)), int(rng.integers(15, 130))
        if rng.random() < .5:
            cv2.circle(img, (x, y), r, c, -1)
        else:
            cv2.rectangle(img, (x, y), (x + r, y + int(r * rng.uniform(.4, 2))), c, -1)
    return np.clip(img + rng.normal(0, 5, img.shape), 0, 255).astype(np.uint8)


def save(path, arr, when=None, quality=93):
    im = Image.fromarray(arr)
    exif = Image.Exif()
    if when:
        exif[0x010F] = "TestCam"
        exif.get_ifd(0x8769)[0x9003] = when
    im.save(path, quality=quality, exif=exif)


def text_page(seed, noise):
    rng = np.random.default_rng(seed)
    im = Image.new("RGB", (900, 1200), "white")
    d = ImageDraw.Draw(im)
    for line in range(34):
        d.text((60, 50 + line * 32), " ".join("".join(chr(97 + c) for c in rng.integers(0, 26, rng.integers(2, 9)))
                                              for _ in range(9)), fill="black", font_size=20)
    a = np.asarray(im).astype(float)
    return np.clip(a * .9 + rng.normal(0, 5, a.shape), 0, 255).astype(np.uint8) if noise else np.asarray(im)


@pytest.fixture(scope="session")
def analyzer():
    return Analyzer()


@pytest.fixture
def cache(tmp_path):
    c = Cache(tmp_path / "dem" / "cache.sqlite")
    yield c
    c.close()


@pytest.fixture
def run(analyzer, cache):
    def go(folder, level="vua"):
        photos, errors = analyzer.run(str(folder), cache)
        go.raw = group_photos(photos, cache.thumb, LEVELS[level])
        return photos, errors, [({os.path.basename(photos[i].path) for i in g["members"]}, g["kind"]) for g in go.raw]
    return go


@pytest.fixture
def album(tmp_path):
    d = tmp_path / "album"
    d.mkdir()
    return d


@needs_models
def test_copies_found_and_original_kept(run, album):
    a = scene(1)
    save(album / "IMG_1.jpg", a, "2024:05:01 10:00:00")
    shutil.copy(album / "IMG_1.jpg", album / "IMG_1 (1).jpg")
    save(album / "zalo.jpg", cv2.resize(a, (600, 450), interpolation=cv2.INTER_AREA), quality=60)
    save(album / "khac.jpg", scene(2))
    photos, _, groups = run(album)
    assert groups == [({"IMG_1.jpg", "IMG_1 (1).jpg", "zalo.jpg"}, "copy")]
    members = [p for p in photos if not p.path.endswith("khac.jpg")]
    assert members[rank(members, "copy")[0]["index"]].path.endswith("IMG_1.jpg")


def test_heic_original_beats_bigger_jpg_export():
    size = dict(mtime_ns=0, width=100, height=80)
    photos = [Photo("a/IMG_9.jpg", 900, **size), Photo("a/IMG_9.HEIC", 500, **size)]
    assert rank(photos, "copy")[0]["index"] == 1


@needs_models
def test_burst_keeps_the_sharp_one(run, album):
    big = scene(3, (1400, 1100))
    save(album / "net.jpg", big[60:960, 60:1260], "2024:05:01 10:00:02")
    save(album / "rung.jpg", cv2.GaussianBlur(big[90:990, 100:1300], (0, 0), 3), "2024:05:01 10:00:01")
    photos, _, groups = run(album)
    assert groups == [({"net.jpg", "rung.jpg"}, "similar")]
    best = rank(photos, "similar")
    assert photos[best[0]["index"]].path.endswith("net.jpg")
    assert "Mờ hơn" in best[1]["reasons"]


@needs_models
def test_rotated_and_mirrored_copies_are_left_to_the_user(run, album):
    a = scene(4)
    save(album / "a.jpg", a)
    save(album / "xoay.jpg", np.rot90(a))
    save(album / "guong.jpg", a[:, ::-1])
    save(album / "khac.jpg", scene(5))
    assert run(album)[2] == [({"a.jpg", "xoay.jpg", "guong.jpg"}, "copy")]
    assert run.raw[0]["unsure"]


@needs_models
def test_different_document_pages_stay_apart(run, album):
    for i in range(4):
        save(album / f"trang{i}.jpg", text_page(i, True), f"2024:05:01 10:00:0{i}")
    assert run(album, "rong")[2] == []


@needs_models
def test_screenshots_differing_in_one_line_stay_apart(run, album):
    a = text_page(9, False).copy()
    b = a.copy()
    b[370:400, 60:800] = 255
    Image.fromarray(a).save(album / "a.png")
    Image.fromarray(b).save(album / "b.png")
    assert run(album, "rong")[2] == []
    Image.fromarray(a).resize((450, 600)).save(album / "a_nho.png")
    assert run(album)[2] == [({"a.png", "a_nho.png"}, "copy")]


@needs_models
def test_broken_file_reported_and_cache_reused(run, album, analyzer, cache, monkeypatch):
    save(album / "ok.jpg", scene(5))
    (album / "hong.jpg").write_bytes(b"not an image")
    photos, errors, _ = run(album)
    assert len(photos) == 1 and errors[0][0].endswith("hong.jpg")
    monkeypatch.setattr(analyzer, "clip", None)  # chạm tới CLIP lần nữa là lỗi
    again, _, _ = run(album)
    assert np.array_equal(again[0].embedding, photos[0].embedding) and again[0].tiny == photos[0].tiny
    assert cache.thumb(again[0])[:2] == b"\xff\xd8"


def test_scan_skips_foreign_libraries(album):
    for d in ("Photos.photoslibrary/originals", actions.TRASH_NAME, ".an", "du lich"):
        (album / d).mkdir(parents=True)
        save(album / d / "x.jpg", np.zeros((20, 20, 3), np.uint8))
    os.link(album / "du lich/x.jpg", album / "du lich/y.jpg")
    assert [os.path.relpath(p.path, album) for p in find_photos(album)] == [os.path.join("du lich", "x.jpg")]


def _files(d):
    return {p.relative_to(d).as_posix(): p.read_bytes() for p in d.rglob("*") if p.is_file()}


@pytest.fixture
def pair(album):
    (album / "di choi").mkdir()
    save(album / "giu.jpg", scene(1, (60, 40)))
    save(album / "di choi/loai.jpg", scene(2, (60, 40)))
    (album / "di choi/loai.MOV").write_bytes(b"live")
    (album / "di choi/loai.txt").write_bytes(b"ghi chu")
    by = {os.path.basename(p.path): p for p in find_photos(album)}
    return by["giu.jpg"], by["loai.jpg"]


def test_move_and_undo_round_trip(album, pair):
    before = _files(album)
    done = actions.move_rejected(album, [([pair[0]], [pair[1]])])
    assert len(done["moved"]) == 2 and not done["skipped"]
    assert not (album / "di choi/loai.jpg").exists() and not (album / "di choi/loai.MOV").exists()
    assert (album / "di choi/loai.txt").exists()
    assert len(actions.undo(album, done["session"])["restored"]) == 2
    assert _files(album) == before and not (album / actions.TRASH_NAME).exists()


def test_undo_never_overwrites(album, pair):
    done = actions.move_rejected(album, [([pair[0]], [pair[1]])])
    (album / "di choi/loai.jpg").write_bytes(b"moi")
    result = actions.undo(album, done["session"])
    assert len(result["skipped"]) == 1 and (album / "di choi/loai.jpg").read_bytes() == b"moi"
    assert (album / actions.TRASH_NAME / done["session"] / "di choi/loai.jpg").exists()


def test_nothing_moves_when_kept_photo_is_gone(album, pair):
    (album / "giu.jpg").unlink()
    done = actions.move_rejected(album, [([pair[0]], [pair[1]])])
    assert done["session"] is None and len(done["skipped"]) == 1 and (album / "di choi/loai.jpg").exists()
    with pytest.raises(ValueError):
        actions.move_rejected(album, [([], [pair[1]])])


def test_companion_stays_with_remaining_photo(album):
    for n in ("A.jpg", "A.heic", "A.mov"):
        (album / n).write_bytes(b"x")
    assert actions.companions(album / "A.jpg") == []
    assert [p.name for p in actions.companions(album / "A.jpg", {str(album / "A.heic")})] == ["A.mov"]


