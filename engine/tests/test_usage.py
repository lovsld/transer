"""S2 item 5: model usage is attributed to the task that spent it, emitted
before that task's end message, and booked even when the task fails or is
cancelled.

The old accumulator was one global list drained after each task, so with two
tasks in flight whichever finished first booked both.
"""
import json
import os
import sys
import threading
import time
import unittest
from collections import deque
from concurrent.futures import ThreadPoolExecutor

sys.path.insert(0, os.path.join(os.path.dirname(__file__), ".."))

from notch_engine import providers, server  # noqa: E402
from notch_engine.registry import Cancelled, ConverterError, register  # noqa: E402

# capability -> model, tokens recorded by the converter under test.
SPENDS = {}
# Set once a task has recorded its usage, so the test knows when to release.
SPENT = threading.Event()
RELEASE = threading.Event()


@register("s2spend")
def _spend(target, options, progress):
    cap, model, tokens = SPENDS[options["_key"]]
    providers._record_usage(cap, model, tokens)
    SPENT.set()
    cancel = options.get("_cancel")
    deadline = time.time() + 10
    while time.time() < deadline:
        if cancel is not None and cancel.is_set():
            raise Cancelled()
        if RELEASE.is_set():
            break
        time.sleep(0.005)
    if options.get("fail"):
        raise ConverterError("boom")
    return "done"


class _FakeStdin:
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


class TestUsage(unittest.TestCase):
    def setUp(self):
        self.stdin = _FakeStdin()
        self.collector = _Collector()
        self._saved_stdin = sys.stdin
        self._saved_emit = server.emit
        self._saved_executor = server._executor
        server._executor = ThreadPoolExecutor(max_workers=server.MAX_WORKERS)
        sys.stdin = self.stdin
        server.emit = self.collector.write
        SPENDS.clear()
        SPENT.clear()
        RELEASE.clear()
        server._cancels.clear()
        providers.drain_usage()  # start from an empty ledger
        self.thread = threading.Thread(target=server.main, daemon=True)
        self.thread.start()

    def tearDown(self):
        self.stdin.push_eof()
        self.thread.join(timeout=5)
        RELEASE.set()
        server._executor.shutdown(wait=True)
        server._executor = self._saved_executor
        sys.stdin = self._saved_stdin
        server.emit = self._saved_emit
        providers.drain_usage()

    def _convert(self, mid, key, cap, model, tokens, fail=False):
        SPENDS[key] = (cap, model, tokens)
        self.stdin.push(json.dumps(
            {"id": mid, "kind": "convert", "target": "x",
             "options": {"kind": "s2spend", "_key": key, "fail": fail}}) + "\n")

    def _wait(self, pred, timeout=5):
        deadline = time.time() + timeout
        while time.time() < deadline:
            if pred():
                return True
            time.sleep(0.005)
        return False

    def _usage_for(self, mid):
        return [o for o in self.collector.kinds()
                if o.get("kind") == "usage" and o.get("id") == mid]

    def test_usage_is_attributed_per_task(self):
        self._convert(1, "a", "vision", "m1", 10)
        self._convert(2, "b", "summary", "m2", 20)
        # Both converters record before they block, so once the main loop has
        # submitted them the spend is already in the ledger.
        self.assertTrue(self._wait(lambda: len(server._cancels) == 2))
        RELEASE.set()
        self.assertTrue(self._wait(lambda: len(self._usage_for(1)) == 1
                                   and len(self._usage_for(2)) == 1),
                        f"usage not attributed per task: {self.collector.kinds()}")
        self.assertEqual(self._usage_for(1)[0]["capability"], "vision")
        self.assertEqual(self._usage_for(1)[0]["tokens"], 10)
        self.assertEqual(self._usage_for(2)[0]["capability"], "summary")
        self.assertEqual(self._usage_for(2)[0]["tokens"], 20)

    def test_usage_is_booked_for_a_failed_task(self):
        self._convert(1, "a", "vision", "m1", 10, fail=True)
        self.assertTrue(self._wait(lambda: 1 in server._cancels))
        RELEASE.set()
        self.assertTrue(self._wait(lambda: any(
            o.get("id") == 1 and o.get("kind") == "error"
            for o in self.collector.kinds())), "no error event")
        self.assertEqual(len(self._usage_for(1)), 1,
                         "a failed task's usage was never booked")

    def test_usage_is_booked_for_a_cancelled_task(self):
        self._convert(1, "a", "vision", "m1", 10)
        self.assertTrue(self._wait(lambda: 1 in server._cancels))
        self.stdin.push(json.dumps({"id": 1, "kind": "cancel"}) + "\n")
        self.assertTrue(self._wait(lambda: any(
            o.get("id") == 1 and o.get("kind") == "cancelled"
            for o in self.collector.kinds())), "no cancelled event")
        self.assertEqual(len(self._usage_for(1)), 1,
                         "a cancelled task's usage was never booked")

    def test_usage_is_emitted_before_the_end_message(self):
        self._convert(1, "a", "vision", "m1", 10)
        self.assertTrue(self._wait(lambda: 1 in server._cancels))
        self.stdin.push(json.dumps({"id": 1, "kind": "cancel"}) + "\n")
        self.assertTrue(self._wait(lambda: any(
            o.get("id") == 1 and o.get("kind") == "cancelled"
            for o in self.collector.kinds())), "no cancelled event")
        kinds = [o.get("kind") for o in self.collector.kinds()
                 if o.get("id") == 1 and o.get("kind") in ("usage", "cancelled")]
        self.assertEqual(kinds, ["usage", "cancelled"],
                         f"wrong order: {kinds}")


if __name__ == "__main__":
    unittest.main()