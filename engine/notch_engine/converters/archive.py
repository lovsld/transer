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
# S5 item 1: file-count quota — a zip of thousands of tiny files is a bomb
# too (the byte budget never sees them). WORK_GUIDE gives no number; 1000
# members is far beyond any document folder and is recorded in the handoff.
MAX_FILES = 1000


class Budget:
    """S5 item 1: ONE quota for the whole nested conversion — total bytes,
    file count and the depth cap — shared by every archive and every mail
    attachment in the tree (PLAN: 压缩包和邮件附件共用). The old code built
    `budget = [MAX_TOTAL]` inside every archive()/attachment call and passed
    depth 0 to every member, so each nesting level restarted all three
    counters. The object travels in options["_budget"]; the current depth
    travels in options["_depth"] (per branch — siblings must not increment
    each other)."""

    def __init__(self, max_total: int = MAX_TOTAL, max_files: int = MAX_FILES,
                 max_depth: int = MAX_DEPTH):
        self.max_total = max_total
        self.max_files = max_files
        self.max_depth = max_depth
        self.remaining = max_total
        self.files = 0
        self.consumed = 0

    def charge(self, n: int) -> bool:
        """Charge n bytes; False (and no deduction) when they do not fit."""
        if n > self.remaining:
            return False
        self.remaining -= n
        self.consumed += n
        return True

    def charge_file(self) -> bool:
        """Count one member file; False when the file-count quota is full."""
        if self.files >= self.max_files:
            return False
        self.files += 1
        return True


def _recurse(path: str, opts: dict, budget: Budget) -> str:
    """Process one member. The depth is the member's own level, carried in
    opts["_depth"] by the caller (archive/mail set member depth = their own
    depth + 1); the budget is the SHARED one."""
    cancel = opts.get("_cancel")
    if cancel is not None and cancel.is_set():
        # Cancelled, not ConverterError: the per-member handler below catches
        # ConverterError and would record this as one failed file, then carry
        # on with the next one.
        raise Cancelled()
    kind = ext_kind(path)
    if kind == "unknown":
        return f"[skip: unknown type {path}]"
    depth = opts.get("_depth", 0)
    size = os.path.getsize(path)
    if size > budget.remaining:
        return f"[skip: {path} exceeds size budget]"
    if not budget.charge_file():
        return f"[skip: {path} file count budget]"
    budget.charge(size)
    # S5 item 1: the depth cap stops NESTING — a container member (archive or
    # mail, the two kinds that recurse into other members) at or beyond the
    # cap is not opened. Plain members (text, office, images…) at that depth
    # still convert: they cannot explode, and "8 层嵌套包在第 3 层停止" means
    # level 3 is the deepest level PROCESSED — its text content is level 3's
    # content. (The first cut gated every kind, which made the deepest
    # opened level convert nothing.)
    if depth >= budget.max_depth and kind in ("archive", "mail"):
        return f"[skip: {path} at max depth]"
    sub = dict(opts)
    sub["_budget"] = budget
    # The dispatched converter's OWN depth is the member's depth (a member at
    # depth m was opened by m archive levels); its members will be m+1. The
    # first cut of this incremented here as well, double-counting: only two
    # archive levels ever opened instead of MAX_DEPTH.
    sub["_depth"] = depth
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
        # S5 item 1: the SHARED quota — a nested archive (or anything else
        # dispatched from here) receives the same Budget in its options, so
        # nesting no longer restarts the counters. Members live one level
        # deeper than this archive file itself.
        budget = options.get("_budget") or Budget()
        depth = options.get("_depth", 0)
        parts = []
        for m in sorted(members):
            sub = dict(options)
            sub["_budget"] = budget
            sub["_depth"] = depth + 1
            parts.append(f"--- {os.path.basename(m)} ---\n" + _recurse(m, sub, budget))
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
        # S5 item 1: attachments share ONE budget with whatever dispatched
        # this mail (an archive, or a parent mail) — no fresh full quota.
        budget = options.get("_budget") or Budget()
        depth = options.get("_depth", 0)
        tmpd = tempfile.mkdtemp(prefix="notchdrop_mail_")
        try:
            for i, a in enumerate(m.attachments):
                p = os.path.join(tmpd, f"att{i}_{os.path.basename(a.longFilename or 'att')}")
                with open(p, "wb") as f:
                    f.write(a.data)
                sub = dict(options)
                sub["_budget"] = budget
                sub["_depth"] = depth + 1
                parts.append(f"--- {os.path.basename(p)} ---\n" + _recurse(p, sub, budget))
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
    # S5 item 1: attachments share ONE budget with the dispatcher (see the
    # .msg path above).
    budget = options.get("_budget") or Budget()
    depth = options.get("_depth", 0)
    tmpd = tempfile.mkdtemp(prefix="notchdrop_mail_")
    try:
        for fn, data in attachments:
            p = os.path.join(tmpd, os.path.basename(fn))  # basename: no ../ escape
            with open(p, "wb") as f:
                f.write(data)
            sub = dict(options)
            sub["_budget"] = budget
            sub["_depth"] = depth + 1
            parts.append(f"--- {fn} ---\n" + _recurse(p, sub, budget))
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