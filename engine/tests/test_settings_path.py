"""S4 A1：设置文件路径可注入（NOTCH_SETTINGS_PATH）。

Swift 侧 SettingsStore.url 与引擎侧必须尊重同一个环境变量，否则应用与
引擎读到不同的文件，测试也可能碰到用户的真实设置。
只用临时目录，不读写真实设置、不访问外网。
Run: scripts/test_engine.sh
"""
import json
import os
import sys
import tempfile
import unittest

sys.path.insert(0, os.path.join(os.path.dirname(__file__), ".."))

from notch_engine import providers  # noqa: E402


class TestSettingsPathInjection(unittest.TestCase):
    def setUp(self):
        self._env = os.environ.pop("NOTCH_SETTINGS_PATH", None)
        self._path = providers.SETTINGS_PATH

    def tearDown(self):
        if self._env is not None:
            os.environ["NOTCH_SETTINGS_PATH"] = self._env
        providers.SETTINGS_PATH = self._path

    def test_env_var_points_load_settings_at_temp_file(self):
        with tempfile.TemporaryDirectory() as d:
            f = os.path.join(d, "settings.json")
            with open(f, "w") as fh:
                json.dump({"trash_retention_days": 7}, fh)
            os.environ["NOTCH_SETTINGS_PATH"] = f
            # 旧代码忽略环境变量、去读家目录默认路径 → 这里拿到 {}，测试红。
            self.assertEqual(providers.load_settings(), {"trash_retention_days": 7})
            self.assertEqual(providers.settings_path(), f)

    def test_env_var_wins_over_module_default(self):
        # 模块级默认（家目录路径）被环境变量盖过——即使它指向不存在的文件。
        providers.SETTINGS_PATH = "/nonexistent/settings.json"
        os.environ["NOTCH_SETTINGS_PATH"] = "/also/nonexistent.json"
        self.assertEqual(providers.settings_path(), "/also/nonexistent.json")

    def test_without_env_var_default_is_home_path(self):
        # 只比较路径字符串，不读文件。
        self.assertNotIn("NOTCH_SETTINGS_PATH", os.environ)
        self.assertEqual(
            providers.settings_path(),
            os.path.expanduser("~/Library/Application Support/NotchDrop/settings.json"))


if __name__ == "__main__":
    unittest.main()