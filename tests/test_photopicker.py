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
from photopicker.analyze import Analyzer, Photo, find_photos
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
def run(analyzer, tmp_path):
    def go(folder, level="vua"):
        photos, errors = analyzer.run(str(folder), cache_path=tmp_path / "cache.sqlite")
        groups = group_photos(photos, LEVELS[level])
        return photos, errors, [({os.path.basename(photos[i].path) for i in g["members"]}, g["kind"]) for g in groups]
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
def test_broken_file_reported_and_cache_reused(run, album, analyzer, monkeypatch):
    save(album / "ok.jpg", scene(5))
    (album / "hong.jpg").write_bytes(b"not an image")
    photos, errors, _ = run(album)
    assert len(photos) == 1 and errors[0][0].endswith("hong.jpg")
    monkeypatch.setattr(analyzer, "clip", None)  # chạm tới CLIP lần nữa là lỗi
    again, _, _ = run(album)
    assert np.array_equal(again[0].embedding, photos[0].embedding) and again[0].thumb == photos[0].thumb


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


def _call(url, path, token, body=None, host=None):
    req = urllib.request.Request(url + path, json.dumps(body).encode() if body is not None else None,
                                 {"X-Token": token, **({"Host": host} if host else {})})
    with urllib.request.build_opener(urllib.request.ProxyHandler({})).open(req) as r:
        return r.read()


@pytest.fixture
def web():
    app = App()
    server, full = make_server(app)
    threading.Thread(target=server.serve_forever, daemon=True).start()
    base, token = full.split("/?t=")
    yield app, base, token
    server.shutdown()
    server.server_close()


def test_server_rejects_strangers(web):
    _, base, token = web
    assert b"<html" in _call(base, "/", token)
    for args in (("/", "sai"), ("/api/state", ""), ("/api/state", token, None, "evil.example")):
        with pytest.raises(urllib.error.HTTPError) as e:
            _call(base, *args)
        assert e.value.code == 403


@needs_models
def test_web_flow(web, album, analyzer, tmp_path, monkeypatch):
    monkeypatch.setattr("photopicker.analyze.HOME", tmp_path)
    app, base, token = web
    app.analyzer = analyzer
    save(album / "a.jpg", scene(1))
    shutil.copy(album / "a.jpg", album / "b.jpg")
    before = _files(album)
    _call(base, "/api/scan", token, {"folder": str(album), "level": "vua"})
    for _ in range(300):
        if json.loads(_call(base, "/api/state", token))["status"]["phase"] != "scan":
            break
        time.sleep(.1)
    res = json.loads(_call(base, "/api/results", token))
    ids = [p["id"] for p in res["groups"][0]["photos"]]
    assert _call(base, f"/thumb?id={ids[0]}&v={res['version']}", token)[:2] == b"\xff\xd8"
    with pytest.raises(urllib.error.HTTPError):
        _call(base, "/api/apply", token, {"version": res["version"], "keep": [[]]})
    assert _files(album) == before
    done = json.loads(_call(base, "/api/apply", token, {"version": res["version"], "keep": [[ids[0]]]}))
    assert len(done["moved"]) == 1 and not (album / "b.jpg").exists()
    _call(base, "/api/undo", token, {"session": done["session"]})
    assert _files(album) == before


@needs_models
def test_build_groups_ids_point_at_photos(analyzer, album, tmp_path):
    save(album / "0.jpg", scene(8))
    save(album / "1.jpg", scene(1))
    shutil.copy(album / "1.jpg", album / "2.jpg")
    photos, _ = analyzer.run(str(album), cache_path=tmp_path / "c.sqlite")
    g, = build_groups(photos, "vua")
    assert sorted(r["id"] for r in g["ranking"]) == [1, 2]
