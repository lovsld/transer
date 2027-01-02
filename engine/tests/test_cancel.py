"""S2 item 4: cancellation is registered when the request arrives, not when
the worker thread happens to start, and a cancelled task reports `cancelled`
instead of an error.

The main loop is driven in-process against a real ThreadPoolExecutor and a
blocking converter, so the timing is the test's, not the scheduler's.
"""
import json
import os
import shutil
import sys
import tempfile
import threading
import time
import unittest
from collections import deque
from concurrent.futures import ThreadPoolExecutor

sys.path.insert(0, os.path.join(os.path.dirname(__file__), ".."))

from notch_engine import server  # noqa: E402
from notch_engine.converters import archive  # noqa: E402
from notch_engine.registry import REGISTRY, Cancelled, register  # noqa: E402


class _FakeStdin:
    """A stdin that hands out lines as the test pushes them, then EOF."""

    def __init__(self):
        self._q = deque()
        self._cv = threading.Condition()
        self._eof = False

    def push(self, line):
        with self._cv:
            self._q.append(line)
            self._cv.notify_all()

    def push_eof(self):
        with self._cv:
            self._eof = True
            self._cv.notify_all()

    def readline(self):
        with self._cv:
            while not self._q:
                if self._eof:
                    return ""
                self._cv.wait(0.05)
            return self._q.popleft()


class _Collector:
    """Stands in for server.emit, which is handed the object, not a string."""

    def __init__(self):
        self.lines = []
        self.lock = threading.Lock()

    def write(self, obj):
        with self.lock:
            self.lines.append(obj)

    def flush(self):
        pass

    def kinds(self):
        with self.lock:
            return list(self.lines)


class ConverterTimeout(Exception):
    pass


# Members the archive-like converter has reached, in order.
PROCESSED = []
# The member the converter blocks on, and the event that lets it go.
BLOCK_ON = None
BLOCK_RELEASE = threading.Event()


# Release events live here, keyed by task id — they cannot travel inside the
# JSON options.
RELEASES = {}


@register("s2blocker")
def _blocker(target, options, progress):
    """Blocks until released; raises Cancelled if cancelled first."""
    release = RELEASES.get(options.get("_release_key"))
    cancel = options.get("_cancel")
    deadline = time.time() + 10
    while time.time() < deadline:
        if cancel is not None and cancel.is_set():
            raise Cancelled()
        if release is not None and release.is_set():
            return "done"
        time.sleep(0.005)
    raise ConverterTimeout()


@register("s2archive")
def _archive_like(target, options, progress):
    """Mirrors archive()'s member loop: _recurse per member, cancel checked
    inside _recurse. Uses the real _recurse so the test exercises the real
    per-member ConverterError handler, not a copy of it. (S5 item 1 changed
    the signature: the SHARED Budget object and the member depth travel in
    the options / as the third argument.)"""
    parts = []
    budget = archive.Budget(1 << 20)
    for m in options["_members"]:
        PROCESSED.append(m)
        if m == BLOCK_ON:
            BLOCK_RELEASE.wait(10)
        sub = dict(options)
        sub["_budget"] = budget
        sub["_depth"] = 1
        parts.append(f"--- {m} ---\n" + archive._recurse(m, sub, budget))
    return "\n\n".join(parts)


