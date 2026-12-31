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


class EOF:
    """stdin closed — the only reason the main loop should exit."""


class BLANK:
    """An empty line. Ignore it and keep reading."""


class BadLine:
    """A line that is not a JSON object. `length` is for the log; the content
    is never logged (log rule: no keys, no file bodies)."""

    def __init__(self, length: int):
        self.length = length


def read_line():
    """Read one request line.

    Returns the parsed object, or EOF / BLANK / BadLine. The old version
    returned None for all four, so a single blank line or malformed request
    ended the engine instead of being skipped.
    """
    line = sys.stdin.readline()
    if not line:
        return EOF()
    stripped = line.strip()
    if not stripped:
        return BLANK()
    try:
        obj = json.loads(stripped)
    except json.JSONDecodeError:
        return BadLine(len(stripped))
    if not isinstance(obj, dict):
        return BadLine(len(stripped))
    return obj