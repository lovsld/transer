"""Provider config for vision / transcription / summary capabilities.

OpenAI-compatible: base_url + api_key + model. Keys live in the macOS
keychain (service io.lovsld.notchdrop); env vars override. Never log a key.
"""
import json
import os
import subprocess
import urllib.request

KEYCHAIN_SERVICE = "io.lovsld.notchdrop"


def keychain_get(account: str):
    try:
        r = subprocess.run(["security", "find-generic-password", "-s", KEYCHAIN_SERVICE,
                            "-a", account, "-w"], capture_output=True, text=True, timeout=5)
    except Exception:
        return None
    return r.stdout.strip() if r.returncode == 0 else None


class Provider:
    def __init__(self, base_url: str, api_key: str, model: str):
        self.base_url = base_url.rstrip("/")
        self.api_key = api_key
        self.model = model

    def chat(self, messages, max_tokens: int = 1200) -> str:
        body = json.dumps({"model": self.model, "messages": messages,
                           "max_tokens": max_tokens}).encode()
        req = urllib.request.Request(
            self.base_url + "/chat/completions", data=body,
            headers={"Content-Type": "application/json",
                     "Authorization": "Bearer " + self.api_key})
        with urllib.request.urlopen(req, timeout=120) as resp:
            data = json.load(resp)
        return data["choices"][0]["message"]["content"]


SETTINGS_PATH = os.path.expanduser(
    "~/Library/Application Support/NotchDrop/settings.json")


def load_settings() -> dict:
    try:
        import json as _json
        with open(SETTINGS_PATH) as f:
            return _json.load(f)
    except Exception:
        return {}


def _cap(name: str, default_base: str, default_model: str) -> Provider:
    cfg = load_settings().get(name) or {}
    return Provider(
        cfg.get("base_url") or os.environ.get(f"NOTCH_{name.upper()}_BASE_URL", default_base),
        os.environ.get(f"NOTCH_{name.upper()}_KEY") or keychain_get(f"{name}-key") or "1993",
        cfg.get("model") or os.environ.get(f"NOTCH_{name.upper()}_MODEL", default_model),
    )


def vision_provider() -> Provider:
    return Provider(
        os.environ.get("NOTCH_VISION_BASE_URL",
                       "http://lovslds-macbook-pro.taile9674b.ts.net:8000/v1"),
        os.environ.get("NOTCH_VISION_KEY") or keychain_get("vision") or "1993",
        # VLM model (Qwen3.8-Flash-Next-…-vlm) 507s when RAM-tight; Qwen4 OCRs CJK/EN/JP fine.
        os.environ.get("NOTCH_VISION_MODEL", "Qwen4-35B-A3B-Unbound-MLX-8bit"),
    )


def summary_provider() -> Provider:
    return _cap("summary", "http://lovslds-macbook-pro.taile9674b.ts.net:8000/v1",
                "Qwen4-35B-A3B-Unbound-MLX-8bit")


def transcribe_cloud(path: str) -> str:
    """OpenAI-compatible /audio/transcriptions for cloud transcription mode."""
    cfg = load_settings().get("transcribe") or {}
    base = (cfg.get("base_url") or "").rstrip("/")
    if not base:
        raise RuntimeError("transcribe cloud mode needs base_url in settings")
    key = keychain_get("transcribe-key") or ""
    import json as _json
    import urllib.request
    import mimetypes
    boundary = "notchdrop"
    with open(path, "rb") as f:
        blob = f.read()
    body = (f"--{boundary}\r\nContent-Disposition: form-data; name=\"file\"; "
            f"filename=\"a.wav\"\r\nContent-Type: audio/wav\r\n\r\n").encode() + blob + \
        f"\r\n--{boundary}\r\nContent-Disposition: form-data; name=\"model\"\r\n\r\n" \
        f"{cfg.get('model') or 'whisper-1'}\r\n--{boundary}--\r\n".encode()
    req = urllib.request.Request(base + "/audio/transcriptions", data=body,
                                 headers={"Content-Type": f"multipart/form-data; boundary={boundary}",
                                          "Authorization": "Bearer " + key})
    with urllib.request.urlopen(req, timeout=600) as resp:
        return _json.load(resp).get("text", "")