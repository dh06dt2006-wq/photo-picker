"""Giao diện web, chỉ lắng nghe trên 127.0.0.1.

Mọi lệnh đều cần mã phiên trong tiêu đề X-Token. Trang lấy mã đó bằng một mã mở app dùng
được một lần, nằm sau dấu # của đường dẫn nên không bị gửi đi hay ghi vào nhật ký nào.
"""
import hashlib
import io
import json
import mimetypes
import os
import secrets
import socketserver
import string
import threading
import traceback
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
from urllib.parse import parse_qs, urlparse

from PIL import ImageOps

from . import actions
from .analyze import Analyzer, Cache, open_image, storable
from .group import LEVELS, group_photos
from .models import PEOPLE_MODELS, Cancelled, ensure_models
from .people import PeopleStore, Recognizer
from .score import rank

MAX_BODY = 5_000_000
PAGE = Path(__file__).parent / "web" / "index.html"


class App:
    def __init__(self):
        self.lock = threading.Lock()  # một việc nặng tại một thời điểm
        self.stop = threading.Event()
        self.cache = None
        self.analyzer = None
        self.store = PeopleStore()
        self.recognizer = Recognizer()
        self.people = None     # kết quả gom người của lần quét hiện tại
        self.revision = 0
        self.root = None
        self.level = "vua"
        self.photos, self.groups, self.errors = [], [], []
        self.total = 0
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
        self.stop.clear()
        self._set("scan", "Đang chuẩn bị…")
        threading.Thread(target=self._scan, args=(root.resolve(), level), daemon=True).start()

    def _progress(self, text):
        def report(done=0, total=0):
            if self.stop.is_set():
                raise Cancelled
            self._set("scan", text, done, total)
        return report

    def _scan(self, root, level):
        try:
            if self.cache is None:
                self.cache = Cache()
            if self.analyzer is None:
                ensure_models(lambda text: self._progress(text)())
                self._set("scan", "Đang mở model AI…")
                self.analyzer = Analyzer()
            photos, errors = self.analyzer.run(
                str(root), self.cache, self._progress("Đang phân tích ảnh"), self.stop.is_set)
            people = self._find_people(photos) if self.store.enabled else None
            set_focus(photos, people)
            groups = build_groups(photos, self.cache, level, self._progress("Đang so sánh ảnh"))
            self.root, self.level = root, level
            self.photos, self.groups, self.errors = photos, groups, errors
            self.people = people
            self.revision += 1
            self.total = len(photos)
            self.version += 1
            self._set("done")
        except Cancelled:
            self._set("stopped", "Đã dừng. Phần đã phân tích được lưu lại, bấm Quét ảnh để làm tiếp.")
        except Exception as e:
            traceback.print_exc()
            self._set("error", str(e) or type(e).__name__)
        finally:
            self.lock.release()

    def _find_people(self, photos):
        ensure_models(lambda text: self._progress(text)(), models=PEOPLE_MODELS)
        self.store.index(photos, self.recognizer, self._progress("Đang tìm khuôn mặt"), self.stop.is_set)
        self._set("scan", "Đang nhận diện từng người…")
        return self.store.group({p.sha for p in photos})

    def people_view(self):
        if not self.store.enabled:
            return {"enabled": False}
        if self.people is None:
            return {"enabled": True, "people": None}
        shown, single = [], 0
        for i, p in enumerate(self.people["people"]):
            if len(p["faces"]) < 2 and not p["name"]:
                single += 1
            else:
                shown.append({"index": i, "name": p["name"], "hidden": p["hidden"], "count": len(p["faces"]),
                              "cover": p["faces"][0]})
        shown.sort(key=lambda p: (p["hidden"], not p["name"], -p["count"]))
        return {"enabled": True, "revision": self.revision, "people": shown, "single": single,
                "loose": self.people["loose"], "questions": [
                    [{"index": k, "name": self.people["people"][k]["name"], "faces": self.people["people"][k]["faces"][:3]}
                     for k in pair] for pair in self.people["questions"]]}

    def person_view(self, revision, index):
        person = self._person(revision, index)
        where = {}
        for i, p in enumerate(self.photos):
            where.setdefault(p.sha, i)
        return {"faces": [{"face": f, "photo": where[self.people["sha"][f]],
                           "file": os.path.relpath(self.photos[where[self.people["sha"][f]]].path, self.root)}
                          for f in person["faces"] if self.people["sha"][f] in where]}

    def _person(self, revision, index):
        if self.people is None or revision != self.revision or not 0 <= index < len(self.people["people"]):
            raise ValueError("Danh sách người đã thay đổi, hãy thử lại.")
        return self.people["people"][index]

    def change_people(self, body):
        """Mọi thay đổi của người dùng trên màn hình Mọi người."""
        action = body["action"]
        if not self.lock.acquire(blocking=False):
            raise ValueError("Đang bận, chờ xong rồi thử lại.")
        try:
            if action == "enable":
                self.store.enable()
                return self.people_view()
            if action == "disable":
                self.store.erase()
                self.people = None
                self._refocus()
                return self.people_view()

            def fixed(index):
                p = self._person(body["revision"], index)
                return self.store.confirm(None, p["faces"]) if p["person"] is None else p["person"]
            self._person(body["revision"], body["index"])  # kiểm tra trước khi ghi gì
            if action in ("merge", "apart"):
                self._person(body["revision"], body["other"])
                if body["other"] == body["index"]:
                    raise ValueError("Hãy chọn hai người khác nhau.")
            if action == "name":
                name = " ".join(str(body["name"]).split())[:60]
                self.store.rename(fixed(body["index"]), name or None)
            elif action == "hide":
                self.store.hide(fixed(body["index"]), bool(body["hidden"]))
            elif action == "merge":
                self.store.merge(fixed(body["index"]), fixed(body["other"]))
            elif action == "apart":
                self.store.keep_apart(fixed(body["index"]), fixed(body["other"]))
            elif action == "remove":
                if body["face"] not in self._person(body["revision"], body["index"])["faces"]:
                    raise ValueError("Khuôn mặt này không thuộc người đã chọn.")
                self.store.remove(fixed(body["index"]), body["face"])
            else:
                raise ValueError("Không có lệnh này.")
            self.people = self.store.group({p.sha for p in self.photos})
            self._refocus()
            return self.people_view()
        finally:
            self.lock.release()

    def _refocus(self):
        """Chấm điểm lại sau khi danh sách người thay đổi."""
        set_focus(self.photos, self.people)
        groups = [{**g, "ranking": ranking([r["id"] for r in g["ranking"]], self.photos, g["kind"])} for g in self.groups]
        self.groups = groups
        self.revision += 1
        self.version += bool(self.version)

    def _named(self):
        """[(mã người, tên)] và {sha: các mã người có trong ảnh}."""
        who, names = {}, []
        for p in (self.people or {"people": []})["people"]:
            if p["name"] and not p["hidden"]:
                names.append([p["person"], p["name"]])
                for f in p["faces"]:
                    who.setdefault(self.people["sha"][f], []).append(p["person"])
        return sorted(names, key=lambda n: n[1].lower()), who

    def state(self):
        return {
            "status": self.status, "version": self.version, "root": str(self.root or ""), "level": self.level,
            "expressions": self.analyzer is None or self.analyzer.faces.has_expressions,
            "sessions": actions.sessions(self.root) if self.root else [],
        }

    def results(self):
        names, who = self._named()

        def card(row, photo_index):
            p = self.photos[photo_index]
            return {"id": photo_index, "name": os.path.relpath(p.path, self.root), "size": p.size,
                    "width": p.width, "height": p.height, "score": row["score"], "reasons": row["reasons"],
                    "who": who.get(p.sha, []),
                    "extras": [c.suffix[1:].upper() for c in actions.companions(p.path, {p.path})]}
        return {
            "version": self.version, "total": self.total, "names": names,
            "errors": [[os.path.relpath(p, self.root), e] for p, e in self.errors],
            "groups": [{"kind": g["kind"], "unsure": g["unsure"], "keep": self._saved_keep(g),
                        "photos": [card(r, r["id"]) for r in g["ranking"]]} for g in self.groups],
        }

    def _key(self, g):
        """Nhận ra cùng một nhóm ở lần quét sau, dù số thứ tự ảnh đã đổi."""
        names = sorted(f"{self.photos[r['id']].path}\0{self.photos[r['id']].sha}" for r in g["ranking"])
        return hashlib.sha256("\0".join(names).encode("utf-8", "surrogatepass")).hexdigest()

    def _saved_keep(self, g):
        """Các id giữ lại: theo lựa chọn đã lưu, nếu chưa có thì theo đề xuất. null = giữ cả nhóm."""
        saved = self.cache.load_choice(self._key(g))
        if saved is False:
            return None if g["unsure"] else [g["ranking"][0]["id"]]
        if saved is None:
            return None
        return [r["id"] for r in g["ranking"] if self.photos[r["id"]].path in saved]

    def choose(self, version, group, keep):
        if version != self.version or not 0 <= group < len(self.groups):
            raise ValueError("Kết quả đã cũ, hãy tải lại trang.")
        g = self.groups[group]
        if keep is not None and (not keep or not set(keep) <= {r["id"] for r in g["ranking"]}):
            raise ValueError("Mỗi nhóm phải giữ lại ít nhất một ảnh.")
        self.cache.save_choice(self._key(g), None if keep is None else [self.photos[i].path for i in keep])

    def export(self):
        """Số liệu để chỉnh thuật toán. Không có ảnh, tên file, ngày giờ hay vị trí."""
        out = []
        for g in self.groups:
            chosen = self.cache.load_choice(self._key(g))
            photos = [self.photos[r["id"]] for r in g["ranking"]]
            times = [p.taken for p in photos]
            start = min((t for t in times if t is not None), default=0)
            out.append({
                "kind": g["kind"], "unsure": bool(g["unsure"]), "reviewed": chosen is not False,
                "similarity": [[round(float(a.embedding @ b.embedding), 3) for b in photos] for a in photos],
                "photos": [{
                    "score": r["score"], "suggested": n == 0,
                    "kept": n == 0 if chosen is False else chosen is None or p.path in chosen,
                    "seconds": None if p.taken is None else round(p.taken - start, 1),
                    "megapixels": round(p.pixels / 1e6, 1), "sharpness": round(p.sharpness, 1),
                    "exposure": round(p.exposure, 2), "aesthetic": round(p.aesthetic, 2),
                    "faces": [{k: None if f[k] is None else round(f[k], 2) for k in ("blink", "smile", "sharp")}
                              for f in p.faces],
                } for n, (r, p) in enumerate(zip(g["ranking"], photos))],
            })
        return {"format": 1, "level": self.level, "groups": out}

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
            done = actions.move_rejected(self.root, plan)
            self._forget(set(done["moved"]))
            return done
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


    def _forget(self, moved):
        """Bỏ các ảnh vừa chuyển khỏi kết quả, khỏi phải quét lại cả thư mục."""
        groups = []
        for g in self.groups:
            left = [r for r in g["ranking"] if self.photos[r["id"]].path not in moved]
            if len(left) == len(g["ranking"]):
                groups.append(g)
            elif len(left) > 1:  # người dùng đã chọn giữ cả các ảnh này, đừng hỏi lại ở lần quét sau
                self.cache.save_choice(self._key({"ranking": left}), None)
        self.groups = groups
        self.total -= sum(p.path in moved for p in self.photos)
        self.version += 1


