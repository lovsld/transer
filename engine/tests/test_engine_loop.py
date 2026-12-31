"""S2 item 3: the engine main loop must tell EOF apart from a blank line and
from a malformed request. Only EOF ends the loop; anything else is logged and
skipped, so one bad line cannot take the engine down.

Run: scripts/test_engine.sh  (venv python -m unittest discover engine/tests)
These spawn the real `notch_engine.server` as a subprocess — the loop under
test is the one the app talks to.
"""
import json
import os
import subprocess
import sys
import unittest

ENGINE_DIR = os.path.abspath(os.path.join(os.path.dirname(__file__), ".."))


def _spawn():
    env = dict(os.environ)
    env["PYTHONPATH"] = ENGINE_DIR + os.pathsep + env.get("PYTHONPATH", "")
    return subprocess.Popen(
        [sys.executable, "-m", "notch_engine.server"],
        stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
        cwd=ENGINE_DIR, env=env, text=True)


def _run(lines):
    """Feed `lines` (raw strings, each already newline-terminated or not),
    close stdin, and return (stdout lines, stderr, returncode)."""
    p = _spawn()
    out, err = p.communicate("".join(lines), timeout=30)
    return [l for l in out.splitlines() if l.strip()], err, p.returncode


class TestMainLoopLineHandling(unittest.TestCase):
    def test_blank_line_does_not_end_the_loop(self):
        out, _err, rc = _run(["\n", "\n", json.dumps({"id": 1, "kind": "ping"}) + "\n"])
        self.assertEqual(rc, 0)
        self.assertEqual([json.loads(l) for l in out], [{"kind": "pong", "id": 1}])

    def test_bad_json_is_skipped_and_ping_still_answered(self):
        out, _err, rc = _run(["not json at all\n",
                              json.dumps({"id": 2, "kind": "ping"}) + "\n"])
        self.assertEqual(rc, 0)
        self.assertEqual([json.loads(l) for l in out], [{"kind": "pong", "id": 2}])

    def test_valid_json_that_is_not_an_object_is_skipped(self):
        out, _err, rc = _run(["[1, 2, 3]\n",
                              json.dumps({"id": 3, "kind": "ping"}) + "\n"])
        self.assertEqual(rc, 0)
        self.assertEqual([json.loads(l) for l in out], [{"kind": "pong", "id": 3}])

    def test_eof_ends_the_loop(self):
        out, _err, rc = _run([json.dumps({"id": 4, "kind": "ping"}) + "\n"])
        self.assertEqual(rc, 0)
        self.assertEqual([json.loads(l) for l in out], [{"kind": "pong", "id": 4}])

    def test_bad_line_is_logged_with_length_only(self):
        secret = "sk-abcdefghijklmnop"
        _out, err, _rc = _run([secret + "\n"])
        self.assertIn("bad request line", err)
        self.assertIn(str(len(secret)), err)
        # The log rule: never the content.
        self.assertNotIn(secret, err)


if __name__ == "__main__":
    unittest.main()