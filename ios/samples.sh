#!/bin/sh
# Ảnh mẫu công khai của OpenCV và dlib, chỉ dùng khi chạy test nên không để trong repo.
set -e
mkdir -p "$1"
cd "$1"
CV=https://raw.githubusercontent.com/opencv/opencv/4.12.0/samples/data
DLIB=https://raw.githubusercontent.com/davisking/dlib/v19.24/examples/faces
for f in home messi5 fruits building aloeL aloeR lena; do curl -sfL --retry 3 -o $f.jpg $CV/$f.jpg; done
for f in 2007_007763 2008_002079 2008_002470 2008_004176 2008_007676 2009_004587 bald_guys; do
  curl -sfL --retry 3 -o $f.jpg $DLIB/$f.jpg
done