def set_focus(photos, people):
    """Đánh dấu khuôn mặt của những người đã đặt tên để chấm điểm theo họ."""
    boxes = {}
    for p in (people or {"people": []})["people"]:
        if p["name"] and not p["hidden"]:
            for f in p["faces"]:
                boxes.setdefault(people["sha"][f], []).append(people["box"][f])
    for p in photos:
        p.focus = [f for f in p.faces if any(_same_face(f["box"], b) for b in boxes.get(p.sha, []))] or None


def _same_face(box, other):
    x, y, w, h = other
    return (abs((box[0] + box[2]) / 2 - (x + w / 2)) < w / 3 and abs((box[1] + box[3]) / 2 - (y + h / 2)) < h / 3)


def build_groups(photos, cache, level, progress=lambda done, total: None):
    groups = group_photos(photos, cache.thumb, LEVELS[level], progress)
    for g in groups:
        g["ranking"] = ranking(g["members"], photos, g["kind"])
    return groups


def ranking(ids, photos, kind):
    order = rank([photos[i] for i in ids], kind)
    for r in order:
        r["id"] = ids[r.pop("index")]
    return order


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
                if d.is_dir() and storable(d.name) and not d.name.startswith((".", "$")) and d.name != actions.TRASH_NAME:
                    dirs.append([d.name, str(d)])
            except OSError:
                pass
    except OSError:
        raise ValueError("Không có quyền mở thư mục này.") from None
    parent = str(here.parent) if here.parent != here else ("" if os.name == "nt" else None)
    return {"path": str(here), "parent": parent, "dirs": dirs}


