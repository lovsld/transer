"""Phase-1 fake converter: random duration, random failure. Replaced per-format in phase 2+."""
import random
import time

from ..registry import ConverterError, register


@register("fake")
def fake(target: str, options: dict, progress) -> str:
    time.sleep(random.uniform(0.5, 2.0))
    if random.random() < 0.2:
        raise ConverterError(f"fake converter: random failure for {target}")
    progress(1.0)
    return f"# fake conversion\nsource: {target}\n"