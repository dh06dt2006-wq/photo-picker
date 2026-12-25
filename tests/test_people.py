"""Nhận diện người. Vân mặt trong test là số tự tạo; repo không chứa ảnh của người thật nào."""
import os
import sqlite3
import sys
from pathlib import Path
from types import SimpleNamespace

import cv2
import numpy as np
import pytest

from photopicker import models
from photopicker.people import ASK, JOIN, PeopleStore, Recognizer, cluster
from photopicker.score import rank
from photopicker.server import set_focus
from test_app import ready, web  # noqa: F401
from test_photopicker import album, analyzer, needs_models, save, scene  # noqa: F401

RNG = np.random.default_rng(5)
FACES = np.linalg.qr(RNG.normal(size=(128, 128)))[0].astype(np.float32)  # 128 "người" vuông góc nhau


def vec(person, mix=None, amount=0.0, noise=.03):
    v = FACES[person] + RNG.normal(size=128) * noise
    if mix is not None:
        v = v + FACES[mix] * amount
    return (v / np.linalg.norm(v)).astype(np.float32)


def run(vecs, photo=None, good=None, quality=None, **more):
    n = len(vecs)
    return cluster(np.array(vecs), photo or list(range(n)), good or [True] * n, quality or [1.0] * n, **more)


def sets(groups):
    return sorted(sorted(m) for _, m in groups)


def test_people_are_separated():
    groups, loose, ask = run([vec(p) for p in (0, 1, 2) for _ in range(5)])
    assert sets(groups) == [[0, 1, 2, 3, 4], [5, 6, 7, 8, 9], [10, 11, 12, 13, 14]]
    assert not loose and not ask


def test_one_lookalike_photo_does_not_glue_two_people():
    # Mặt cuối giống cả hai người; nối theo từng cặp thì tất cả sẽ dính làm một.
    bridge = vec(0, mix=1, amount=1.0, noise=0)
    vecs = [vec(0) for _ in range(6)] + [vec(1) for _ in range(6)] + [bridge]
    assert min(float(bridge @ vecs[0]), float(bridge @ vecs[6])) > JOIN
    groups, _, _ = run(vecs)
    assert not any({0, 6} <= set(m) for _, m in groups)


def test_two_faces_in_one_photo_are_two_people():
    groups, _, _ = run([vec(0), vec(0)], photo=["a", "a"])
    assert sets(groups) == [[0], [1]]


def test_poor_faces_never_found_a_person():
    groups, loose, _ = run([vec(0), vec(0), vec(0), vec(3)], good=[True, True, False, False])
    assert sets(groups) == [[0, 1, 2]] and loose == [3]


def test_unsure_pair_is_asked_until_told_apart():
    a, b = [vec(0) for _ in range(3)], [vec(1, mix=0, amount=.44, noise=.01) for _ in range(3)]
    assert ASK < float(np.mean(np.array(a) @ np.array(b).T)) < JOIN
    groups, _, ask = run(a + b)
    assert len(groups) == 2 and len(ask) == 1
    fixed = {0: 10, 1: 10, 2: 10, 3: 11, 4: 11, 5: 11}
    assert run(a + b, fixed=fixed)[2] and not run(a + b, fixed=fixed, apart=[(10, 11)])[2]


def test_user_decisions_win():
    same = [vec(0) for _ in range(4)]
    assert sets(run(same, fixed={0: 1, 1: 1, 2: 2, 3: 2})[0]) == [[0, 1], [2, 3]]
    assert run([vec(0), vec(1)], fixed={0: 7, 1: 7})[0] == [(7, [0, 1])]
    groups, _, _ = run(same, fixed={0: 1, 1: 1}, banned={(3, 1)})
    assert not any(p == 1 and 3 in m for p, m in groups)


def test_result_does_not_depend_on_photo_order():
    vecs = [vec(p) for p in range(8) for _ in range(6)]
    q = RNG.random(len(vecs)).tolist()
    order = RNG.permutation(len(vecs)).tolist()
    first = sets(run(vecs, quality=q)[0])
    again = run([vecs[i] for i in order], quality=[q[i] for i in order])[0]
    assert first == sorted(sorted(order[i] for i in m) for _, m in again)


def test_no_faces():
    assert cluster(np.zeros((0, 128), np.float32), [], [], []) == ([], [], [])


# ---- Lưu trữ

class Fake:
    """Đọc tên ảnh để biết trong đó có ai."""

    def __init__(self, cast):
        self.cast, self.calls = cast, 0

    def add(self, store, photos):
        with store.db:
            for p in photos:
                store.db.execute("INSERT OR IGNORE INTO photos VALUES (?)", (p.sha,))
                for person in self.cast.get(Path(p.path).name, []):
                    store.db.execute("INSERT INTO faces (sha, box, good, quality, vec, thumb) VALUES (?,?,1,1,?,?)",
                                     (p.sha, "[10, 10, 50, 50]", vec(person).tobytes(), b"jpg"))


