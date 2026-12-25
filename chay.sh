#!/bin/sh
# Mac / Linux: lần đầu cài đặt, các lần sau mở thẳng app.
set -e
cd "$(dirname "$0")"
if [ ! -f .venv/da_cai ] || [ requirements.lock -nt .venv/da_cai ]; then
  # Bản Python mới nhất có thể chưa có thư viện AI, nên chọn bản được hỗ trợ.
  PY=
  for p in python3.13 python3.12 python3.14 python3.11 python3; do
    if "$p" -c 'import sys, venv, ensurepip; sys.exit(not (3, 11) <= sys.version_info[:2] <= (3, 14))' 2>/dev/null; then PY=$p; break; fi
  done
  if [ -z "$PY" ]; then echo "Cần Python 3.11 đến 3.14, nên cài bản 3.13: https://www.python.org/downloads/"; exit 1; fi
  "$PY" -m venv --clear .venv
  .venv/bin/python -m pip install --require-hashes -r requirements.lock
  touch .venv/da_cai
fi
exec .venv/bin/python -m photopicker "$@"
