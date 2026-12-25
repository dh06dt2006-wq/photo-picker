"""Luồng web, bảo mật và độ bền."""
import hashlib
import http.server
import json
import os
import shutil
import socket
import sqlite3
import stat
import subprocess
import sys
import threading
import time
import urllib.error
import urllib.request
from pathlib import Path

import numpy as np
import pytest
from PIL import Image
from test_photopicker import _files, analyzer, album, needs_models, pair, save, scene  # noqa: F401

from photopicker import actions, models, netguard
from photopicker import analyze as analyze_module
from photopicker.__main__ import clean
from photopicker.analyze import Cache, Photo, open_image
from photopicker.server import App, make_server

sys.path.insert(0, str(Path(__file__).parent.parent / "tools"))
from danh_gia import evaluate  # noqa: E402


class Client:
    def __init__(self, link):
        self.base, self.code = link.split("/#")
        self.port = self.base.rsplit(":", 1)[1]
        self.token = ""

    def raw(self, path, body=None, **headers):
        head = {"X-Token": self.token, "Content-Type": "application/json", **headers}
        req = urllib.request.Request(self.base + path, None if body is None else json.dumps(body).encode(), head)
        with urllib.request.build_opener(urllib.request.ProxyHandler({})).open(req) as r:
            self.headers = r.headers
            return r.read()

    def __call__(self, path, body=None, **headers):
        return json.loads(self.raw(path, body, **headers))

    def status(self, path, body=None, **headers):
        try:
            self.raw(path, body, **headers)
            return 200
        except urllib.error.HTTPError as e:
            return e.code

    def login(self):
        self.token = self("/api/login", {"code": self.code})["token"]
        return self

    def scan(self, folder, level="vua"):
        self("/api/scan", {"folder": str(folder), "level": level})
        return self.wait()

    def wait(self):
        for _ in range(600):
            state = self("/api/state")
            if state["status"]["phase"] != "scan":
                return state
            time.sleep(.05)
        raise AssertionError("quét quá lâu")


@pytest.fixture
def web(tmp_path):
    app, links = App(), []
    app.cache = Cache(tmp_path / "dem" / "c.sqlite")
    server, link = make_server(app, announce=links.append)
    threading.Thread(target=server.serve_forever, daemon=True).start()
    client = Client(link)
    client.app, client.links = app, links
    yield client
    server.shutdown()
    server.server_close()
    app.cache.close()


@pytest.fixture
def ready(web, request):
    web.app.analyzer = request.getfixturevalue("analyzer")
    return web.login()


# ---- Bảo mật của máy chủ cục bộ

def test_only_listens_on_this_machine(web):
    other = "127.0.0.2"  # địa chỉ khác của cùng máy: nếu nghe trên 0.0.0.0 thì sẽ kết nối được
    with socket.socket() as s:
        s.settimeout(1)
        assert s.connect_ex((other, int(web.port))) != 0


def test_link_works_only_once(web):
    web.login()
    assert web.status("/api/state") == 200
    assert web.status("/api/login", {"code": web.code}) == 403
    assert web.status("/api/login", {"code": None}) == 403
    fresh = Client(web.links[0]).login()
    assert fresh.status("/api/state") == 200


PRIVATE = ["/api/state", "/api/results", "/api/export", "/api/dirs?path=/", "/thumb?id=0&v=0", "/full?id=0&v=0"]
COMMANDS = ["/api/scan", "/api/stop", "/api/choose", "/api/apply", "/api/undo"]


@pytest.mark.parametrize("path", PRIVATE + COMMANDS)
def test_everything_needs_the_token(web, path):
    body = {} if path in COMMANDS else None
    assert web.status(path, body) == 403
    web.token = "sai"
    assert web.status(path, body) == 403
    assert web.status(path + ("&" if "?" in path else "?") + "t=" + web.code, body) == 403


def test_other_websites_cannot_use_a_stolen_session(web):
    web.login()
    assert web.status("/api/state", Host="evil.example") == 403                     # DNS rebinding
    assert web.status("/", Host="evil.example") == 403
    assert web.status("/api/stop", {}, Origin="https://evil.example") == 403        # CSRF
    assert web.status("/api/stop", {}, **{"Sec-Fetch-Site": "cross-site"}) == 403
    assert web.status("/api/stop", {}, **{"Content-Type": "text/plain"}) == 403
    assert web.status("/api/stop", {}, Origin=web.base) == 200


