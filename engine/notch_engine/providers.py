"""Provider config for vision / transcription / summary capabilities.

OpenAI-compatible: base_url + api_key + model. Keys live in the macOS
keychain (service io.lovsld.notchdrop); env vars override. Never log a key.
No personal defaults: an unconfigured capability raises a readable error.
"""
import json
import os
import subprocess
import threading
import urllib.request

from .registry import ConverterError

KEYCHAIN_SERVICE = "io.lovsld.notchdrop"

# S4 B6: keys the app handed us over stdin at startup ({"kind":"keys",
# "keys":{account: value}}). Checked BEFORE shelling out to `security` —
# that old path could raise an authorization dialog or time out after 5 s,
# and the app's ad-hoc signature changes with every build, so the keychain
# ACL the `security` child process matches against is not stable. The
# values arrive on the stdin pipe only: never argv, never the environment,
# never logged. Replaced wholesale on every delivery — the app resends at
# every start, and a stale key from a previous session must not linger.
_delivered_keys: dict = {}


def set_delivered_keys(keys) -> None:
    global _delivered_keys
    _delivered_keys = {k: v for k, v in (keys or {}).items()
                       if isinstance(k, str) and isinstance(v, str)}


def delivered_keys() -> dict:
    return dict(_delivered_keys)


def keychain_get(account: str):
    delivered = _delivered_keys.get(account)
    if delivered:
        return delivered
    try:
        r = subprocess.run(["security", "find-generic-password", "-s", KEYCHAIN_SERVICE,
                            "-a", account, "-w"], capture_output=True, text=True, timeout=5)
    except Exception:
        return None
    return r.stdout.strip() if r.returncode == 0 else None


"""Usage accumulator: converters call chat() deep inside; the server drains
this after each task and emits `usage` events so Swift's Gateway remains the
single budget ledger (DESIGN_RAG.md §4). Tokens estimated when the server
omits usage fields.

Per-thread, not one global list: tasks run concurrently on the pool's worker
threads, and a shared list lets whichever task finishes first book the other's
spend. Each worker accumulates into its own bucket and drains only that.
"""
_local = threading.local()
_usage_lock = threading.Lock()


def _bucket() -> list:
    b = getattr(_local, "usage", None)
    if b is None:
        b = []
        _local.usage = b
    return b


def _record_usage(capability: str, model: str, tokens: int) -> None:
    with _usage_lock:
        _bucket().append((capability, model, 1, tokens))


def drain_usage():
    with _usage_lock:
        b = _bucket()
        out = list(b)
        b.clear()
        return out


def estimate_tokens(s: str) -> int:
    cjk = sum(1 for ch in s if 0x3000 <= ord(ch) <= 0x9FFF or 0xAC00 <= ord(ch) <= 0xD7AF)
    return cjk + max(1, (len(s) - cjk) // 4)


class Provider:
    def __init__(self, base_url: str, api_key: str, model: str, capability: str = "chat"):
        self.base_url = base_url.rstrip("/")
        self.api_key = api_key
        self.model = model
        self.capability = capability

    def chat(self, messages, max_tokens: int = 1200) -> str:
        body = json.dumps({"model": self.model, "messages": messages,
                           "max_tokens": max_tokens}).encode()
        req = urllib.request.Request(
            self.base_url + "/chat/completions", data=body,
            headers={"Content-Type": "application/json",
                     "Authorization": "Bearer " + self.api_key})
        with urllib.request.urlopen(req, timeout=120) as resp:
            data = json.load(resp)
        content = data["choices"][0]["message"]["content"]
        tokens = (data.get("usage") or {}).get("total_tokens") or estimate_tokens(content)
        _record_usage(self.capability, self.model, tokens)
        return content


SETTINGS_PATH = os.path.expanduser(
    "~/Library/Application Support/NotchDrop/settings.json")


def settings_path() -> str:
    """S4 A1: NOTCH_SETTINGS_PATH overrides the default here and in Swift's
    SettingsStore.url (which honors the same variable), so the app and the
    engine never read different files — and tests point both at a temp dir
    instead of the user's real settings."""
    env = os.environ.get("NOTCH_SETTINGS_PATH")
    if env:
        return env
    return SETTINGS_PATH


def load_settings() -> dict:
    try:
        import json as _json
        with open(settings_path()) as f:
            return _json.load(f)
    except Exception:
        return {}


def _cap(name: str) -> Provider:
    """Provider for a capability, purely settings/env/keychain driven —
    no personal defaults (no hostname, no magic key). Missing base_url
    surfaces as a readable error at call time, not a silent guess."""
    cfg = load_settings().get(name) or {}
    up = name.upper()
    base = cfg.get("base_url") or os.environ.get(f"NOTCH_{up}_BASE_URL") or ""
    key = os.environ.get(f"NOTCH_{up}_KEY") or keychain_get(f"{name}-key") or ""
    model = cfg.get("model") or os.environ.get(f"NOTCH_{up}_MODEL") or ""
    return Provider(base, key, model, capability=name)


def _check(p: Provider, name: str) -> Provider:
    if not p.base_url or not p.model:
        raise ConverterError(
            f"{name} capability not configured — set base_url and model "
            f"in settings.json (or NOTCH_{name.upper()}_BASE_URL/_MODEL)")
    return p


def vision_provider() -> Provider:
    return _check(_cap("vision"), "vision")


def summary_provider() -> Provider:
    return _check(_cap("summary"), "summary")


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