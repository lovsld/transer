"""S4 A8：transcribe.mode 默认统一为 local；已存 cloud 但没填地址按 local 处理。

与「数据留在本机」一致，也与没有设置文件时的行为一致。填了地址的 cloud 不动；
显式 options 指定优先，不归一化（调用方的明确选择，缺地址时由调用点报可读错误）。
只用临时设置文件，不读写真实设置、不访问外网。
Run: scripts/test_engine.sh
"""
import json
import os
import sys
import tempfile
import unittest

sys.path.insert(0, os.path.join(os.path.dirname(__file__), ".."))

from notch_engine.converters import av  # noqa: E402


class TestTranscribeMode(unittest.TestCase):
    def setUp(self):
        self._env = os.environ.pop("NOTCH_SETTINGS_PATH", None)
        self._tmp = tempfile.TemporaryDirectory()
        self._path = os.path.join(self._tmp.name, "settings.json")
        os.environ["NOTCH_SETTINGS_PATH"] = self._path

    def tearDown(self):
        if self._env is not None:
            os.environ["NOTCH_SETTINGS_PATH"] = self._env
        else:
            os.environ.pop("NOTCH_SETTINGS_PATH", None)
        self._tmp.cleanup()

    def _write(self, obj):
        with open(self._path, "w") as f:
            json.dump(obj, f)

    def test_missing_file_is_local(self):
        self.assertEqual(av._mode({}), "local")

    def test_missing_mode_key_is_local(self):
        self._write({"transcribe": {"base_url": "https://api.example"}})
        self.assertEqual(av._mode({}), "local")

    def test_saved_cloud_without_base_url_is_local(self):
        # 旧代码这里返回 "cloud" → 测试红。
        self._write({"transcribe": {"mode": "cloud", "base_url": ""}})
        self.assertEqual(av._mode({}), "local")

    def test_saved_cloud_blank_base_url_is_local(self):
        self._write({"transcribe": {"mode": "cloud", "base_url": "   "}})
        self.assertEqual(av._mode({}), "local")

    def test_saved_cloud_with_base_url_kept(self):
        self._write({"transcribe": {"mode": "cloud", "base_url": "https://api.example"}})
        self.assertEqual(av._mode({}), "cloud")

    def test_explicit_option_wins_without_normalization(self):
        # 显式 options 优先：即使 settings 是 cloud+无地址，也原样返回。
        self._write({"transcribe": {"mode": "cloud", "base_url": ""}})
        self.assertEqual(av._mode({"transcribe_mode": "cloud"}), "cloud")


if __name__ == "__main__":
    unittest.main()