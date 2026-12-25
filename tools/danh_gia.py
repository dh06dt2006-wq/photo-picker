"""Chấm độ chính xác từ các file "Xuất số liệu": python tools/danh_gia.py so-lieu-*.json"""
import json
import sys


def evaluate(files):
    groups = [g for f in files for g in f["groups"] if g["reviewed"]]
    clear = [g for g in groups if not g["unsure"]]
    agree = sum(g["photos"][0]["kept"] for g in clear)
    whole = sum(all(p["kept"] for p in g["photos"]) for g in clear)
    return {"reviewed": len(groups), "clear": len(clear), "agree": agree, "kept_whole": whole}


if __name__ == "__main__":
    loaded = []
    for name in sys.argv[1:]:
        with open(name, encoding="utf-8") as f:
            loaded.append(json.load(f))
    r = evaluate(loaded)
    n = max(1, r["clear"])
    print(f"Nhóm đã xem: {r['reviewed']}, trong đó app chắc chắn: {r['clear']}")
    print(f"Ảnh app đề xuất cũng được bạn giữ: {r['agree']} ({100 * r['agree'] / n:.0f}%)")
    print(f"Nhóm bạn giữ lại toàn bộ (có thể gom nhầm): {r['kept_whole']} ({100 * r['kept_whole'] / n:.0f}%)")
