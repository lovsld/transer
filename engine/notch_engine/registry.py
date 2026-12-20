"""Converter registry. Converters register by kind key; the router picks one
by extension/UTI/URL. New formats only add an entry here — no router/UI changes.

A converter is callable: (target: str, options: dict, emit_progress) -> str
It raises ConverterError with a human-readable reason on failure.
"""
from typing import Callable, Dict


class ConverterError(Exception):
    pass


REGISTRY: Dict[str, Callable] = {}


def register(kind: str):
    def deco(fn: Callable) -> Callable:
        REGISTRY[kind] = fn
        return fn
    return deco