@pytest.fixture
def store(tmp_path):
    s = PeopleStore(tmp_path / "nguoi" / "p.sqlite")
    s.enable()
    yield s
    s.close()


def fill(store, cast):
    photos = [SimpleNamespace(path=name, sha=name) for name in cast]
    Fake(cast).add(store, photos)
    return set(cast)


def test_off_until_asked_and_erased_completely(tmp_path):
    path = tmp_path / "p.sqlite"
    s = PeopleStore(path)
    assert not s.enabled and not path.exists()
    s.enable()
    shas = fill(s, {"a": [0], "b": [0]})
    s.rename(s.confirm(None, [1, 2]), "Bà Ngoại")
    assert s.group(shas)["people"][0]["name"] == "Bà Ngoại"
    if os.name != "nt":
        assert path.stat().st_mode & 0o077 == 0
    s.erase()
    assert not s.enabled and not list(tmp_path.iterdir())
    assert not PeopleStore(path).enabled
    with pytest.raises(ValueError):
        s.thumb(1)


def test_names_survive_restart_and_new_photos(store):
    shas = fill(store, {"a": [0], "b": [0], "c": [1]})
    store.rename(store.confirm(None, [1, 2]), "An")
    shas |= fill(store, {"d": [0], "e": [1]})
    store.close()
    again = PeopleStore(store.path)
    found = again.group(shas)
    named = [p for p in found["people"] if p["name"] == "An"]
    assert len(named) == 1 and {found["sha"][f] for f in named[0]["faces"]} == {"a", "b", "d"}
    again.close()


def test_merge_remove_hide(store):
    shas = fill(store, {"a": [0], "b": [0], "c": [1], "d": [1]})
    an, binh = store.confirm(None, [1, 2]), store.confirm(None, [3, 4])
    store.rename(binh, "Bình")
    store.remove(an, 3)
    store.merge(an, binh)  # gộp sau khi đã gỡ: lần quyết định cuối thắng
    people = store.group(shas)["people"]
    assert [(p["name"], sorted(p["faces"])) for p in people] == [("Bình", [1, 2, 3, 4])]
    store.remove(an, 4)
    store.hide(an, True)
    first = next(p for p in store.group(shas)["people"] if p["person"] == an)
    assert sorted(first["faces"]) == [1, 2, 3] and first["hidden"]


def test_each_photo_is_read_once(store, tmp_path):
    save(tmp_path / "a.jpg", scene(1))
    calls = []
    photo = SimpleNamespace(path=str(tmp_path / "a.jpg"), sha="a")
    gone = SimpleNamespace(path=str(tmp_path / "khong_co.jpg"), sha="b")
    for _ in range(2):
        store.index([photo, photo, gone], lambda rgb: calls.append(1) or [])
    assert len(calls) == 1
    assert store._all("SELECT sha FROM photos") == [("a",)]  # ảnh không đọc được thì lần sau thử lại


def test_broken_model_is_reported(store, tmp_path):
    save(tmp_path / "a.jpg", scene(1))

    def broken(rgb):
        raise RuntimeError("model hỏng")
    with pytest.raises(RuntimeError):
        store.index([SimpleNamespace(path=str(tmp_path / "a.jpg"), sha="a")], broken)
    assert store._all("SELECT sha FROM photos") == []


# ---- Chấm điểm theo người đã đặt tên

def test_named_person_decides_the_best_photo():
    from photopicker.analyze import Photo

    def photo(sha, blink_named, blink_other):
        def face(x, blink):
            return {"box": [x, 0, x + 100, 100], "blink": blink, "smile": .5, "sharp": 100.0}
        return Photo(sha, 1, 0, sha=sha, width=1000, height=800, sharpness=100.0, exposure=1.0, aesthetic=5.0,
                     faces=[face(0, blink_named), face(500, blink_other)], embedding=np.ones(4, np.float32) / 2)
    photos = [photo("a", .95, .02), photo("b", .02, .95)]
    people = {"people": [{"name": "Con", "hidden": False, "faces": [1, 2]}],
              "sha": {1: "a", 2: "b"}, "box": {1: [0, 0, 100, 100], 2: [0, 0, 100, 100]}}
    set_focus(photos, people)
    assert rank(photos, "similar")[0]["index"] == 1
    people["people"][0]["faces"] = [1, 2]
    people["box"] = {1: [500, 0, 100, 100], 2: [500, 0, 100, 100]}
    set_focus(photos, people)
    assert rank(photos, "similar")[0]["index"] == 0