def test_page_holds_no_secret_and_is_locked_down(web):
    page = web.raw("/").decode()
    assert web.code not in page and "http://" not in page and "https://" not in page
    csp = web.headers["Content-Security-Policy"]
    assert "default-src 'none'" in csp and "connect-src 'self'" in csp and "frame-ancestors 'none'" in csp
    assert web.headers["X-Frame-Options"] == "DENY" and web.headers["Referrer-Policy"] == "no-referrer"
    assert "Access-Control-Allow-Origin" not in web.headers
    assert ".innerHTML" not in page and "insertAdjacentHTML" not in page  # tên file độc không thành mã HTML


def test_bad_requests_do_not_break_the_server(web):
    web.login()
    for path, body in (("/api/scan", {}), ("/api/scan", []), ("/api/apply", {"version": 0, "keep": 5}),
                       ("/api/choose", {"version": 0, "group": "x", "keep": 1}), ("/api/undo", {"session": "../.."})):
        assert web.status(path, body) == 400
    assert web.status("/full?id=../../etc/passwd&v=0") == 400
    assert web.status("/../../etc/passwd") == 404
    with socket.create_connection(("127.0.0.1", int(web.port))) as s:
        s.sendall(f"POST /api/login HTTP/1.1\r\nHost: 127.0.0.1:{web.port}\r\nContent-Type: application/json\r\n"
                  "Content-Length: 999999999\r\n\r\n".encode())
        assert b" 403 " in s.recv(100)  # không ngồi đọc dữ liệu khổng lồ
    assert web.status("/api/state") == 200


# ---- Không gửi gì ra ngoài

def test_outside_connections_are_blocked():
    for go in (lambda: socket.create_connection(("93.184.216.34", 80), 1), lambda: socket.getaddrinfo("example.com", 80),
               lambda: urllib.request.urlopen("http://93.184.216.34/", timeout=1),
               lambda: socket.socket(socket.AF_INET, socket.SOCK_DGRAM).sendto(b"x", ("8.8.8.8", 53))):
        with pytest.raises((PermissionError, urllib.error.URLError)) as e:
            go()
        assert "Đã chặn" in str(e.value)


def test_download_permission_does_not_leak_to_other_threads():
    seen = []

    def attempt():
        try:
            socket.getaddrinfo("example.com", 80)
        except PermissionError:
            seen.append("chặn")
    with netguard.allow_download():
        t = threading.Thread(target=attempt)
        t.start()
        t.join()
    attempt()
    assert seen == ["chặn", "chặn"]


@needs_models
@pytest.mark.skipif(sys.platform != "linux" or not shutil.which("strace"), reason="cần strace của Linux")
def test_whole_scan_opens_no_network_socket(album, tmp_path):
    """Soi cả thư viện viết bằng C++ mà khoá mạng của Python không với tới."""
    save(album / "a.jpg", scene(1))
    shutil.copy(album / "a.jpg", album / "b.jpg")
    home = tmp_path / "home"
    home.mkdir()
    shutil.copytree(models.MODEL_DIR, home / "models", copy_function=os.symlink)
    log = tmp_path / "log"
    out = subprocess.run(["strace", "-f", "-qq", "-e", "trace=network", "-o", log, sys.executable, "-m", "photopicker",
                          "quet", str(album), "--json"], env={**os.environ, "PHOTOPICKER_HOME": str(home)},
                         cwd=Path(__file__).parent.parent, capture_output=True, text=True, check=True)
    assert len(json.loads(out.stdout)) == 1
    assert "AF_INET" not in log.read_text()


@needs_models
def test_export_has_no_personal_data(ready, album):
    save(album / "Lan o Da Lat.jpg", scene(1), "2024:05:01 10:00:00")
    shutil.copy(album / "Lan o Da Lat.jpg", album / "Lan 2.jpg")
    ready.scan(album)
    ready("/api/choose", {"version": 1, "group": 0, "keep": [0]})
    text = json.dumps(ready("/api/export"))
    for secret in ("Lan", "Da Lat", str(album), "2024", "17145", '"sha"', "embedding"):
        assert secret not in text
    r = evaluate([json.loads(text)])
    assert r["reviewed"] == r["clear"] == 1


@pytest.mark.skipif(os.name == "nt", reason="Windows bảo vệ bằng quyền của thư mục người dùng")
def test_cache_is_private(tmp_path):
    Cache(tmp_path / "x" / "c.sqlite").close()
    assert stat.S_IMODE((tmp_path / "x").stat().st_mode) == 0o700
    assert stat.S_IMODE((tmp_path / "x" / "c.sqlite").stat().st_mode) == 0o600


# ---- File độc

def test_image_bomb_and_odd_formats_refused(tmp_path, monkeypatch):
    p = tmp_path / "a.jpg"
    p.write_bytes(b"%!PS-Adobe-3.0 EPSF-3.0\n%%BoundingBox: 0 0 10 10\n")
    with pytest.raises(OSError):
        open_image(p)
    Image.new("1", (4000, 4000)).save(tmp_path / "b.png")
    monkeypatch.setattr(analyze_module, "MAX_PIXELS", 1_000_000)
    with pytest.raises(ValueError, match="quá lớn"):
        open_image(tmp_path / "b.png")