class TestCancel(unittest.TestCase):
    def setUp(self):
        self.stdin = _FakeStdin()
        self.collector = _Collector()
        self._saved_stdin = sys.stdin
        self._saved_emit = server.emit
        # A private pool per test: the previous test's blockers still hold the
        # shared one's workers, which would leave this test's task queued and
        # its cancel unanswered.
        self._saved_executor = server._executor
        server._executor = ThreadPoolExecutor(max_workers=server.MAX_WORKERS)
        sys.stdin = self.stdin
        server.emit = self.collector.write
        self.releases = []
        RELEASES.clear()
        server._cancels.clear()
        # Re-registered per test: tearDown pops it, and the module-level
        # decorator only runs once at import — without this the second test
        # would find no converter and report an error instead.
        REGISTRY["s2blocker"] = _blocker
        REGISTRY["s2archive"] = _archive_like
        PROCESSED.clear()
        BLOCK_RELEASE.clear()
        self.thread = threading.Thread(target=server.main, daemon=True)
        self.thread.start()

    def tearDown(self):
        self.stdin.push_eof()
        self.thread.join(timeout=5)
        for rel in self.releases:
            rel.set()
        # wait=True: a task still running would pop its id from the NEXT test's
        # _cancels and swallow that test's cancel.
        server._executor.shutdown(wait=True)
        server._executor = self._saved_executor
        sys.stdin = self._saved_stdin
        server.emit = self._saved_emit
        REGISTRY.pop("s2blocker", None)
        REGISTRY.pop("s2archive", None)

    def _convert(self, mid, release=None):
        rel = release or threading.Event()
        self.releases.append(rel)
        RELEASES[mid] = rel
        self.stdin.push(json.dumps(
            {"id": mid, "kind": "convert", "target": "x",
             "options": {"kind": "s2blocker", "_release_key": mid}}) + "\n")
        return rel

    def _wait(self, pred, timeout=5):
        deadline = time.time() + timeout
        while time.time() < deadline:
            if pred():
                return True
            time.sleep(0.005)
        return False

    def test_cancel_while_running_reports_cancelled_not_error(self):
        self._convert(1)
        self._wait(lambda: 1 in server._cancels)
        self.stdin.push(json.dumps({"id": 1, "kind": "cancel"}) + "\n")
        # The blocker checks the cancel before anything else, so it raises
        # Cancelled on its own — no release needed.
        self.assertTrue(self._wait(lambda: any(
            o.get("kind") == "cancelled" for o in self.collector.kinds())),
            "no cancelled event")
        kinds = [o.get("kind") for o in self.collector.kinds()]
        self.assertNotIn("error", kinds)
        self.assertNotIn("result", kinds)

    def test_cancel_before_the_worker_starts_is_not_ignored(self):
        # Four workers occupy the pool; the fifth convert is queued, so its
        # worker has not started when the cancel arrives.
        for i in range(1, 5):
            self._convert(i)
        self._wait(lambda: len(server._cancels) == 4)
        self._convert(5)
        self.stdin.push(json.dumps({"id": 5, "kind": "cancel"}) + "\n")
        self._wait(lambda: 5 in server._cancels and server._cancels[5].is_set())
        for rel in self.releases[:4]:
            rel.set()
        self.assertTrue(self._wait(lambda: any(
            o.get("id") == 5 and o.get("kind") == "cancelled"
            for o in self.collector.kinds())),
            "the queued task was never cancelled")
        ids = [o.get("id") for o in self.collector.kinds()
               if o.get("kind") in ("result", "cancelled", "error")]
        self.assertNotIn(5, [i for i, o in zip(ids, self.collector.kinds())
                             if o.get("kind") == "result"])

    def test_cancel_mid_archive_stops_the_remaining_members(self):
        global BLOCK_ON
        # Three real members; the converter blocks on the second, so the cancel
        # lands while the archive is half done.
        d = tempfile.mkdtemp(prefix="s2_cancel_")
        self.addCleanup(shutil.rmtree, d, True)
        members = []
        for name in ("a.txt", "b.txt", "c.txt"):
            p = os.path.join(d, name)
            with open(p, "w") as f:
                f.write("x")
            members.append(p)
        BLOCK_ON = members[1]
        self.stdin.push(json.dumps(
            {"id": 1, "kind": "convert", "target": "x",
             "options": {"kind": "s2archive", "_members": members}}) + "\n")
        self.assertTrue(self._wait(lambda: PROCESSED == members[:2]),
                        f"converter never reached the second member: {PROCESSED}")
        self.stdin.push(json.dumps({"id": 1, "kind": "cancel"}) + "\n")
        # Wait for the flag before releasing: _recurse checks cancel at the top,
        # so the converter must not wake until the flag is already set.
        self.assertTrue(self._wait(lambda: server._cancels.get(1) is not None
                                   and server._cancels[1].is_set()),
                        "cancel never reached the task")
        BLOCK_RELEASE.set()
        self.assertTrue(self._wait(lambda: any(
            o.get("kind") == "cancelled" for o in self.collector.kinds())),
            "no cancelled event")
        self.assertEqual(PROCESSED, members[:2],
                         "members after the cancel were still processed")
        kinds = [o.get("kind") for o in self.collector.kinds()]
        self.assertNotIn("error", kinds)
        self.assertNotIn("result", kinds)

    def test_cancelled_is_not_a_converter_error(self):
        from notch_engine.registry import ConverterError
        self.assertFalse(issubclass(Cancelled, ConverterError),
                         "Cancelled must not be reported as a failure reason")


if __name__ == "__main__":
    unittest.main()