# ---- Qua giao diện web

@needs_models
def test_people_screen(ready, album, tmp_path, monkeypatch):  # noqa: F811
    monkeypatch.setattr("photopicker.server.ensure_models", lambda *a, **k: None)
    store = ready.app.store = PeopleStore(tmp_path / "p.sqlite")
    save(album / "a.jpg", scene(1))
    save(album / "b.jpg", cv2.resize(scene(1), None, fx=.6, fy=.6))
    ready.scan(album)
    assert ready("/api/people") == {"enabled": False}
    assert ready.status("/face?id=1") == 400
    assert ready("/api/people", {"action": "enable"}) == {"enabled": True, "people": None}

    ids = [r["id"] for r in ready.app.groups[0]["ranking"]][:2]
    cast = {Path(ready.app.photos[i].path).name: [0] for i in ids}
    monkeypatch.setattr(store, "index", lambda photos, *a: store._all("SELECT 1 FROM faces") or Fake(cast).add(store, photos))
    ready.scan(album)
    view = ready("/api/people")
    assert [p["count"] for p in view["people"]] == [2]
    rev, index = view["revision"], view["people"][0]["index"]
    assert ready.raw(f"/face?id={view['people'][0]['cover']}") == b"jpg"
    named = ready("/api/people", {"action": "name", "revision": rev, "index": index, "name": "  <b>Bà</b>\n Nội "})
    assert named["people"][0]["name"] == "<b>Bà</b> Nội"
    assert ready.status("/api/people", {"action": "name", "revision": rev, "index": index, "name": "x"}) == 400

    results = ready("/api/results")
    (who, name), = results["names"]
    assert name == "<b>Bà</b> Nội"
    assert sum(who in p["who"] for g in results["groups"] for p in g["photos"]) >= 2
    assert "Nội" not in ready.raw("/api/export").decode()

    rev, index = named["revision"], named["people"][0]["index"]
    detail = ready(f"/api/person?revision={rev}&index={index}")["faces"]
    assert len(detail) == 2 and all(set(f) == {"face", "photo", "file"} for f in detail)
    after = ready("/api/people", {"action": "remove", "revision": rev, "index": index, "face": detail[0]["face"]})
    assert after["people"][0]["count"] == 1
    for bad in ({"action": "xoa"}, {"action": "merge", "other": index}, {"action": "merge", "other": 999},
                {"action": "remove", "face": 999}):
        assert ready.status("/api/people", {"revision": after["revision"], "index": index, **bad}) == 400

    assert ready("/api/people", {"action": "disable"}) == {"enabled": False}
    assert not store.path.exists() and ready("/api/results")["names"] == []


@pytest.mark.parametrize("path", ["/api/people", "/api/person?revision=1&index=0", "/face?id=1"])
def test_people_need_the_token(web, path):  # noqa: F811
    assert web.status(path) == 403
    assert web.status("/api/people", {"action": "disable"}) == 403


# ---- Model thật

needs_people = pytest.mark.skipif(
    not all((models.MODEL_DIR / m).exists() for m in models.PEOPLE_MODELS), reason="chưa tải model nhận diện người")


@needs_people
def test_models_open_from_folder_with_accents(tmp_path, monkeypatch):
    folder = tmp_path / "Người dùng Đạt"
    folder.mkdir()
    for name in ("yunet.onnx", "sface.onnx"):
        (folder / name).write_bytes((models.MODEL_DIR / name).read_bytes())
    monkeypatch.setattr(models, "MODEL_DIR", folder)
    assert Recognizer()(scene(3)) == []


@needs_people
@pytest.mark.skipif(not os.environ.get("SAMPLES"), reason="cần ảnh mẫu, xem ios/samples.sh")
def test_real_faces():
    """Cùng một người khi ảnh bị thu nhỏ, tối đi, nén lại; khác người thì tách ra."""
    look, vecs, who = Recognizer(), [], []
    for path in sorted(Path(os.environ["SAMPLES"]).glob("*.jpg")):
        rgb = cv2.cvtColor(cv2.imdecode(np.fromfile(path, np.uint8), 1), cv2.COLOR_BGR2RGB)
        faces = [f for f in look(rgb) if f["good"]]
        if len(faces) != 1:
            continue
        for change in (lambda a: a, lambda a: (a * .6).astype(np.uint8), lambda a: cv2.resize(a, None, fx=.7, fy=.7)):
            again = [f for f in look(change(rgb)) if f["good"]]
            if again:
                vecs.append(again[0]["vec"])
                who.append(path.name)
    assert len(vecs) >= 3
    groups, _, _ = run(vecs)
    for name in set(who):
        assert len({n for n, (_, m) in enumerate(groups) if any(who[i] == name for i in m)}) == 1