@pytest.mark.parametrize("name", ["a.jpg", "a.png", "a.webp", "a.bmp", "a.tiff", "a.heic", "mpo.jpg"])
def test_every_supported_format_opens(tmp_path, name):
    im = Image.fromarray(scene(1, (60, 40)))
    if name == "mpo.jpg":  # ảnh nhiều khung của một số điện thoại
        im.save(tmp_path / name, "MPO", save_all=True, append_images=[im])
    else:
        im.save(tmp_path / name)
    with open_image(tmp_path / name) as got:
        assert got.convert("RGB").size == (60, 40)


def test_risky_calls_stay_out():
    """ImageMath có CVE-2026-137940 chưa vá; các lệnh còn lại dễ thành cửa cho mã độc."""
    root = Path(__file__).parent.parent / "photopicker"
    code = "\n".join(p.read_text(encoding="utf-8") for p in root.glob("*.py"))
    for word in ("ImageMath", "import pickle", "eval(", "exec(", "os.system", "shell=True", "0.0.0.0"):
        assert word not in code
    assert all(url.startswith("https://") for url, _, _ in {**models.MODELS, **models.PEOPLE_MODELS}.values())


def test_undo_ignores_tampered_list(album, pair):
    done = actions.move_rejected(album, [([pair[0]], [pair[1]])])
    outside = album.parent / "ngoai.jpg"
    listing = album / actions.TRASH_NAME / done["session"] / actions.MANIFEST
    (listing.parent / "x.jpg").write_bytes(b"x")
    listing.write_text(json.dumps("../ngoai.jpg") + "\n" + json.dumps(str(outside)) + "\n")
    assert len(actions.undo(album, done["session"])["skipped"]) == 2 and not outside.exists()


@pytest.mark.skipif(os.name == "nt", reason="tạo symlink cần quyền quản trị")
def test_trash_folder_cannot_be_redirected(album, pair):
    elsewhere = album.parent / "noi khac"
    elsewhere.mkdir()
    (album / actions.TRASH_NAME).symlink_to(elsewhere)
    with pytest.raises(ValueError):
        actions.move_rejected(album, [([pair[0]], [pair[1]])])
    assert not list(elsewhere.iterdir()) and (album / "di choi/loai.jpg").exists()


def test_terminal_output_is_cleaned():
    assert clean("a\x1b[2Jb\r\nc‮é.jpg") == "a?[2Jb??c?é.jpg"


@needs_models
@pytest.mark.skipif(sys.platform != "linux", reason="chỉ Linux cho phép tên file hỏng mã")
def test_undecodable_name_is_reported(ready, album):
    save(album / "ok.jpg", scene(1))
    Path(os.fsdecode(os.fsencode(album) + b"/h\xffng.jpg")).write_bytes((album / "ok.jpg").read_bytes())
    ready.scan(album)
    r = ready("/api/results")
    assert r["total"] == 1 and "đổi tên" in r["errors"][0][1]


# ---- Luồng chính

@needs_models
def test_apply_updates_in_place_and_undo_restores(ready, album):
    for i in range(3):
        save(album / f"g{i}.jpg", scene(i))
        shutil.copy(album / f"g{i}.jpg", album / f"g{i} copy.jpg")
    before = _files(album)
    state = ready.scan(album)
    res = ready("/api/results")
    assert [g["keep"] for g in res["groups"]] == [[g["photos"][0]["id"]] for g in res["groups"]]
    ids = res["groups"][0]["keep"]
    assert ready.raw(f"/thumb?id={ids[0]}&v={state['version']}")[:2] == b"\xff\xd8"
    assert ready.status("/api/apply", {"version": res["version"], "keep": [[], None, None]}) == 400
    assert ready.status("/api/apply", {"version": res["version"] + 1, "keep": [ids, None, None]}) == 400
    assert _files(album) == before
    done = ready("/api/apply", {"version": res["version"], "keep": [ids, None, None]})
    assert len(done["moved"]) == 1
    after = ready("/api/results")
    assert after["total"] == 5 and len(after["groups"]) == 2 and after["version"] > res["version"]
    ready("/api/undo", {"session": done["session"]})
    assert _files(album) == before


