"""S5 第 5 项：whisper 默认 `-l auto`（本机实测 whisper-cli 默认按英语
处理——中文/日文音频会被当英语"转写"）；用户指定语言时用指定值；
云端转写也上报用量（预算账本要看得见云端转写的花费）。

假 whisper-cli / 假 ffmpeg 是临时目录里的脚本（PATH 前置），假模型服务
是进程内 HTTP server——不访问外网、不需要真模型。真模型实测（中文、
日文短音频）在 RealWhisperTests，模型文件不在时跳过。
"""
import io
import json
import os
import shutil
import subprocess
import sys
import tempfile
import threading
import unittest
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

sys.path.insert(0, os.path.join(os.path.dirname(__file__), ".."))

from notch_engine import providers  # noqa: E402
from notch_engine.converters import av  # noqa: E402


def _noop(frac):
    pass


class _FakeBins:
    """假 whisper-cli（记录 argv）与假 ffmpeg（写出 wav）。"""

    def __init__(self, d):
        self.d = d
        self.bin = os.path.join(d, "bin")
        os.makedirs(self.bin)
        self.argv_file = os.path.join(d, "whisper-argv.txt")
        with open(os.path.join(self.bin, "whisper-cli"), "w") as f:
            f.write("#!/bin/bash\n"
                    f'echo "$@" >> "{self.argv_file}"\n'
                    'echo "fake transcript"\n')
            os.chmod(os.path.join(self.bin, "whisper-cli"), 0o755)
        with open(os.path.join(self.bin, "ffmpeg"), "w") as f:
            f.write('#!/bin/bash\n'
                    'out="${@: -1}"\n'
                    'echo "RIFFfakeWAVE" > "$out"\n')
            os.chmod(os.path.join(self.bin, "ffmpeg"), 0o755)
        self.model = os.path.join(d, "model.bin")
        with open(self.model, "wb") as f:
            f.write(b"fake model")

    def install(self):
        self._saved_path = os.environ.get("PATH")
        os.environ["PATH"] = self.bin + os.pathsep + (self._saved_path or "")
        self._saved_model = os.environ.get("NOTCH_WHISPER_MODEL")
        os.environ["NOTCH_WHISPER_MODEL"] = self.model

    def restore(self):
        if self._saved_path is None:
            os.environ.pop("PATH", None)
        else:
            os.environ["PATH"] = self._saved_path
        if self._saved_model is None:
            os.environ.pop("NOTCH_WHISPER_MODEL", None)
        else:
            os.environ["NOTCH_WHISPER_MODEL"] = self._saved_model

    def argv_lines(self):
        try:
            with open(self.argv_file) as f:
                return [l for l in f.read().splitlines() if l.strip()]
        except FileNotFoundError:
            return []


class WhisperLanguageTests(unittest.TestCase):
    def setUp(self):
        self.d = tempfile.mkdtemp()
        self.bins = _FakeBins(self.d)
        self.bins.install()
        self.src = os.path.join(self.d, "src.wav")
        with open(self.src, "wb") as f:
            f.write(b"RIFFfakesrcWAVE")

    def tearDown(self):
        self.bins.restore()
        shutil.rmtree(self.d, ignore_errors=True)

    def test_default_language_is_auto(self):
        out = av.audio(self.src, {}, _noop)
        self.assertEqual(out.strip(), "fake transcript")
        lines = self.bins.argv_lines()
        self.assertEqual(len(lines), 1, lines)
        self.assertIn("-l auto", lines[0],
                      "没指定语言时必须传 -l auto（whisper-cli 默认是 en）")

    def test_user_language_is_used(self):
        av.audio(self.src, {"language": "zh"}, _noop)
        lines = self.bins.argv_lines()
        self.assertEqual(len(lines), 1, lines)
        self.assertIn("-l zh", lines[0], "用户指定语言时用指定值")
        self.assertNotIn("-l auto", lines[0], "指定了语言就不该再传 auto")

    def test_video_uses_the_same_path(self):
        av.video(self.src, {}, _noop)
        lines = self.bins.argv_lines()
        self.assertEqual(len(lines), 1, lines)
        self.assertIn("-l auto", lines[0])


class _TranscribeServer:
    """假云端转写服务：/audio/transcriptions 返回脚本化应答。"""

    def __init__(self, response):
        self.response = response
        outer = self

        class Handler(BaseHTTPRequestHandler):
            def do_POST(self):
                length = int(self.headers.get("Content-Length", 0) or 0)
                if length:
                    self.rfile.read(length)
                payload = json.dumps(outer.response).encode()
                self.send_response(200)
                self.send_header("Content-Type", "application/json")
                self.send_header("Content-Length", str(len(payload)))
                self.end_headers()
                self.wfile.write(payload)

            def log_message(self, *args):
                pass

        self.server = ThreadingHTTPServer(("127.0.0.1", 0), Handler)
        self.port = self.server.server_address[1]
        self.thread = threading.Thread(target=self.server.serve_forever, daemon=True)

    @property
    def base_url(self):
        return f"http://127.0.0.1:{self.port}/v1"

    def start(self):
        self.thread.start()
        return self

    def stop(self):
        self.server.shutdown()
        self.server.server_close()


