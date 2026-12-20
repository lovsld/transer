"""Engine main loop: read JSON-line requests from stdin, answer on stdout."""
import sys

from . import converters  # noqa: F401 — populates REGISTRY
from .protocol import emit, read_line
from .registry import REGISTRY, ConverterError


def main() -> None:
    while True:
        msg = read_line()
        if msg is None:
            break
        kind = msg.get("kind")
        mid = msg.get("id")
        if kind == "ping":
            emit({"kind": "pong", "id": mid})
        elif kind == "convert":
            target = msg.get("target", "")
            opts = msg.get("options") or {}
            ckind = opts.get("kind") or target
            fn = REGISTRY.get(ckind)
            if fn is None:
                emit({"id": mid, "kind": "error",
                      "reason": f"no converter for {ckind!r} (registered: {sorted(REGISTRY)})"})
                continue
            try:
                opts = msg.get("options") or {}
                text = fn(target, opts,
                          lambda frac: emit({"kind": "progress", "id": mid, "frac": frac}))
                if opts.get("summarize"):
                    from .providers import summary_provider
                    text += "\n\n## 总结\n" + summary_provider().chat(
                        [{"role": "user", "content": "用中文用三五句话总结以下内容:\n" + text[:6000]}],
                        max_tokens=400)
                emit({"id": mid, "kind": "result", "text": text})
            except ConverterError as e:
                emit({"id": mid, "kind": "error", "reason": str(e)})
            except Exception as e:  # noqa: BLE001 — report, never crash the loop
                emit({"id": mid, "kind": "error", "reason": f"{type(e).__name__}: {e}"})
        else:
            emit({"id": mid, "kind": "error", "reason": f"unknown kind {kind!r}"})


if __name__ == "__main__":
    main()