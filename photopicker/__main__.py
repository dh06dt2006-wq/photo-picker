"""Dòng lệnh: python -m photopicker [mo | quet | hoan-tac]"""
import argparse
import json
import sys
import webbrowser
from pathlib import Path

from . import actions
from .group import LEVELS


def cmd_open(args):
    from .server import App, make_server
    app = App()
    server, url = make_server(app, args.port)
    if args.folder:
        app.start_scan(args.folder, "vua")
    print(f"Mở trình duyệt tại: {url}\nNhấn Ctrl+C để thoát.", flush=True)
    if not args.no_browser:
        webbrowser.open(url)
    try:
        server.serve_forever()
    except KeyboardInterrupt:
        pass


def cmd_scan(args):
    from .analyze import Analyzer
    from .models import ensure_models
    from .server import build_groups
    root = Path(args.folder).expanduser().resolve()
    if not root.is_dir():
        raise ValueError(f"Không tìm thấy thư mục {root}")

    def show(text):
        print(f"\r{text:<70}", end="", file=sys.stderr, flush=True)

    ensure_models(show)
    photos, errors = Analyzer().run(str(root), lambda d, t: show(f"Đang phân tích ảnh {d}/{t}"))
    groups = build_groups(photos, args.do_nhay)
    print(file=sys.stderr)
    if args.json:
        print(json.dumps([{"kind": g["kind"], "photos": [
            {"path": photos[r["id"]].path, "keep": n == 0, "score": r["score"], "reasons": r["reasons"]}
            for n, r in enumerate(g["ranking"])]} for g in groups], ensure_ascii=False, indent=2))
    else:
        for n, g in enumerate(groups, 1):
            print(f"\nNhóm {n} ({'bản sao' if g['kind'] == 'copy' else 'gần giống'})")
            for k, r in enumerate(g["ranking"]):
                name = Path(photos[r["id"]].path).relative_to(root)
                print(f"  {'GIỮ ' if k == 0 else 'loại'} {r['score']:>3}  {name}  ({', '.join(r['reasons'])})")
        print(f"\n{len(photos)} ảnh, {len(groups)} nhóm, {sum(len(g['ranking']) - 1 for g in groups)} ảnh có thể loại.")
    for path, err in errors:
        print(f"Không đọc được {path}: {err}", file=sys.stderr)
    if args.chuyen:
        done = actions.move_rejected(root, [
            ([photos[g["ranking"][0]["id"]]], [photos[r["id"]] for r in g["ranking"][1:]]) for g in groups])
        print(f"Đã chuyển {len(done['moved'])} file vào {root / actions.TRASH_NAME / (done['session'] or '')}",
              file=sys.stderr)
        for path, why in done["skipped"]:
            print(f"Bỏ qua {path}: {why}", file=sys.stderr)


def cmd_undo(args):
    root = Path(args.folder).expanduser().resolve()
    names = actions.sessions(root)
    if not names:
        raise ValueError("Thư mục này không có lần dọn nào để hoàn tác.")
    done = actions.undo(root, args.lan or names[0])
    print(f"Đã trả lại {len(done['restored'])} file.")
    for path, why in done["skipped"]:
        print(f"Bỏ qua {path}: {why}", file=sys.stderr)


def main():
    for stream in (sys.stdout, sys.stderr):
        stream.reconfigure(encoding="utf-8", errors="replace")  # cửa sổ lệnh Windows
    parser = argparse.ArgumentParser(prog="photopicker", description="Gom ảnh trùng và chọn ảnh đẹp nhất, chạy tại máy.")
    sub = parser.add_subparsers()
    p = sub.add_parser("mo", help="mở giao diện (mặc định)")
    p.add_argument("folder", nargs="?")
    p.add_argument("--port", type=int, default=0)
    p.add_argument("--no-browser", action="store_true")
    p.set_defaults(run=cmd_open)
    p = sub.add_parser("quet", help="quét một thư mục và in kết quả")
    p.add_argument("folder")
    p.add_argument("--do-nhay", choices=LEVELS, default="vua")
    p.add_argument("--json", action="store_true")
    p.add_argument("--chuyen", action="store_true", help="chuyển luôn ảnh bị loại (hoàn tác được)")
    p.set_defaults(run=cmd_scan)
    p = sub.add_parser("hoan-tac", help="trả ảnh về chỗ cũ")
    p.add_argument("folder")
    p.add_argument("--lan", help="tên lần dọn, mặc định là lần gần nhất")
    p.set_defaults(run=cmd_undo)
    args = parser.parse_args(sys.argv[1:] or ["mo"])
    if not hasattr(args, "run"):
        parser.error("thiếu lệnh")
    try:
        args.run(args)
    except (ValueError, RuntimeError, OSError) as e:
        sys.exit(f"Lỗi: {e}")


if __name__ == "__main__":
    main()
