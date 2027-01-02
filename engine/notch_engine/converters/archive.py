"""Phase-6 converters: archives (recursive, depth+size capped), mail, epub."""
import email
import os
import shutil
import tarfile
import tempfile
import zipfile
from email import policy

from .. import proc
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
    # S5 item 3: every skip/fail line names the member by its path INSIDE
    # the archive (opts["_rel"], set by the dispatcher), never by the temp
    # directory's full path — the user cannot tell which file inside the
    # archive a "/tmp/notchdrop_arch_XXXX/…" line refers to. A converter's
    # own error text may still carry the absolute path; it is scrubbed here.
    rel = opts.get("_rel") or path
    if kind == "unknown":
        return f"[skip: unknown type {rel}]"
    depth = opts.get("_depth", 0)
    # S5 item 2 + review 第 1 轮 必改 2：字节与文件数都在生产者处计费
    # ——流式解压（archive）与附件写入（mail）在落盘前 charge；到这里的
    # 成员已经计过费。_recurse 只守深度闸。
    # S5 item 1: the depth cap stops NESTING — a container member (archive or
    # mail, the two kinds that recurse into other members) at or beyond the
    # cap is not opened. Plain members (text, office, images…) at that depth
    # still convert: they cannot explode, and "8 层嵌套包在第 3 层停止" means
    # level 3 is the deepest level PROCESSED — its text content is level 3's
    # content. (The first cut gated every kind, which made the deepest
    # opened level convert nothing.)
    if depth >= budget.max_depth and kind in ("archive", "mail"):
        return f"[skip: {rel} at max depth]"
    sub = dict(opts)
    sub["_budget"] = budget
    # The dispatched converter's OWN depth is the member's depth (a member at
    # depth m was opened by m archive levels); its members will be m+1. The
    # first cut of this incremented here as well, double-counting: only two
    # archive levels ever opened instead of MAX_DEPTH.
    sub["_depth"] = depth
    fn = REGISTRY.get(kind)
    if fn is None:
        return f"[skip: {rel} — no converter for {kind}]"
    try:
        return fn(path, sub, lambda f: None)
    except ConverterError as e:
        msg = str(e)
        if rel != path:
            msg = msg.replace(path, rel)
        return f"[fail: {rel}: {msg}]"


# S5 item 2: extraction reads and writes in bounded blocks, charging every
# block against the shared budget. One block of overshoot past the cap is
# the acceptance bound ("不超过上限加一个读写块").
EXTRACT_CHUNK = 64 * 1024


def _extract_stream(src, dst_path: str, budget: Budget, cancel):
    """Copy a file object to dst_path chunk by chunk, charging each chunk.
    Returns (bytes_written, stopped_early). A member cut off mid-way is NOT
    content: the partial file is removed and the caller records the skip.
    Raises Cancelled when the task was cancelled."""
    written = 0
    stopped = False
    with open(dst_path, "wb") as out:
        while True:
            if cancel is not None and cancel.is_set():
                raise Cancelled()
            chunk = src.read(EXTRACT_CHUNK)
            if not chunk:
                break
            if not budget.charge(len(chunk)):
                stopped = True
                break
            out.write(chunk)
            written += len(chunk)
    if stopped:
        try:
            os.remove(dst_path)
        except OSError:
            pass
    return written, stopped


