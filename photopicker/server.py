"""Giao diện web, chỉ lắng nghe trên 127.0.0.1."""
import io
import json
import mimetypes
import os
import secrets
import string
import threading
import traceback
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
from urllib.parse import parse_qs, urlparse

from PIL import Image, ImageOps

from . import actions
from .analyze import Analyzer
from .group import LEVELS, group_photos
from .models import ensure_models
from .score import rank

PAGE = Path(__file__).parent / "web" / "index.html"


class App:
    def __init__(self):
        self.lock = threading.Lock()  # một việc nặng tại một thời điểm
        self.analyzer = None
        self.root = None
        self.level = "vua"
        self.photos, self.groups, self.errors = [], [], []
        self.version = 0
        self.status = {"phase": "idle", "text": "", "done": 0, "total": 0}

    def _set(self, phase, text="", done=0, total=0):
        self.status = {"phase": phase, "text": text, "done": done, "total": total}

    def start_scan(self, folder, level):
        root = Path(folder).expanduser()
        if not folder.strip() or not root.is_dir():
            raise ValueError("Không tìm thấy thư mục này.")
        if level not in LEVELS:
            raise ValueError("Độ nhạy không hợp lệ.")
        if not self.lock.acquire(blocking=False):
            raise ValueError("Đang bận, chờ xong rồi thử lại.")
        self._set("scan", "Đang chuẩn bị…")
        threading.Thread(target=self._scan, args=(root.resolve(), level), daemon=True).start()

    def _scan(self, root, level):
        try:
            if self.analyzer is None:
                ensure_models(lambda text: self._set("scan", text))
                self._set("scan", "Đang mở model AI…")
                self.analyzer = Analyzer()
            photos, errors = self.analyzer.run(
                str(root), lambda d, t: self._set("scan", "Đang phân tích ảnh", d, t))
            self._set("scan", "Đang gom nhóm…")
            groups = build_groups(photos, level)
            self.root, self.level = root, level
            self.photos, self.groups, self.errors = photos, groups, errors
            self.version += 1
            self._set("done")
        except Exception as e:
            traceback.print_exc()
            self._set("error", str(e) or type(e).__name__)
        finally:
            self.lock.release()

    def state(self):
        return {
            "status": self.status, "version": self.version, "root": str(self.root or ""), "level": self.level,
            "expressions": self.analyzer is None or self.analyzer.faces.has_expressions,
            "sessions": actions.sessions(self.root) if self.root else [],
        }

    def results(self):
        def card(row, photo_index):
            p = self.photos[photo_index]
            return {"id": photo_index, "name": os.path.relpath(p.path, self.root), "size": p.size,
                    "width": p.width, "height": p.height, "score": row["score"], "reasons": row["reasons"],
                    "extras": [c.suffix[1:].upper() for c in actions.companions(p.path, {p.path})]}
        return {
            "version": self.version, "total": len(self.photos),
            "errors": [[os.path.relpath(p, self.root), e] for p, e in self.errors],
            "groups": [{"kind": g["kind"], "photos": [card(r, r["id"]) for r in g["ranking"]]} for g in self.groups],
        }

    def apply(self, version, keep):
        """keep: danh sách id giữ lại của từng nhóm; null = bỏ qua nhóm đó."""
        if not self.lock.acquire(blocking=False):
            raise ValueError("Đang bận, chờ xong rồi thử lại.")
        try:
            if version != self.version or len(keep) != len(self.groups):
                raise ValueError("Kết quả đã cũ, hãy tải lại trang.")
            plan = []
            for ids, g in zip(keep, self.groups):
                if ids is None:
                    continue
                members = [r["id"] for r in g["ranking"]]
                if not ids or not set(ids) <= set(members):
                    raise ValueError("Mỗi nhóm phải giữ lại ít nhất một ảnh.")
                plan.append(([self.photos[i] for i in members if i in ids],
                             [self.photos[i] for i in members if i not in ids]))
            return actions.move_rejected(self.root, plan)
        finally:
            self.lock.release()

    def undo(self, session):
        if self.root is None:
            raise ValueError("Chưa chọn thư mục.")
        if not self.lock.acquire(blocking=False):
            raise ValueError("Đang bận, chờ xong rồi thử lại.")
        try:
            return actions.undo(self.root, session)
        finally:
            self.lock.release()


def build_groups(photos, level):
    groups = group_photos(photos, LEVELS[level])
    for g in groups:
        g["ranking"] = rank([photos[i] for i in g["members"]], g["kind"])
        for r in g["ranking"]:
            r["id"] = g["members"][r.pop("index")]
    return groups


