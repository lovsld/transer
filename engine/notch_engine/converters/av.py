"""Phase-4 converters: audio (whisper), video (ffmpeg audio -> whisper),
online video (yt-dlp subtitles, else audio -> whisper)."""
import os
import re
import shutil
import subprocess
import tempfile

from ..registry import ConverterError, register
from ..providers import load_settings

MODEL = os.environ.get("NOTCH_WHISPER_MODEL",
                       os.path.expanduser("~/notch-drop/models/ggml-medium-q5_0.bin"))


def _whisper_bin():
    for n in ("whisper-cli", "whisper-cpp", "main"):
        p = shutil.which(n)
        if p:
            return p
    return None


def _ffmpeg():
    return shutil.which("ffmpeg")


def _mode(options):
    explicit = options.get("transcribe_mode")
    if explicit:
        return explicit
    cfg = load_settings().get("transcribe") or {}
    mode = cfg.get("mode", "local")
    # S4 A8: 已存 cloud 但没填地址 → 按 local 处理（与 Swift SettingsStore
    # 的解码归一化一致）；填了地址的不动。显式 options 优先，不归一化。
    if mode == "cloud" and not (cfg.get("base_url") or "").strip():
        return "local"
    return mode


def _transcribe(wav: str, language: str | None = None, mode: str = "local") -> str:
    if mode == "cloud":
        from ..providers import transcribe_cloud
        return transcribe_cloud(wav)
    wb = _whisper_bin()
    if not wb:
        raise ConverterError("whisper.cpp missing — install: brew install whisper-cpp")
    if not os.path.exists(MODEL):
        raise ConverterError(
            f"whisper model missing at {MODEL} — download ggml-medium-q5_0.bin from "
            "https://huggingface.co/ggerganov/whisper.cpp/resolve/main/ggml-medium-q5_0.bin")
    cmd = [wb, "-m", MODEL, "-f", wav, "-nt", "-np"]
    # S5 item 5: whisper-cli's default language is en (checked on this
    # machine's help output) — a Chinese or Japanese recording came out as
    # English. Default to `-l auto`; the user's explicit language wins.
    cmd += ["-l", language or "auto"]
    r = subprocess.run(cmd, capture_output=True, text=True, timeout=1800)
    if r.returncode != 0:
        raise ConverterError(f"whisper failed: {r.stderr.strip()[-300:]}")
    return r.stdout.strip()


def _to_wav16k(src: str) -> str:
    ff = _ffmpeg()
    if not ff:
        raise ConverterError("ffmpeg missing — install: brew install ffmpeg")
    out = tempfile.mktemp(suffix=".wav", prefix="notchdrop_")
    r = subprocess.run([ff, "-y", "-loglevel", "error", "-i", src,
                        "-vn", "-ac", "1", "-ar", "16000", out],
                       capture_output=True, text=True)
    if r.returncode != 0:
        raise ConverterError(f"ffmpeg audio extract failed: {r.stderr.strip()[-300:]}")
    return out


@register("audio")
def audio(target: str, options: dict, progress) -> str:
    if not os.path.exists(target):
        raise ConverterError(f"file not found: {target}")
    wav = _to_wav16k(target)
    try:
        return _transcribe(wav, options.get("language"), _mode(options))
    finally:
        os.remove(wav)


@register("video")
def video(target: str, options: dict, progress) -> str:
    if not os.path.exists(target):
        raise ConverterError(f"file not found: {target}")
    wav = _to_wav16k(target)
    try:
        return _transcribe(wav, options.get("language"), _mode(options))
    finally:
        os.remove(wav)


_VTT_TIME = re.compile(r"^\d{2}:")


@register("online")
def online(target: str, options: dict, progress) -> str:
    ytdlp = shutil.which("yt-dlp")
    if not ytdlp:
        raise ConverterError("yt-dlp missing — install: brew install yt-dlp")
    tmpd = tempfile.mkdtemp(prefix="notchdrop_online_")
    r = subprocess.run([ytdlp, "--skip-download", "--write-subs", "--write-auto-subs",
                        "--sub-langs", "zh.* ,ja.*,en.*", "--sub-format", "vtt",
                        "-o", os.path.join(tmpd, "sub"), target],
                       capture_output=True, text=True, timeout=600)
    vtts = [f for f in os.listdir(tmpd) if f.endswith(".vtt")]
    if vtts:
        lines, seen = [], set()
        with open(os.path.join(tmpd, sorted(vtts)[0]), encoding="utf-8") as f:
            for line in f:
                line = line.strip()
                if not line or _VTT_TIME.match(line) or line in ("WEBVTT",) or line.startswith(("Kind:", "Language:")):
                    continue
                if line not in seen:
                    seen.add(line)
                    lines.append(line)
        shutil.rmtree(tmpd)
        if lines:
            return "\n".join(lines)
    # no subtitles: download audio and transcribe
    wav = os.path.join(tmpd, "a.wav")
    r2 = subprocess.run([ytdlp, "-f", "bestaudio[ext=m4a]/bestaudio/best",
                         "-x", "--audio-format", "wav", "-o", wav, target],
                        capture_output=True, text=True, timeout=1800)
    if r2.returncode != 0 or not os.path.exists(wav):
        shutil.rmtree(tmpd)
        raise ConverterError(f"yt-dlp audio failed: {r2.stderr.strip()[-300:]}")
    try:
        return _transcribe(wav, options.get("language"), _mode(options))
    finally:
        shutil.rmtree(tmpd, ignore_errors=True)