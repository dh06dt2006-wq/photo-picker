#!/bin/sh
# Bộ ảnh công khai có ghi nhãn cùng người/khác người của dự án DeepFace, chỉ dùng để đo độ chính xác khi chạy test.
set -e
mkdir -p "$1/nguoi"
cd "$1/nguoi"
URL=https://raw.githubusercontent.com/serengil/deepface/master/tests/unit/dataset
curl -sfL --retry 3 -o master.csv "$URL/master.csv"
cut -d, -f1,2 master.csv | tr ',' '\n' | tr -d '\r' | grep '\.jpg$' | sort -u | while read -r f; do curl -sfL --retry 3 -o "$f" "$URL/$f"; done
