"""Phase-3 converters: image (vision model), pdf (text layer or scan), url (readability)."""
import base64
import os
import re
import tempfile
import shutil

from .. import proc
from ..registry import Cancelled, ConverterError, register
from ..providers import vision_provider


@register("image")
def image(target: str, options: dict, progress) -> str:
    if not os.path.exists(target):
        raise ConverterError(f"file not found: {target}")
    with open(target, "rb") as f:
        b64 = base64.b64encode(f.read()).decode()
    ext = os.path.splitext(target)[1].lstrip(".").lower()
    mime = {"jpg": "jpeg", "jpeg": "jpeg", "png": "png", "gif": "gif",
            "webp": "webp", "heic": "heic"}.get(ext, "png")
    p = vision_provider()
    # S5 item 4: check finish_reason — a truncated transcription (max_tokens
    # exhausted) used to look identical to a complete one. Continuations
    # happen inside chat_ocr; a page that is STILL cut off gets the marker.
    # (图片单独拖入与扫描版 PDF 是两段代码，都要改。)
    text, complete = p.chat_ocr([{
        "role": "user",
        "content": [
            {"type": "text", "text": "逐字转录图中所有文字,保持原语言与换行,不要解释。"},
            {"type": "image_url", "image_url": {"url": f"data:image/{mime};base64,{b64}"}},
        ],
    }])
    if not complete:
        text += "\n\n[内容可能不完整]"
    return text


def _which(*names):
    for n in names:
        p = shutil.which(n)
        if p:
            return p
    return None


@register("pdf")
def pdf(target: str, options: dict, progress) -> str:
    if not os.path.exists(target):
        raise ConverterError(f"file not found: {target}")
    # S5 item 6: every external command goes through the shared runner —
    # cancel reaches it, a timeout caps it, and the process group dies
    # together. (pdftotext/pdftoppm had no timeout before.)
    cancel = options.get("_cancel")
    pdftotext = _which("pdftotext")
    if not pdftotext:
        raise ConverterError("poppler missing — install: brew install poppler")
    r = proc.run([pdftotext, target, "-"], cancel=cancel, timeout=120)
    text = (r.stdout or "").strip()
    if text:
        return text
    # scan: rasterize pages, OCR each through the vision model.
    # Per-task temp dir: two concurrent PDF conversions no longer collide.
    pdftoppm = _which("pdftoppm")
    if not pdftoppm:
        raise ConverterError("poppler missing (pdftoppm) — install: brew install poppler")
    tmpd = tempfile.mkdtemp(prefix="notchdrop_pdf_")
    try:
        out = proc.run([pdftoppm, "-png", "-r", "150", target,
                        os.path.join(tmpd, "page")],
                       cancel=cancel, timeout=300)
        pages = sorted(p for p in os.listdir(tmpd) if p.endswith(".png"))
        if not pages:
            raise ConverterError(f"no text layer and no pages rasterized: {r.stderr.strip()[:200]}")
        p = vision_provider()
        parts = []
        cancel = options.get("_cancel")
        for i, pg in enumerate(pages, 1):
            if cancel is not None and cancel.is_set():
                raise Cancelled()
            with open(os.path.join(tmpd, pg), "rb") as f:
                b64 = base64.b64encode(f.read()).decode()
            # S5 item 4: per-page truncation check; a page that is still cut
            # off after the continuations is marked, not passed off as whole.
            page_text, complete = p.chat_ocr([{
                "role": "user",
                "content": [
                    {"type": "text", "text": "逐字转录图中所有文字,保持原语言,不要解释。"},
                    {"type": "image_url", "image_url": {"url": f"data:image/png;base64,{b64}"}},
                ],
            }])
            if not complete:
                page_text += "\n[本页可能不完整]"
            parts.append(f"--- page {i} ---\n" + page_text)
        return "\n\n".join(parts)
    finally:
        shutil.rmtree(tmpd, ignore_errors=True)


@register("url")
def url(target: str, options: dict, progress) -> str:
    import trafilatura
    downloaded = trafilatura.fetch_url(target)
    if downloaded:
        text = trafilatura.extract(downloaded, include_comments=False) or ""
        if len(text.strip()) >= 200:
            return text
    # fallback: headless browser DOM dump
    chrome = "/Applications/Google Chrome.app/Contents/MacOS/Google Chrome"
    if os.path.exists(chrome):
        # S5 item 6: shared runner — cancel now reaches the browser, and a
        # timeout raises a readable ConverterError instead of leaking the
        # raw TimeoutExpired.
        r = proc.run([chrome, "--headless", "--disable-gpu", "--dump-dom", target],
                     cancel=options.get("_cancel"), timeout=60)
        dom = r.stdout or ""
        text = re.sub(r"<script.*?</script>|<style.*?</style>", "", dom, flags=re.S)
        text = re.sub(r"<[^>]+>", " ", text)
        text = re.sub(r"\s+", " ", text).strip()
        if len(text) >= 200:
            return text
    raise ConverterError(f"no readable body for {target} (trafilatura empty, headless unavailable/short)")