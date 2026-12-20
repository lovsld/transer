"""Phase-3 converters: image (vision model), pdf (text layer or scan), url (readability)."""
import base64
import os
import re
import shutil
import subprocess

from ..registry import ConverterError, register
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
    return p.chat([{
        "role": "user",
        "content": [
            {"type": "text", "text": "逐字转录图中所有文字,保持原语言与换行,不要解释。"},
            {"type": "image_url", "image_url": {"url": f"data:image/{mime};base64,{b64}"}},
        ],
    }])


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
    pdftotext = _which("pdftotext")
    if not pdftotext:
        raise ConverterError("poppler missing — install: brew install poppler")
    r = subprocess.run([pdftotext, target, "-"], capture_output=True, text=True)
    text = (r.stdout or "").strip()
    if text:
        return text
    # scan: rasterize pages, OCR each through the vision model
    pdftoppm = _which("pdftoppm")
    if not pdftoppm:
        raise ConverterError("poppler missing (pdftoppm) — install: brew install poppler")
    out = subprocess.run([pdftoppm, "-png", "-r", "150", target, "/tmp/notchdrop_pdf_page"],
                         capture_output=True, text=True)
    pages = sorted(p for p in os.listdir("/tmp")
                   if p.startswith("notchdrop_pdf_page") and p.endswith(".png"))
    if not pages:
        raise ConverterError(f"no text layer and no pages rasterized: {r.stderr.strip()[:200]}")
    p = vision_provider()
    parts = []
    for i, pg in enumerate(pages, 1):
        with open(os.path.join("/tmp", pg), "rb") as f:
            b64 = base64.b64encode(f.read()).decode()
        parts.append(f"--- page {i} ---\n" + p.chat([{
            "role": "user",
            "content": [
                {"type": "text", "text": "逐字转录图中所有文字,保持原语言,不要解释。"},
                {"type": "image_url", "image_url": {"url": f"data:image/png;base64,{b64}"}},
            ],
        }]))
        os.remove(os.path.join("/tmp", pg))
    return "\n\n".join(parts)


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
        r = subprocess.run([chrome, "--headless", "--disable-gpu", "--dump-dom", target],
                           capture_output=True, text=True, timeout=60)
        dom = r.stdout or ""
        text = re.sub(r"<script.*?</script>|<style.*?</style>", "", dom, flags=re.S)
        text = re.sub(r"<[^>]+>", " ", text)
        text = re.sub(r"\s+", " ", text).strip()
        if len(text) >= 200:
            return text
    raise ConverterError(f"no readable body for {target} (trafilatura empty, headless unavailable/short)")