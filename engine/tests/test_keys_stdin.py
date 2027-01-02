"""S4 B6：应用启动时经 stdin 把 API 密钥交给引擎。

旧路径：引擎每次要用密钥都 shell out 到 `security find-generic-password`
——临时签名每次构建都变，可能弹授权框或 5 秒超时当作没有密钥。现在：
应用从自己的钥匙串读出密钥，启动时经 stdin 管道发来（不进命令行参数、
不进环境、不进日志）；providers 先查这份「送达的密钥」，查不到才回落
`security` CLI（开发路径没有应用代发，行为不变）。
"""
import json
import os
import sys
import tempfile
import unittest

sys.path.insert(0, os.path.dirname(os.path.dirname(os.path.abspath(__file__))))

from notch_engine import providers, server


class _SecuritySpy:
    """替换 providers.subprocess.run：记录调用、一律返回「查无此项」。"""

    def __init__(self):
        self.calls = []
        self._real = providers.subprocess.run

    def __call__(self, cmd, *a, **k):
        self.calls.append(cmd)

        class R:
            returncode = 1
            stdout = ""
            stderr = ""

        return R()

    def install(self):
        providers.subprocess.run = self

    def uninstall(self):
        providers.subprocess.run = self._real


class DeliveredKeysTests(unittest.TestCase):
    def setUp(self):
        providers.set_delivered_keys({})
        self.spy = _SecuritySpy()
        self.spy.install()

    def tearDown(self):
        self.spy.uninstall()
        providers.set_delivered_keys({})

    def test_delivered_key_is_used_without_calling_security(self):
        providers.set_delivered_keys({"chat-key": "sk-delivered"})
        self.assertEqual(providers.keychain_get("chat-key"), "sk-delivered")
        self.assertEqual(self.spy.calls, [],
                         "送达的密钥必须直接用，不得再 shell out 到 security")

    def test_missing_delivered_key_falls_back_to_security(self):
        self.assertIsNone(providers.keychain_get("chat-key"))
        self.assertEqual(len(self.spy.calls), 1,
                         "没有送达时回落 security CLI（开发路径不变）")

    def test_set_delivered_keys_replaces_whole_map(self):
        providers.set_delivered_keys({"chat-key": "first"})
        providers.set_delivered_keys({"chat-key": "second"})
        self.assertEqual(providers.keychain_get("chat-key"), "second")
        # 非字符串值不进表。
        providers.set_delivered_keys({"chat-key": 42, "embedding-key": "ok"})
        self.assertIsNone(providers.keychain_get("chat-key"))
        self.assertEqual(providers.keychain_get("embedding-key"), "ok")

    def test_handle_keys_wiring(self):
        server._handle_keys({"kind": "keys",
                             "keys": {"transcribe-key": "sk-t"}})
        self.assertEqual(providers.keychain_get("transcribe-key"), "sk-t")
        self.assertEqual(self.spy.calls, [])
        # 缺 keys 字段 = 清空（应用重启后重发，旧值不得残留）。
        server._handle_keys({"kind": "keys"})
        self.assertIsNone(providers.keychain_get("transcribe-key"))

    def test_explicit_empty_map_clears(self):
        # S4 B6 回归修复：Swift 侧在一个密钥都没有时发 {"keys": {}}——
        # 整表替换，旧值必须失效（清除密钥后引擎不得再用旧值）。
        providers.set_delivered_keys({"chat-key": "stale"})
        server._handle_keys({"kind": "keys", "keys": {}})
        self.assertIsNone(providers.keychain_get("chat-key"),
                          "清除后不得再返回旧值")
        # 清除后回落 security CLI（spy 返回「查无此项」）——这是设计
        # 行为：没有送达的密钥时查钥匙串，而不是继续用内存里的旧值。
        self.assertEqual(len(self.spy.calls), 1)


class CapKeyOrderTests(unittest.TestCase):
    """_cap 的密钥优先级：环境变量 > 送达的密钥 > security CLI。"""

    def setUp(self):
        providers.set_delivered_keys({})
        self.spy = _SecuritySpy()
        self.spy.install()
        self.tmp = tempfile.mkdtemp()
        self.settings = os.path.join(self.tmp, "settings.json")
        with open(self.settings, "w") as f:
            json.dump({"chat": {"base_url": "http://x.test/v1", "model": "m"}}, f)
        self._saved = os.environ.get("NOTCH_SETTINGS_PATH")
        os.environ["NOTCH_SETTINGS_PATH"] = self.settings

    def tearDown(self):
        self.spy.uninstall()
        providers.set_delivered_keys({})
        if self._saved is None:
            os.environ.pop("NOTCH_SETTINGS_PATH", None)
        else:
            os.environ["NOTCH_SETTINGS_PATH"] = self._saved
        os.environ.pop("NOTCH_CHAT_KEY", None)

    def test_delivered_beats_security(self):
        providers.set_delivered_keys({"chat-key": "sk-delivered"})
        self.assertEqual(providers._cap("chat").api_key, "sk-delivered")
        self.assertEqual(self.spy.calls, [])

    def test_env_beats_delivered(self):
        providers.set_delivered_keys({"chat-key": "sk-delivered"})
        os.environ["NOTCH_CHAT_KEY"] = "sk-env"
        self.assertEqual(providers._cap("chat").api_key, "sk-env")


if __name__ == "__main__":
    unittest.main()