class Server(ThreadingHTTPServer):
    daemon_threads = True

    def server_bind(self):
        # Bản gốc hỏi DNS tên của máy, việc đó không cần và làm lộ là app đang chạy.
        socketserver.TCPServer.server_bind(self)
        self.server_name, self.server_port = self.server_address[:2]


def make_server(app, port=0, announce=lambda url: None):
    token = secrets.token_urlsafe(32)
    codes = [secrets.token_urlsafe(16)]
    code_lock = threading.Lock()

    def link():
        return f"http://127.0.0.1:{server.server_address[1]}/#{codes[0]}"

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
            self.send_header("X-Frame-Options", "DENY")
            self.send_header("Cross-Origin-Resource-Policy", "same-origin")
            self.send_header("Cross-Origin-Opener-Policy", "same-origin")
            self.send_header("Content-Security-Policy",
                             "default-src 'none'; img-src blob: data:; style-src 'unsafe-inline'; "
                             "script-src 'unsafe-inline'; connect-src 'self'; base-uri 'none'; form-action 'none'; frame-ancestors 'none'")
            self.end_headers()
            self.wfile.write(body)

        def _own_page(self):
            """Chặn trang web khác gọi vào localhost, kể cả bằng DNS rebinding."""
            port = self.server.server_address[1]
            hosts = (f"127.0.0.1:{port}", f"localhost:{port}")
            origin = self.headers.get("Origin")
            return (self.headers.get("Host") in hosts
                    and (origin is None or origin in [f"http://{h}" for h in hosts])
                    and self.headers.get("Sec-Fetch-Site", "same-origin") in ("same-origin", "none"))

        def _allowed(self):
            given = self.headers.get("X-Token") or ""
            return self._own_page() and secrets.compare_digest(given.encode(), token.encode())

        def _refuse(self):
            self.close_connection = True
            self._send(403, {"error": "Phiên này không hợp lệ. Hãy mở app bằng đường dẫn mới nhất ở cửa sổ dòng lệnh."})

        def _guard(self, work):
            try:
                work()
            except (BrokenPipeError, ConnectionResetError):
                pass
            except (KeyError, TypeError, AttributeError):
                self._send(400, {"error": "Yêu cầu không hợp lệ."})
            except ValueError as e:
                self._send(400, {"error": str(e)})
            except Exception as e:
                traceback.print_exc()
                self._send(500, {"error": f"Lỗi: {e}"})

        def do_GET(self):
            url = urlparse(self.path)
            q = {k: v[0] for k, v in parse_qs(url.query).items()}
            if url.path == "/" and self._own_page():  # trang trống, chưa có dữ liệu gì
                return self._send(200, PAGE.read_bytes(), "text/html; charset=utf-8")
            if not self._allowed():
                return self._refuse()
            self._guard(lambda: self._get(url.path, q))

        def _get(self, path, q):
            if path == "/api/state":
                self._send(200, app.state())
            elif path == "/api/results":
                self._send(200, app.results())
            elif path == "/api/people":
                self._send(200, app.people_view())
            elif path == "/api/person":
                self._send(200, app.person_view(int(q["revision"]), int(q["index"])))
            elif path == "/face":
                self._send(200, app.store.thumb(int(q["id"])), "image/jpeg")
            elif path == "/api/export":
                self._send(200, app.export())
            elif path == "/api/dirs":
                self._send(200, list_dirs(q.get("path", "")))
            elif path in ("/thumb", "/full"):
                i = int(q["id"])
                if int(q.get("v", -1)) != app.version or not 0 <= i < len(app.photos):
                    return self._send(404, {"error": "Không có ảnh này."})
                photo = app.photos[i]
                if path == "/thumb":
                    return self._send(200, app.cache.thumb(photo), "image/jpeg")
                if not os.path.exists(photo.path):
                    return self._send(404, {"error": "Ảnh không còn ở chỗ cũ."})
                suffix = Path(photo.path).suffix.lower()
                if suffix in (".jpg", ".jpeg", ".png", ".webp"):
                    return self._send(200, Path(photo.path).read_bytes(), mimetypes.types_map.get(suffix, "image/webp"))
                buf = io.BytesIO()  # trình duyệt không mở được HEIC, TIFF
                with open_image(photo.path) as im:
                    ImageOps.exif_transpose(im).convert("RGB").save(buf, "JPEG", quality=92)
                self._send(200, buf.getvalue(), "image/jpeg")
            else:
                self._send(404, {"error": "Không có trang này."})

        def do_POST(self):
            try:
                length = int(self.headers.get("Content-Length", ""))
            except ValueError:
                length = -1
            json_type = self.headers.get("Content-Type", "").split(";")[0].strip() == "application/json"
            login = self.path == "/api/login"
            if not (0 <= length <= (200 if login else MAX_BODY)) or not json_type \
                    or not (self._own_page() if login else self._allowed()):
                return self._refuse()
            raw = self.rfile.read(length)
            self._guard(lambda: self._login(json.loads(raw)) if login else self._post(json.loads(raw)))

        def _login(self, body):
            with code_lock:
                if not secrets.compare_digest(str(body.get("code")).encode(), codes[0].encode()):
                    return self._refuse()
                codes[0] = secrets.token_urlsafe(16)
            self._send(200, {"token": token})
            announce(link())

        def _post(self, body):
            if self.path == "/api/scan":
                app.start_scan(str(body["folder"]), body.get("level", "vua"))
                self._send(200, {"ok": True})
            elif self.path == "/api/stop":
                app.stop.set()
                self._send(200, {"ok": True})
            elif self.path == "/api/people":
                self._send(200, app.change_people(body))
            elif self.path == "/api/choose":
                app.choose(body["version"], body["group"], body["keep"])
                self._send(200, {"ok": True})
            elif self.path == "/api/apply":
                self._send(200, app.apply(body["version"], body["keep"]))
            elif self.path == "/api/undo":
                self._send(200, app.undo(body["session"]))
            else:
                self._send(404, {"error": "Không có lệnh này."})

    server = Server(("127.0.0.1", port), Handler)
    return server, link()