def list_dirs(path):
    if path == "" and os.name == "nt":
        return {"path": "", "parent": None,
                "dirs": [[d + ":\\"] * 2 for d in string.ascii_uppercase if os.path.exists(d + ":\\")]}
    here = Path(path).expanduser().resolve() if path else Path.home()
    if not here.is_dir():
        raise ValueError("Không tìm thấy thư mục này.")
    dirs = []
    try:
        for d in sorted(here.iterdir(), key=lambda d: d.name.lower()):
            try:
                if d.is_dir() and not d.name.startswith((".", "$")) and d.name != actions.TRASH_NAME:
                    dirs.append([d.name, str(d)])
            except OSError:
                pass
    except OSError:
        raise ValueError("Không có quyền mở thư mục này.") from None
    parent = str(here.parent) if here.parent != here else ("" if os.name == "nt" else None)
    return {"path": str(here), "parent": parent, "dirs": dirs}


def make_server(app, port=0):
    token = secrets.token_urlsafe(24)

    class Handler(BaseHTTPRequestHandler):
        protocol_version = "HTTP/1.1"
        timeout = 60

        def log_message(self, *args):
            pass

        def _send(self, code, body, ctype="application/json; charset=utf-8", cache="no-store"):
            if not isinstance(body, bytes):
                body = json.dumps(body, ensure_ascii=False).encode()
            self.send_response(code)
            self.send_header("Content-Type", ctype)
            self.send_header("Content-Length", str(len(body)))
            self.send_header("Cache-Control", cache)
            self.send_header("X-Content-Type-Options", "nosniff")
            self.send_header("Referrer-Policy", "no-referrer")
            self.send_header("Content-Security-Policy",
                             "default-src 'none'; img-src 'self' data:; style-src 'unsafe-inline'; "
                             "script-src 'unsafe-inline'; connect-src 'self'; frame-ancestors 'none'")
            self.end_headers()
            self.wfile.write(body)

        def _allowed(self, given):
            """Chặn trang web khác đọc ảnh hay ra lệnh qua localhost (kể cả DNS rebinding)."""
            port = self.server.server_address[1]
            return (self.headers.get("Host") in (f"127.0.0.1:{port}", f"localhost:{port}")
                    and secrets.compare_digest((given or "").encode(), token.encode()))

        def _guard(self, work):
            try:
                work()
            except (BrokenPipeError, ConnectionResetError):
                pass
            except ValueError as e:
                self._send(400, {"error": str(e)})
            except Exception as e:
                traceback.print_exc()
                self._send(500, {"error": f"Lỗi: {e}"})

        def do_GET(self):
            url = urlparse(self.path)
            q = {k: v[0] for k, v in parse_qs(url.query).items()}
            if not self._allowed(self.headers.get("X-Token") or q.get("t")):
                return self._send(403, {"error": "Hãy mở app bằng đường dẫn in ra ở cửa sổ dòng lệnh."})
            self._guard(lambda: self._get(url.path, q))

        def _get(self, path, q):
            if path == "/":
                self._send(200, PAGE.read_bytes(), "text/html; charset=utf-8")
            elif path == "/api/state":
                self._send(200, app.state())
            elif path == "/api/results":
                self._send(200, app.results())
            elif path == "/api/dirs":
                self._send(200, list_dirs(q.get("path", "")))
            elif path in ("/thumb", "/full"):
                i = int(q["id"])
                if int(q.get("v", -1)) != app.version or not 0 <= i < len(app.photos):
                    return self._send(404, {"error": "Không có ảnh này."})
                photo = app.photos[i]
                if path == "/thumb":
                    return self._send(200, photo.thumb, "image/jpeg", "private, max-age=3600")
                if not os.path.exists(photo.path):
                    return self._send(404, {"error": "Ảnh không còn ở chỗ cũ."})
                suffix = Path(photo.path).suffix.lower()
                if suffix in (".jpg", ".jpeg", ".png", ".webp"):
                    return self._send(200, Path(photo.path).read_bytes(), mimetypes.types_map.get(suffix, "image/webp"))
                buf = io.BytesIO()  # trình duyệt không mở được HEIC, TIFF
                with Image.open(photo.path) as im:
                    ImageOps.exif_transpose(im).convert("RGB").save(buf, "JPEG", quality=92)
                self._send(200, buf.getvalue(), "image/jpeg")
            else:
                self._send(404, {"error": "Không có trang này."})

        def do_POST(self):
            length = int(self.headers.get("Content-Length") or 0)
            if not self._allowed(self.headers.get("X-Token")) or length > 50_000_000:
                self.close_connection = True
                return self._send(403, {"error": "Từ chối."})
            raw = self.rfile.read(length)
            self._guard(lambda: self._post(json.loads(raw)))

        def _post(self, body):
            if self.path == "/api/scan":
                app.start_scan(str(body["folder"]), body.get("level", "vua"))
                self._send(200, {"ok": True})
            elif self.path == "/api/apply":
                self._send(200, app.apply(body["version"], body["keep"]))
            elif self.path == "/api/undo":
                self._send(200, app.undo(body["session"]))
            else:
                self._send(404, {"error": "Không có lệnh này."})

    server = ThreadingHTTPServer(("127.0.0.1", port), Handler)
    server.daemon_threads = True
    return server, f"http://127.0.0.1:{server.server_address[1]}/?t={token}"
