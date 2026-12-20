"""Phase-2 converters: plain text with encoding detection, and Office/HTML via markitdown."""
import os

from ..registry import ConverterError, register


def _decode(raw: bytes) -> str:
    for enc in ("utf-8", "gb18030", "shift_jis"):
        try:
            return raw.decode(enc)
        except UnicodeDecodeError:
            continue
    return raw.decode("utf-8", errors="replace")


@register("text")
def text(target: str, options: dict, progress) -> str:
    if not os.path.exists(target):
        raise ConverterError(f"file not found: {target}")
    with open(target, "rb") as f:
        return _decode(f.read())


@register("office")
def office(target: str, options: dict, progress) -> str:
    if not os.path.exists(target):
        raise ConverterError(f"file not found: {target}")
    try:
        from markitdown import MarkItDown
    except ImportError:
        raise ConverterError(
            "markitdown missing — install into engine venv: .venv/bin/pip install markitdown")
    try:
        return MarkItDown().convert(target).text_content
    except Exception as e:  # noqa: BLE001
        raise ConverterError(f"markitdown failed on {target}: {type(e).__name__}: {e}")