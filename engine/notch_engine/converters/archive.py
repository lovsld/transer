"""Phase-6 converters: archives (recursive, depth+size capped), mail, epub."""
import email
import os
import shutil
import subprocess
import tarfile
import tempfile
import zipfile
from email import policy

from ..registry import Cancelled, ConverterError, REGISTRY, ext_kind, register

MAX_DEPTH = 3
MAX_TOTAL = 200 * 1024 * 1024


def _recurse(path: str, opts: dict, depth: int, budget: list) -> str:
    cancel = opts.get("_cancel")
    if cancel is not None and cancel.is_set():
        # Cancelled, not ConverterError: the per-member handler below catches
        # ConverterError and would record this as one failed file, then carry
        # on with the next one.
        raise Cancelled()
    kind = ext_kind(path)
    if kind == "unknown":
        return f"[skip: unknown type {path}]"
    size = os.path.getsize(path)
    if size > budget[0]:
        return f"[skip: {path} exceeds size budget]"
    budget[0] -= size
    if depth >= MAX_DEPTH:
        return f"[skip: {path} at max depth]"
    sub = dict(opts)
    sub["depth"] = depth + 1
    fn = REGISTRY.get(kind)
    if fn is None:
        return f"[skip: no converter for {kind}]"
    try:
        return fn(path, sub, lambda f: None)
    except ConverterError as e:
        return f"[fail: {path}: {e}]"


@register("archive")
def archive(target: str, options: dict, progress) -> str:
    if not os.path.exists(target):
        raise ConverterError(f"file not found: {target}")
    tmpd = tempfile.mkdtemp(prefix="notchdrop_arch_")
    try:
        members = []
        if zipfile.is_zipfile(target):
            with zipfile.ZipFile(target) as z:
                z.extractall(tmpd)
                members = []
                root = os.path.realpath(tmpd)
                for n in z.namelist():
                    if n.endswith("/"):
                        continue
                    # Path-traversal guard: `../` entries and absolute paths
                    # must not escape the extraction dir (zipfile.extractall
                    # keeps them, unlike tarfile's data filter).
                    p = os.path.realpath(os.path.join(tmpd, n))
                    if p != root and not p.startswith(root + os.sep):
                        continue  # silently skip escapees
                    members.append(p)
        elif tarfile.is_tarfile(target):
            with tarfile.open(target) as t:
                t.extractall(tmpd, filter="data")
                members = [os.path.join(tmpd, m.name) for m in t.getmembers() if m.isfile()]
        elif target.endswith(".gz") and not target.endswith(".tar.gz"):
            import gzip
            out = os.path.join(tmpd, os.path.basename(target)[:-3])
            with gzip.open(target, "rb") as src, open(out, "wb") as dst:
                shutil.copyfileobj(src, dst)
            members = [out]
        else:
            raise ConverterError(f"unsupported archive: {target}")
        budget = [MAX_TOTAL]
        parts = []
        for m in sorted(members):
            parts.append(f"--- {os.path.basename(m)} ---\n" + _recurse(m, options, 0, budget))
        return "\n\n".join(parts)
    finally:
        shutil.rmtree(tmpd, ignore_errors=True)


@register("mail")
def mail(target: str, options: dict, progress) -> str:
    if not os.path.exists(target):
        raise ConverterError(f"file not found: {target}")
    if target.endswith(".msg"):
        try:
            import extract_msg
        except ImportError:
            raise ConverterError("extract_msg missing — .venv/bin/pip install extract_msg")
        m = extract_msg.Message(target)
        parts = [f"From: {m.sender}\nSubject: {m.subject}\n\n{m.body or ''}"]
        tmpd = tempfile.mkdtemp(prefix="notchdrop_mail_")
        try:
            for i, a in enumerate(m.attachments):
                p = os.path.join(tmpd, f"att{i}_{os.path.basename(a.longFilename or 'att')}")
                with open(p, "wb") as f:
                    f.write(a.data)
                parts.append(f"--- {os.path.basename(p)} ---\n" + _recurse(p, options, 0, [MAX_TOTAL]))
        finally:
            shutil.rmtree(tmpd, ignore_errors=True)
        return "\n\n".join(parts)
    with open(target, "rb") as f:
        msg = email.message_from_binary_file(f, policy=policy.default)
    body = ""
    attachments = []
    for part in msg.walk():
        if part.get_content_maintype() == "multipart":
            continue
        fn = part.get_filename()
        if fn:
            attachments.append((fn, part.get_payload(decode=True) or b""))
        elif part.get_content_type().startswith("text/"):
            body += part.get_content()
    if not body:
        body = "(no text body)"
    parts = [f"From: {msg.get('From')}\nSubject: {msg.get('Subject')}\n\n{body}"]
    tmpd = tempfile.mkdtemp(prefix="notchdrop_mail_")
    try:
        for fn, data in attachments:
            p = os.path.join(tmpd, os.path.basename(fn))  # basename: no ../ escape
            with open(p, "wb") as f:
                f.write(data)
            parts.append(f"--- {fn} ---\n" + _recurse(p, options, 0, [MAX_TOTAL]))
    finally:
        shutil.rmtree(tmpd, ignore_errors=True)
    return "\n\n".join(parts)


@register("epub")
def epub(target: str, options: dict, progress) -> str:
    if not os.path.exists(target):
        raise ConverterError(f"file not found: {target}")
    pandoc = shutil.which("pandoc")
    if pandoc:
        r = subprocess.run([pandoc, "-f", "epub", "-t", "markdown", target],
                           capture_output=True, text=True)
        if r.returncode == 0 and r.stdout.strip():
            return r.stdout
    raise ConverterError(f"pandoc epub failed: {r.stderr.strip()[-200:] if pandoc else 'pandoc missing'}")