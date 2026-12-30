#!/bin/bash
# Run engine unit tests with the engine venv (or NOTCH_ENGINE_DIR's venv).
# The engine uses PEP 604 unions (`str | None`) → needs Python ≥ 3.10, but a
# bare `python3` can resolve to the 3.9 CommandLineTools/Xcode shim (PATH
# order decides), so probe for a suitable interpreter when the venv is old.
set -eu
cd "$(dirname "$0")/.."
ok() { "$1" -c 'import sys; sys.exit(0 if sys.hexversion >= 0x030a0000 else 1)' >/dev/null 2>&1; }
PY="${NOTCH_ENGINE_DIR:-engine}/.venv/bin/python"
if [ ! -x "$PY" ] || ! ok "$PY"; then
  for cand in python3 /opt/homebrew/bin/python3 /usr/local/bin/python3 \
              python3.13 python3.12 python3.11 python3.10; do
    if command -v "$cand" >/dev/null 2>&1 && ok "$cand"; then PY="$cand"; break; fi
  done
fi
exec "$PY" -m unittest discover -s engine/tests -v