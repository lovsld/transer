"""Phase-1 regression tests: zip path traversal, provider config, PDF temp dirs.

Run: scripts/test_engine.sh  (venv python -m unittest discover engine/tests)
No third-party deps — stdlib unittest only.
"""
import os
import sys
import tempfile
import unittest
import zipfile

sys.path.insert(0, os.path.join(os.path.dirname(__file__), ".."))

from notch_engine.registry import ConverterError  # noqa: E402
from notch_engine import providers  # noqa: E402
from notch_engine.converters.archive import archive  # noqa: E402


def _noop(frac):
    pass


class TestZipTraversal(unittest.TestCase):
    def test_escape_entries_skipped(self):
        with tempfile.TemporaryDirectory() as d:
            zp = os.path.join(d, "a.zip")
            with zipfile.ZipFile(zp, "w") as z:
                z.writestr("ok.txt", "KEEP_ME")
                z.writestr("../evil.txt", "ESCAPE_ME")
                z.writestr("/abs.txt", "ABS_ME")
            out = archive(zp, {}, _noop)
            self.assertIn("KEEP_ME", out)
            self.assertNotIn("ESCAPE_ME", out)
            self.assertNotIn("ABS_ME", out)

    def test_nested_dirs_kept(self):
        with tempfile.TemporaryDirectory() as d:
            zp = os.path.join(d, "b.zip")
            with zipfile.ZipFile(zp, "w") as z:
                z.writestr("sub/inner.txt", "NESTED_OK")
            out = archive(zp, {}, _noop)
            self.assertIn("NESTED_OK", out)


class TestProviderConfig(unittest.TestCase):
    def setUp(self):
        self._kc = providers.keychain_get
        self._env = {k: os.environ.pop(k, None) for k in
                     ("NOTCH_VISION_BASE_URL", "NOTCH_VISION_MODEL",
                      "NOTCH_VISION_KEY", "NOTCH_SUMMARY_BASE_URL",
                      "NOTCH_SUMMARY_MODEL", "NOTCH_SUMMARY_KEY",
                      # S4 A1: the harness may export the settings path
                      # override; pop it so "see nothing" holds regardless.
                      "NOTCH_SETTINGS_PATH")}
        providers.keychain_get = lambda account: None
        # Force settings load to see nothing: point at a missing file.
        self._path = providers.SETTINGS_PATH
        providers.SETTINGS_PATH = "/nonexistent/settings.json"

    def tearDown(self):
        providers.keychain_get = self._kc
        providers.SETTINGS_PATH = self._path
        for k, v in self._env.items():
            if v is not None:
                os.environ[k] = v

    def test_unconfigured_raises_readable_error(self):
        with self.assertRaises(ConverterError) as cm:
            providers.vision_provider()
        self.assertIn("not configured", str(cm.exception))
        self.assertIn("base_url", str(cm.exception))

    def test_env_override_works(self):
        os.environ["NOTCH_VISION_BASE_URL"] = "http://localhost:1/v1"
        os.environ["NOTCH_VISION_MODEL"] = "m"
        p = providers.vision_provider()
        self.assertEqual(p.base_url, "http://localhost:1/v1")

    def test_no_personal_defaults_left(self):
        src = open(providers.__file__).read()
        self.assertNotIn("taile9674b", src)
        self.assertNotIn('"1993"', src)


if __name__ == "__main__":
    unittest.main()