class CloudUsageTests(unittest.TestCase):
    def setUp(self):
        self.d = tempfile.mkdtemp()
        self.wav = os.path.join(self.d, "a.wav")
        # 合法的短静音 wav——av.audio 会先经真 ffmpeg 重采样。
        import wave
        with wave.open(self.wav, "wb") as w:
            w.setnchannels(1)
            w.setsampwidth(2)
            w.setframerate(16000)
            w.writeframes(b"\0\0" * 1600)
        self.saved_settings = os.environ.get("NOTCH_SETTINGS_PATH")

    def tearDown(self):
        if self.saved_settings is None:
            os.environ.pop("NOTCH_SETTINGS_PATH", None)
        else:
            os.environ["NOTCH_SETTINGS_PATH"] = self.saved_settings
        shutil.rmtree(self.d, ignore_errors=True)

    def _settings(self, base_url, model="whisper-cloud"):
        path = os.path.join(self.d, "settings.json")
        with open(path, "w") as f:
            json.dump({"transcribe": {"base_url": base_url, "model": model,
                                      "mode": "cloud"}}, f)
        os.environ["NOTCH_SETTINGS_PATH"] = path

    def test_usage_recorded_when_service_omits_it(self):
        srv = _TranscribeServer({"text": "你好世界"}).start()
        self._settings(srv.base_url)
        providers.drain_usage()   # 清空线程桶
        try:
            text = providers.transcribe_cloud(self.wav)
            self.assertEqual(text, "你好世界")
            usage = providers.drain_usage()
        finally:
            srv.stop()
        self.assertEqual(len(usage), 1, f"云端转写必须上报一条用量：{usage}")
        cap, model, calls, tokens = usage[0]
        self.assertEqual(cap, "transcribe")
        self.assertEqual(model, "whisper-cloud")
        self.assertEqual(calls, 1)
        self.assertGreater(tokens, 0, "服务不给 usage 时按结果文本估算")

    def test_service_usage_preferred(self):
        srv = _TranscribeServer({"text": "x", "usage": {"total_tokens": 42}}).start()
        self._settings(srv.base_url)
        providers.drain_usage()
        try:
            providers.transcribe_cloud(self.wav)
            usage = providers.drain_usage()
        finally:
            srv.stop()
        self.assertEqual(len(usage), 1)
        self.assertEqual(usage[0][3], 42, "服务给了 usage 就用服务的")

    def test_cloud_mode_respected_by_av(self):
        # av._mode：设置里 mode=cloud 且有地址 → 走云端（用量链路打通）。
        srv = _TranscribeServer({"text": "云端转写结果"}).start()
        self._settings(srv.base_url)
        providers.drain_usage()
        try:
            self.assertEqual(av._mode({}), "cloud")
            out = av.audio(self.wav, {}, _noop)
            # 真 ffmpeg 重采样后的 wav 发给假服务 → 结果是服务给的文本。
            self.assertEqual(out, "云端转写结果")
            usage = providers.drain_usage()
            self.assertEqual(len(usage), 1, "经 av 的云端转写同样上报用量")
        finally:
            srv.stop()


def _real_model_path():
    return os.environ.get(
        "NOTCH_WHISPER_MODEL",
        os.path.expanduser("~/notch-drop/models/ggml-medium-q5_0.bin"))


@unittest.skipUnless(os.path.exists(_real_model_path()) and shutil.which("whisper-cli"),
                     "whisper-cli 或模型文件不在本机 — 真模型实测记「未验证」")
class RealWhisperTests(unittest.TestCase):
    """真模型实测：中文、日文短音频各一次（-l auto 自动识别）。
    音频用 macOS say 合成，ffmpeg 转 16k——不下载任何东西。"""

    @classmethod
    def setUpClass(cls):
        cls.d = tempfile.mkdtemp()

    @classmethod
    def tearDownClass(cls):
        shutil.rmtree(cls.d, ignore_errors=True)

    def _speak(self, name, voice, text):
        aiff = os.path.join(self.d, name + ".aiff")
        wav = os.path.join(self.d, name + ".wav")
        subprocess.run(["say", "-v", voice, "-o", aiff, text], check=True)
        subprocess.run(["ffmpeg", "-y", "-loglevel", "error", "-i", aiff,
                        "-vn", "-ac", "1", "-ar", "16000", wav], check=True)
        return wav

    def _transcribe_auto(self, wav):
        return av._transcribe(wav, None, "local")

    def test_chinese_audio_auto_detected(self):
        wav = self._speak("zh", "Tingting", "今天天气很好，我们一起去公园散步。")
        out = self._transcribe_auto(wav)
        self.assertTrue(out.strip(), "中文音频必须有转写结果")
        # -l auto 识别出中文：结果里应有中文字符（而不是英语垃圾）。
        cjk = sum(1 for ch in out if "\u4e00" <= ch <= "\u9fff")
        self.assertGreaterEqual(cjk, 4, f"中文转写结果应含中文字符：{out!r}")

    def test_japanese_audio_auto_detected(self):
        wav = self._speak("ja", "Kyoko", "きょうはいいてんきです。さんぽしましょう。")
        out = self._transcribe_auto(wav)
        self.assertTrue(out.strip(), "日文音频必须有转写结果")
        kana = sum(1 for ch in out if "\u3040" <= ch <= "\u309f"
                   or "\u4e00" <= ch <= "\u9fff")
        self.assertGreaterEqual(kana, 2, f"日文转写结果应含 kana/汉字：{out!r}")


if __name__ == "__main__":
    unittest.main()