@register("archive")
def archive(target: str, options: dict, progress) -> str:
    if not os.path.exists(target):
        raise ConverterError(f"file not found: {target}")
    # S5 item 1: the SHARED quota — a nested archive (or anything else
    # dispatched from here) receives the same Budget in its options, so
    # nesting no longer restarts the counters. Members live one level
    # deeper than this archive file itself.
    budget = options.get("_budget") or Budget()
    depth = options.get("_depth", 0)
    cancel = options.get("_cancel")
    tmpd = tempfile.mkdtemp(prefix="notchdrop_arch_")
    try:
        root = os.path.realpath(tmpd)
        extracted = []   # (name inside the archive, absolute path)
        notes = []       # skip reasons, in encounter order
        # S5 review 第 1 轮 必改 2：文件数上限在解压时计数（旧写法只在
        # 解压完后的 _recurse 里计——零字节条目先全部落盘、不耗字节额度，
        # 每个超额条目还各输出一行跳过说明）。额度用尽即停；停止之后的
        # 成员合并成一行，不再每个成员一行。
        stop_reason = None    # 为什么停止解压（"file count budget" / "size budget exhausted"）
        pending_skips = 0     # 停止之后被合并的成员数

        def _inside(name):
            # Path-traversal guard: `../` entries and absolute paths must not
            # escape the extraction dir.
            dest = os.path.realpath(os.path.join(tmpd, name))
            if dest == root or dest.startswith(root + os.sep):
                return dest
            return None

        def _take(name, dest, opener):
            """Extract one member through the shared budget; returns True
            when it is content (appended to `extracted`)."""
            nonlocal stop_reason
            if stop_reason:
                pending_skips += 1
                return False
            # The file-count quota is charged HERE, before the member hits
            # the disk — not after extraction in _recurse.
            if not budget.charge_file():
                stop_reason = "file count budget"
                notes.append(f"[skip: {name} — file count budget]")
                return False
            parent = os.path.dirname(dest)
            if parent:
                os.makedirs(parent, exist_ok=True)
            with opener() as src:
                _written, stopped = _extract_stream(src, dest, budget, cancel)
            if stopped:
                stop_reason = "size budget exhausted"
                notes.append(f"[skip: {name} — size budget exhausted]")
                return False
            extracted.append((name, dest))
            return True

        if zipfile.is_zipfile(target):
            with zipfile.ZipFile(target) as z:
                for info in z.infolist():
                    name = info.filename
                    if name.endswith("/"):
                        continue
                    if stop_reason:
                        pending_skips += 1
                        continue
                    dest = _inside(name)
                    if dest is None:
                        notes.append(f"[skip: {name} — escapes extraction dir]")
                        continue
                    # S5 item 2: symlinks are not content — the old
                    # extractall materialised them as plain files holding
                    # the target path, and that string got converted.
                    mode = info.external_attr >> 16
                    if mode and (mode & 0o170000) == 0o120000:
                        notes.append(f"[skip: {name} — symlink]")
                        continue
                    _take(name, dest, lambda info=info: z.open(info))
        elif tarfile.is_tarfile(target):
            with tarfile.open(target) as t:
                for m in t.getmembers():
                    name = m.name
                    if m.isdir():
                        continue
                    if stop_reason:
                        pending_skips += 1
                        continue
                    # S5 item 2: links and special files are skipped with a
                    # reason. (The old extractall(filter="data") RAISED on a
                    # fifo — one special member killed the whole tar.)
                    if m.issym():
                        notes.append(f"[skip: {name} — symlink]")
                        continue
                    if m.islnk():
                        notes.append(f"[skip: {name} — hardlink]")
                        continue
                    if not m.isfile():
                        notes.append(f"[skip: {name} — special file]")
                        continue
                    dest = _inside(name)
                    if dest is None:
                        notes.append(f"[skip: {name} — escapes extraction dir]")
                        continue
                    _take(name, dest, lambda m=m: t.extractfile(m))
        elif target.endswith(".gz") and not target.endswith(".tar.gz"):
            import gzip
            rel = os.path.basename(target)[:-3]
            out_path = os.path.join(tmpd, rel)
            # S5 item 2: the copy is budgeted chunk by chunk — a gzip bomb
            # (10 KB file, 10 MB content) no longer fills the disk first.
            _take(rel, out_path, lambda: gzip.open(target, "rb"))
        else:
            raise ConverterError(f"unsupported archive: {target}")

        if pending_skips:
            notes.append(f"[skip: {pending_skips} more members — {stop_reason}]")

        parts = list(notes)
        for rel, m in sorted(extracted):
            sub = dict(options)
            sub["_budget"] = budget
            sub["_depth"] = depth + 1
            sub["_rel"] = rel          # S5 item 3: name it as it sits in here
            parts.append(f"--- {rel} ---\n" + _recurse(m, sub, budget))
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
        # S5 review 第 1 轮 必改 2：文件数在附件落盘前计费，超限即停，
        # 其余附件合并成一行。
        mail_stop = None
        mail_pending = 0
        try:
            for i, a in enumerate(m.attachments):
                name = os.path.basename(a.longFilename or "att")
                if mail_stop:
                    mail_pending += 1
                    continue
                if not budget.charge_file():
                    mail_stop = "file count budget"
                    parts.append(f"[skip: {name} — file count budget]")
                    continue
                # S5 item 2: the attachment's bytes are charged BEFORE they
                # hit the disk (producers charge; _recurse no longer does).
                if not budget.charge(len(a.data or b"")):
                    parts.append(f"[skip: {name} — size budget exhausted]")
                    continue
                p = os.path.join(tmpd, f"att{i}_{name}")
                with open(p, "wb") as f:
                    f.write(a.data)
                sub = dict(options)
                sub["_budget"] = budget
                sub["_depth"] = depth + 1
                sub["_rel"] = name     # S5 item 3
                parts.append(f"--- {name} ---\n" + _recurse(p, sub, budget))
            if mail_pending:
                parts.append(f"[skip: {mail_pending} more attachments — {mail_stop}]")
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
    # S5 review 第 1 轮 必改 2：文件数在附件落盘前计费，超限即停，
    # 其余附件合并成一行（与 .msg 路径、archive 解压同一约定）。
    mail_stop = None
    mail_pending = 0
    try:
        for fn, data in attachments:
            if mail_stop:
                mail_pending += 1
                continue
            if not budget.charge_file():
                mail_stop = "file count budget"
                parts.append(f"[skip: {fn} — file count budget]")
                continue
            # S5 item 2: charge before writing (producers charge).
            if not budget.charge(len(data)):
                parts.append(f"[skip: {fn} — size budget exhausted]")
                continue
            p = os.path.join(tmpd, os.path.basename(fn))  # basename: no ../ escape
            with open(p, "wb") as f:
                f.write(data)
            sub = dict(options)
            sub["_budget"] = budget
            sub["_depth"] = depth + 1
            sub["_rel"] = fn           # S5 item 3
            parts.append(f"--- {fn} ---\n" + _recurse(p, sub, budget))
        if mail_pending:
            parts.append(f"[skip: {mail_pending} more attachments — {mail_stop}]")
    finally:
        shutil.rmtree(tmpd, ignore_errors=True)
    return "\n\n".join(parts)


@register("epub")
def epub(target: str, options: dict, progress) -> str:
    if not os.path.exists(target):
        raise ConverterError(f"file not found: {target}")
    pandoc = shutil.which("pandoc")
    if pandoc:
        # S5 item 6: shared runner — pandoc had no timeout and a cancel
        # could not reach it.
        r = proc.run([pandoc, "-f", "epub", "-t", "markdown", target],
                     cancel=options.get("_cancel"), timeout=120)
        if r.returncode == 0 and r.stdout.strip():
            return r.stdout
    raise ConverterError(f"pandoc epub failed: {r.stderr.strip()[-200:] if pandoc else 'pandoc missing'}")