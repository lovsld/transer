"""Converter registry. Converters register by kind key; the router picks one
by extension/UTI/URL. New formats only add an entry here — no router/UI changes.

A converter is callable: (target: str, options: dict, emit_progress) -> str
It raises ConverterError with a human-readable reason on failure.
"""
import os
from typing import Callable, Dict


class ConverterError(Exception):
    pass


class Cancelled(Exception):
    """The task was cancelled.

    Deliberately NOT a ConverterError: the server's handler turns a
    ConverterError into an `error` event with a reason, so a cancellation
    raised as one would reach Swift as a failure. Archive recursion used to
    raise ConverterError("cancelled") and its per-file handler swallowed it as
    one failed member, then carried on with the next file.
    """


REGISTRY: Dict[str, Callable] = {}

_EXT_KIND = {
    "txt": "text", "md": "text", "markdown": "text", "csv": "text", "tsv": "text",
    "json": "text", "log": "text", "py": "text", "js": "text", "ts": "text",
    "swift": "text", "sh": "text", "rb": "text", "go": "text", "rs": "text",
    "yaml": "text", "yml": "text", "toml": "text", "xml": "text",
    "docx": "office", "xlsx": "office", "pptx": "office", "html": "office", "htm": "office",
    "pdf": "pdf", "png": "image", "jpg": "image", "jpeg": "image", "gif": "image",
    "webp": "image", "heic": "image", "mp3": "audio", "wav": "audio", "m4a": "audio",
    "flac": "audio", "mp4": "video", "mov": "video", "mkv": "video",
    "epub": "epub", "eml": "mail", "msg": "mail",
    "zip": "archive", "tar": "archive", "gz": "archive", "tgz": "archive",
    "bz2": "archive", "xz": "archive", "rar": "archive", "7z": "archive",
}


def ext_kind(path: str) -> str:
    ext = os.path.splitext(path)[1].lstrip(".").lower()
    return _EXT_KIND.get(ext, "unknown")


def register(kind: str):
    def deco(fn: Callable) -> Callable:
        REGISTRY[kind] = fn
        return fn
    return deco