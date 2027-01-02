"""Provider config for vision / transcription / summary capabilities.

OpenAI-compatible: base_url + api_key + model. Keys live in the macOS
keychain (service io.lovsld.notchdrop); env vars override. Never log a key.
No personal defaults: an unconfigured capability raises a readable error.
"""
import json
import os
import subprocess
import sys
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

    # S5 item 4: OCR continuation limits.
    _MAX_CONTINUATIONS = 3
    _CONTINUE_TAIL = 400

    def _chat_once(self, messages, max_tokens: int):
        """One request. Returns (content, finish_reason); finish_reason is
        None when the service omits the field. Usage is recorded per call —
        every continuation is a paid call."""
        body = json.dumps({"model": self.model, "messages": messages,
                           "max_tokens": max_tokens}).encode()
        req = urllib.request.Request(
            self.base_url + "/chat/completions", data=body,
            headers={"Content-Type": "application/json",
                     "Authorization": "Bearer " + self.api_key})
        with urllib.request.urlopen(req, timeout=120) as resp:
            data = json.load(resp)
        choice = data["choices"][0]
        content = choice["message"]["content"] or ""
        tokens = (data.get("usage") or {}).get("total_tokens") or estimate_tokens(content)
        _record_usage(self.capability, self.model, tokens)
        return content, choice.get("finish_reason")

    def chat(self, messages, max_tokens: int = 1200) -> str:
        content, _fr = self._chat_once(messages, max_tokens)
        return content

    def chat_ocr(self, messages, max_tokens: int = 1200):
        """S5 item 4: transcription/OCR that checks `finish_reason`.

        "length" (max_tokens exhausted) means the page was cut off: continue
        up to _MAX_CONTINUATIONS times, each continuation carrying the text
        produced so far, and merge with the repeated tail removed (a service
        may or may not repeat it — both shapes are covered by tests).
        Returns (text, complete). When the service omits finish_reason
        entirely, the response is treated as complete — but the omission is
        recorded (PLAN: 没有这个字段时按正常结束处理，但记录下来).
        """
        content, fr = self._chat_once(messages, max_tokens)
        continuations = 0
        while fr == "length" and continuations < self._MAX_CONTINUATIONS:
            continuations += 1
            more = list(messages) + [
                {"role": "assistant", "content": content},
                {"role": "user",
                 "content": ("请从下面这段的结尾继续输出剩下的内容，"
                             "不要重复已给出的部分：\n"
                             + content[-self._CONTINUE_TAIL:])},
            ]
            piece, fr = self._chat_once(more, max_tokens)
            content = _merge_continuation(content, piece)
        if fr is None:
            sys.stderr.write("note: finish_reason missing from response — "
                             "treated as complete\n")
            sys.stderr.flush()
        return content, fr != "length"


def _merge_continuation(prev: str, cont: str) -> str:
    """S5 item 4: a continuation may repeat the tail of the previous segment.
    Remove the longest overlap (a suffix of prev equal to a prefix of cont);
    with no overlap, concatenate as-is. The scan is capped so a pathological
    long text cannot make merging O(n²) over megabytes."""
    max_k = min(len(prev), len(cont), 2000)
    for k in range(max_k, 0, -1):
        if prev.endswith(cont[:k]):
            return prev + cont[k:]
    return prev + cont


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
        data = _json.load(resp)
    text = data.get("text", "")
    # S5 item 5: 云端转写也上报用量——预算账本（Swift Gateway）要看得见
    # 云端转写的花费。服务返回 usage 就用服务的；没有就按结果文本估算
    # （与 chat 路径同一约定）。
    model = cfg.get("model") or "whisper-1"
    tokens = (data.get("usage") or {}).get("total_tokens") or estimate_tokens(text)
    _record_usage("transcribe", model, tokens)
    return text