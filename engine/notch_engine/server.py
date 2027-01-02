"""Engine main loop: read JSON-line requests from stdin, answer on stdout.

Concurrency (DESIGN_RAG.md §4): the main loop only reads lines and dispatches;
each task runs on a worker thread (converters are blocking subprocess/HTTP
calls). stdout writes are lock-guarded so lines stay intact. Requests may be
in flight concurrently; `cancel` sets an event the workers check between
steps. Model usage inside converters is accumulated per worker thread in
providers and drained as `usage` events just before each task's end message,
so Swift's Gateway stays the one budget ledger.
"""
import sys
import threading
from concurrent.futures import ThreadPoolExecutor

from . import converters  # noqa: F401 — populates REGISTRY
from . import providers
from .protocol import BLANK, EOF, BadLine, emit, read_line
from .registry import REGISTRY, Cancelled, ConverterError

MAX_WORKERS = 4
_executor = ThreadPoolExecutor(max_workers=MAX_WORKERS)
_cancels: dict = {}  # id -> threading.Event
_lock = threading.Lock()


def _emit(obj: dict) -> None:
    with _lock:
        emit(obj)


def _drain_usage(mid) -> None:
    for cap, model, calls, tokens in providers.drain_usage():
        _emit({"id": mid, "kind": "usage", "capability": cap, "model": model,
               "calls": calls, "tokens": tokens})


def _end(mid, obj: dict) -> None:
    """Emit a task's final message. Usage goes out first: Swift's Gateway books
    the tokens before it sees the task finish, so a task that fails or is
    cancelled still costs what it spent."""
    _drain_usage(mid)
    _emit(obj)


def _convert(mid: str, msg: dict, cancel: threading.Event) -> None:
    target = msg.get("target", "")
    opts = dict(msg.get("options") or {})
    ckind = opts.get("kind") or target
    fn = REGISTRY.get(ckind)
    if fn is None:
        _emit({"id": mid, "kind": "error",
               "reason": f"no converter for {ckind!r} (registered: {sorted(REGISTRY)})"})
        # The main loop registered a cancel flag for this id; without this pop
        # it stays in _cancels forever, and a later id that reuses the number
        # inherits a stale event.
        _cancels.pop(mid, None)
        return
    opts["_cancel"] = cancel
    try:
        # Checked before any work: the cancel may have arrived while this task
        # sat in the pool's queue, before a worker ever picked it up.
        if cancel.is_set():
            _end(mid, {"id": mid, "kind": "cancelled"})
            return
        text = fn(target, opts, lambda frac: _emit({"kind": "progress", "id": mid, "frac": frac}))
        if cancel.is_set():
            _end(mid, {"id": mid, "kind": "cancelled"})
            return
        if opts.get("summarize"):
            text += "\n\n## 总结\n" + providers.summary_provider().chat(
                [{"role": "user", "content": "用中文用三五句话总结以下内容:\n" + text[:6000]}],
                max_tokens=400)
        _end(mid, {"id": mid, "kind": "result", "text": text})
    except Cancelled:
        _end(mid, {"id": mid, "kind": "cancelled"})
    except ConverterError as e:
        _end(mid, {"id": mid, "kind": "error", "reason": str(e)})
    except Exception as e:  # noqa: BLE001 — report, never crash the loop
        _end(mid, {"id": mid, "kind": "error", "reason": f"{type(e).__name__}: {e}"})
    finally:
        # Usually empty — _end already drained. Catches a raise inside _end.
        _drain_usage(mid)
        _cancels.pop(mid, None)


def _handle_keys(msg: dict) -> None:
    """S4 B6: store the keys the app delivered over stdin. A missing or
    non-object `keys` field clears the map — the app resends at every
    start, so a stale key from a previous session must not linger."""
    keys = msg.get("keys")
    providers.set_delivered_keys(keys if isinstance(keys, dict) else {})


def main() -> None:
    while True:
        msg = read_line()
        if isinstance(msg, EOF):
            break
        if isinstance(msg, BLANK):
            continue
        if isinstance(msg, BadLine):
            # Length only — never the content (log rule).
            sys.stderr.write(f"bad request line, {msg.length} bytes\n")
            sys.stderr.flush()
            continue
        kind = msg.get("kind")
        mid = msg.get("id")
        if kind == "ping":
            _emit({"kind": "pong", "id": mid})
        elif kind == "keys":
            # S4 B6: the app hands its API keys over stdin at startup —
            # no response line (the app does not wait for one), and the
            # values never touch argv/env/logs.
            _handle_keys(msg)
        elif kind == "convert":
            # Registered HERE, in the main loop, not inside the worker: a
            # cancel that arrives before the pool picks the task up would
            # otherwise find no entry and be dropped.
            cancel = threading.Event()
            _cancels[mid] = cancel
            _executor.submit(_convert, mid, msg, cancel)
        elif kind == "cancel":
            ev = _cancels.get(mid)
            if ev:
                ev.set()
        else:
            _emit({"id": mid, "kind": "error", "reason": f"unknown kind {kind!r}"})


if __name__ == "__main__":
    main()