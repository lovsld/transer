#!/bin/bash
# Run engine unit tests with the engine venv (or NOTCH_ENGINE_DIR's venv).
set -eu
cd "$(dirname "$0")/.."
PY="${NOTCH_ENGINE_DIR:-engine}/.venv/bin/python"
[ -x "$PY" ] || PY=python3
exec "$PY" -m unittest discover -s engine/tests -v