@needs_models
def test_choices_survive_a_restart(ready, album):
    save(album / "a.jpg", scene(1))
    shutil.copy(album / "a.jpg", album / "b.jpg")
    save(album / "c.jpg", scene(2))
    shutil.copy(album / "c.jpg", album / "d.jpg")
    ready.scan(album)
    res = ready("/api/results")
    other = res["groups"][0]["photos"][1]
    ready("/api/choose", {"version": 1, "group": 0, "keep": [other["id"]]})
    ready("/api/choose", {"version": 1, "group": 1, "keep": None})
    save(album / "0 moi.jpg", scene(3))  # làm lệch mọi số thứ tự
    ready.scan(album)
    res = ready("/api/results")
    names = {p["id"]: p["name"] for p in res["groups"][0]["photos"]}
    assert [names[i] for i in res["groups"][0]["keep"]] == [other["name"]]
    assert res["groups"][1]["keep"] is None


@needs_models
def test_stop_keeps_finished_work(ready, album, monkeypatch):
    for i in range(6):
        save(album / f"{i}.jpg", scene(i, (300, 200)))
    monkeypatch.setattr(ready.app.analyzer, "BATCH", 2)
    clip, calls = ready.app.analyzer.clip, []

    def slow(batch):
        calls.append(len(batch))
        ready.app.stop.set()
        return clip(batch)
    monkeypatch.setattr(ready.app.analyzer, "clip", slow)
    assert ready.scan(album)["status"]["phase"] == "stopped"
    assert calls == [2]
    monkeypatch.setattr(ready.app.analyzer, "clip", lambda b: (calls.append(len(b)), clip(b))[1])
    assert ready.scan(album)["status"]["phase"] == "done"
    assert calls == [2, 2, 2]


def test_old_cache_rows_are_dropped(tmp_path):
    path = tmp_path / "x" / "c.sqlite"
    c = Cache(path)
    p = Photo("a.jpg", 1, 1, tiny=b"t", embedding=np.zeros(512, np.float32))
    c.save([(p, b"jpg")], "t")
    c.close()
    c = Cache(path)
    assert c.load(p, "t") and not c.load(p, "tag khac")
    c.close()
    with sqlite3.connect(path) as db:
        db.execute("UPDATE photos2 SET used = used - 1000")
    db.close()
    c = Cache(path)
    assert not c.load(p, "t")
    c.close()


# ---- Tải model

@pytest.fixture
def mirror(tmp_path, monkeypatch):
    """Máy chủ giả, đứt giữa chừng ở lần đầu."""
    content = os.urandom(300_000)
    log = []

    class H(http.server.BaseHTTPRequestHandler):
        def log_message(self, *a):
            pass

        def do_GET(self):
            start = int((self.headers.get("Range") or "bytes=0-")[6:-1])
            log.append(start)
            self.send_response(206 if start else 200)
            self.send_header("Content-Length", str(len(content) - start))
            self.end_headers()
            self.wfile.write(content[start:100_000] if len(log) == 1 else content[start:])
    server = http.server.ThreadingHTTPServer(("127.0.0.1", 0), H)
    threading.Thread(target=server.serve_forever, daemon=True).start()
    monkeypatch.setattr(models, "HOME", tmp_path / "h")
    monkeypatch.setattr(models, "MODEL_DIR", tmp_path / "h" / "models")
    monkeypatch.setenv("no_proxy", "127.0.0.1")

    real = urllib.request.urlopen

    def as_https(*a, **k):
        r = real(*a, **k)
        r.url = r.url.replace("http://", "https://")
        return r
    monkeypatch.setattr(models.urllib.request, "urlopen", as_https)
    url = f"http://127.0.0.1:{server.server_address[1]}/m"
    yield url, content, log, tmp_path / "h" / "models" / "m", monkeypatch, real
    server.shutdown()
    server.server_close()


def test_download_resumes_and_replaces_corrupt_file(mirror):
    url, content, log, dest, monkeypatch, _ = mirror
    monkeypatch.setattr(models, "MODELS", {"m": (url, hashlib.sha256(content).hexdigest(), 1)})
    models.ensure_models(retry_wait=0)
    assert dest.read_bytes() == content and log[0] == 0 and 0 < log[1] <= 100_000
    dest.write_bytes(b"bi thay")
    models.ensure_models(retry_wait=0)
    assert dest.read_bytes() == content


def test_wrong_or_unencrypted_model_is_never_used(mirror):
    url, content, log, dest, monkeypatch, real = mirror
    monkeypatch.setattr(models, "MODELS", {"m": (url, "0" * 64, 1)})
    with pytest.raises(RuntimeError, match="mã kiểm tra"):
        models.ensure_models(retry_wait=0)
    assert not dest.exists()
    monkeypatch.setattr(models.urllib.request, "urlopen", real)
    with pytest.raises(RuntimeError, match="không mã hoá"):
        models.ensure_models(retry_wait=0)
    assert not dest.exists()
