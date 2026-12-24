#!/bin/sh
# Mac / Linux: lần đầu cài đặt, các lần sau mở thẳng app.
set -e
cd "$(dirname "$0")"
if [ ! -f .venv/da_cai ] || [ requirements.lock -nt .venv/da_cai ]; then
  python3 -c 'import sys; sys.exit(sys.version_info < (3, 11))' || { echo "Cần Python 3.11 trở lên: https://www.python.org/downloads/"; exit 1; }
  python3 -m venv .venv
  .venv/bin/python -m pip install --require-hashes -r requirements.lock
  touch .venv/da_cai
fi
exec .venv/bin/python -m photopicker "$@"
