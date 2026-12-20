"""JSON-lines protocol helpers. One JSON object per line, both directions.

Swift -> engine:  {"id": N, "kind": "convert"|"ping", "target": ..., "options": {...}}
engine -> Swift:  {"id": N, "kind": "result", "text": ...}
                  {"kind": "progress", "id": N, "frac": 0..1}
                  {"id": N, "kind": "error", "reason": ...}
                  {"kind": "pong", "id": N}

Log rule: never put API keys or file bodies in stderr logs.
"""
import json
import sys


def emit(obj: dict) -> None:
    sys.stdout.write(json.dumps(obj, ensure_ascii=False) + "\n")
    sys.stdout.flush()


def read_line():
    line = sys.stdin.readline()
    if not line:
        return None
    line = line.strip()
    if not line:
        return None
    try:
        return json.loads(line)
    except json.JSONDecodeError:
        return None