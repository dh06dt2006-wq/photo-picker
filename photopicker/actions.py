"""Chuyển ảnh bị loại vào thư mục riêng, và hoàn tác. Không bao giờ xoá file."""
import json
import os
from datetime import datetime
from pathlib import Path

from .analyze import EXTENSIONS, TRASH_NAME

MANIFEST = "danh_sach.jsonl"
# File đi kèm cùng tên: Live Photo, thông tin chỉnh sửa, ảnh RAW.
COMPANIONS = {".mov", ".aae", ".xmp", ".dng", ".cr2", ".cr3", ".nef", ".arw", ".raf", ".orf", ".rw2"}


def companions(path, leaving=()):
    """File đi kèm, trừ khi một ảnh cùng tên khác vẫn ở lại và còn cần chúng."""
    path = Path(path)
    found = []
    try:
        siblings = [p for p in path.parent.iterdir() if p.stem == path.stem and p != path]
    except OSError:
        return []
    for p in siblings:
        ext = p.suffix.lower()
        if ext in EXTENSIONS and str(p) not in leaving:
            return []
        if ext in COMPANIONS and p.is_file():
            found.append(p)
    return sorted(found)


def _unchanged(p):
    try:
        st = os.stat(p.path)
    except OSError:
        return False
    return (st.st_size, st.st_mtime_ns) == (p.size, p.mtime_ns)


def move_rejected(root, groups):
    """groups: [(các Photo giữ lại, các Photo loại)]. Trả về {"session", "moved", "skipped"}."""
    root = Path(root).resolve()
    for keep, reject in groups:
        if reject and not keep:
            raise ValueError("Mỗi nhóm phải giữ lại ít nhất một ảnh.")
    base = root / TRASH_NAME
    if base.is_symlink():
        raise ValueError(f"{TRASH_NAME} là một lối tắt trỏ đi nơi khác, hãy xoá nó rồi thử lại.")
    name = stamp = datetime.now().strftime("%Y-%m-%d_%H-%M-%S")
    n = 1
    while (base / name).exists():
        n += 1
        name = f"{stamp}_{n}"
    session = base / name
    leaving = {p.path for _, reject in groups for p in reject}
    moved, skipped = [], []
    for keep, reject in groups:
        if not reject:
            continue
        # Ảnh định giữ đã mất hoặc bị sửa sau khi quét: để nguyên cả nhóm cho an toàn.
        if not all(_unchanged(k) for k in keep):
            skipped += [(p.path, "ảnh giữ lại đã thay đổi, hãy quét lại") for p in reject]
            continue
        for p in reject:
            if not _unchanged(p):
                skipped.append((p.path, "ảnh đã thay đổi, hãy quét lại"))
                continue
            for src in [Path(p.path), *companions(p.path, leaving)]:
                rel = src.resolve().relative_to(root)
                dest = session / rel
                try:
                    dest.parent.mkdir(parents=True, exist_ok=True)
                    # Ghi sổ trước khi dời: lỡ mất điện giữa chừng vẫn hoàn tác được.
                    with open(session / MANIFEST, "a", encoding="utf-8") as f:
                        f.write(json.dumps(rel.as_posix()) + "\n")
                        f.flush()
                        os.fsync(f.fileno())
                    os.rename(src, dest)
                    moved.append(str(src))
                except OSError as e:
                    skipped.append((str(src), str(e)))
    return {"session": name if session.exists() else None, "moved": moved, "skipped": skipped}


def sessions(root):
    base = Path(root) / TRASH_NAME
    if not base.is_dir() or base.is_symlink():
        return []
    return sorted((p.name for p in base.iterdir() if (p / MANIFEST).is_file()), reverse=True)


def undo(root, name):
    """Trả ảnh về chỗ cũ, không ghi đè file đang có ở đó."""
    root = Path(root).resolve()
    if name not in sessions(root):
        raise ValueError(f"Không có lần dọn nào tên {name!r}.")
    session = root / TRASH_NAME / name
    restored, skipped = [], []
    lines = (session / MANIFEST).read_text(encoding="utf-8").splitlines()
    for rel in dict.fromkeys(json.loads(line) for line in lines if line.strip()):
        src, dest = session / rel, root / rel
        if not src.resolve().is_relative_to(session) or not dest.resolve().is_relative_to(root):
            skipped.append((rel, "đường dẫn không hợp lệ"))
        elif not src.exists():
            if not dest.exists():
                skipped.append((rel, "không còn trong thư mục đã lọc"))
        elif dest.exists():
            skipped.append((rel, "chỗ cũ đã có file khác"))
        else:
            try:
                dest.parent.mkdir(parents=True, exist_ok=True)
                os.rename(src, dest)
                restored.append(str(dest))
            except OSError as e:
                skipped.append((rel, str(e)))
    if not skipped:
        (session / MANIFEST).unlink()
        for folder, _, _ in os.walk(session, topdown=False):
            try:
                os.rmdir(folder)  # chỉ xoá thư mục rỗng
            except OSError:
                pass
        try:
            session.parent.rmdir()
        except OSError:
            pass
    return {"restored": restored, "skipped": skipped}
