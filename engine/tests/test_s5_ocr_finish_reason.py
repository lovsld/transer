"""S5 第 4 项：OCR 检查 finish_reason——截断时续写（最多 3 次），仍不完整
就在该页标注「本页可能不完整」，不能当作成功。

旧写法：Provider.chat 只取 choices[0].message.content，从不看
finish_reason——max_tokens 用尽（"length"）时长页悄悄丢内容，
输出看起来和完整一样。PLAN「容易出错的地方」：续写会重复上一段的
结尾，拼接时要去掉重叠，并覆盖「有重叠」和「没有重叠」两种；有的
服务不返回 finish_reason——按正常结束处理，但记录下来。

假模型服务：进程内 HTTP server（127.0.0.1 随机端口），按脚本逐次
应答——不访问外网。
"""
import io
import json
import os
import shutil
import sys
import tempfile
import threading
import unittest
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

sys.path.insert(0, os.path.join(os.path.dirname(__file__), ".."))

from notch_engine import providers  # noqa: E402
from notch_engine.providers import Provider  # noqa: E402


class _FakeModelServer:
    """OpenAI-compatible fake: answers each POST with the next scripted
    (finish_reason, content). finish_reason None omits the field."""

    def __init__(self, script):
        self.script = list(script)
        self.requests = []
        outer = self

        class Handler(BaseHTTPRequestHandler):
            def do_POST(self):
                length = int(self.headers.get("Content-Length", 0) or 0)
                raw = self.rfile.read(length) if length else b"{}"
                try:
                    body = json.loads(raw)
                except Exception:
                    body = {}
                outer.requests.append(body)
                idx = min(len(outer.requests) - 1, len(outer.script) - 1)
                fr, content = outer.script[idx]
                choice = {"message": {"content": content}}
                if fr is not None:
                    choice["finish_reason"] = fr
                payload = json.dumps({"choices": [choice]}).encode()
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


def _provider(script):
    srv = _FakeModelServer(script).start()
    return Provider(srv.base_url, "k", "fake-model", capability="vision"), srv


class ChatOcrTests(unittest.TestCase):
    def test_normal_stop_returns_content_complete(self):
        p, srv = _provider([("stop", "ABC")])
        try:
            text, complete = p.chat_ocr([{"role": "user", "content": "hi"}])
            self.assertEqual(text, "ABC")
            self.assertTrue(complete)
            self.assertEqual(len(srv.requests), 1, "正常结束不应续写")
        finally:
            srv.stop()

    def test_truncation_continues_and_overlap_removed(self):
        # 续写重复了上一段的结尾（AAA）——拼接必须去重。
        p, srv = _provider([("length", "AAA"), ("stop", "AAABBB")])
        try:
            text, complete = p.chat_ocr([{"role": "user", "content": "hi"}])
            self.assertEqual(text, "AAABBB", "重叠的 AAA 必须被去掉")
            self.assertTrue(complete)
            self.assertEqual(len(srv.requests), 2)
            second = srv.requests[1]["messages"]
            self.assertEqual(second[-2], {"role": "assistant", "content": "AAA"},
                             "续写必须带上已给出的内容作为 assistant 消息")
            self.assertIn("AAA", second[-1]["content"],
                          "续写提示必须引用上一段结尾")
        finally:
            srv.stop()

    def test_truncation_without_overlap_plain_concat(self):
        # 续写没有重复——原样拼接，不得误删。
        p, srv = _provider([("length", "AAA"), ("stop", "BBB")])
        try:
            text, complete = p.chat_ocr([{"role": "user", "content": "hi"}])
            self.assertEqual(text, "AAABBB")
            self.assertTrue(complete)
        finally:
            srv.stop()

    def test_multiple_truncations_then_complete(self):
        p, srv = _provider([("length", "AAA"), ("length", "BBB"),
                            ("length", "CCC"), ("stop", "DDD")])
        try:
            text, complete = p.chat_ocr([{"role": "user", "content": "hi"}])
            self.assertEqual(text, "AAABBBCCCDDD")
            self.assertTrue(complete)
            self.assertEqual(len(srv.requests), 4)
        finally:
            srv.stop()

    def test_all_truncations_report_incomplete(self):
        # 初始 + 3 次续写仍 "length" → 不完整（调用方标注）。
        p, srv = _provider([("length", "AAA"), ("length", "BBB"),
                            ("length", "CCC"), ("length", "DDD")])
        try:
            text, complete = p.chat_ocr([{"role": "user", "content": "hi"}])
            self.assertFalse(complete, "仍被截断必须报告不完整")
            self.assertEqual(len(srv.requests), 4, "续写最多 3 次")
            self.assertEqual(text, "AAABBBCCCDDD")
        finally:
            srv.stop()

    def test_missing_finish_reason_treated_complete_and_recorded(self):
        # 有的服务不返回 finish_reason：按正常结束处理，但记录下来。
        p, srv = _provider([(None, "ABC")])
        saved = sys.stderr
        sys.stderr = io.StringIO()
        try:
            text, complete = p.chat_ocr([{"role": "user", "content": "hi"}])
            note = sys.stderr.getvalue()
        finally:
            sys.stderr = saved
            srv.stop()
        self.assertEqual(text, "ABC")
        self.assertTrue(complete, "缺字段按正常结束处理")
        self.assertIn("finish_reason", note, "缺字段必须记录")

    def test_plain_chat_unchanged(self):
        # 既有 chat()（server 的总结路径）行为不变：返回内容、记用量。
        p, srv = _provider([("length", "XYZ")])
        providers._bucket().clear()
        try:
            self.assertEqual(p.chat([{"role": "user", "content": "hi"}]), "XYZ")
            usage = providers.drain_usage()
            self.assertTrue(usage, "用量照记")
        finally:
            srv.stop()


@unittest.skipUnless(shutil.which("pdftoppm") and shutil.which("pdftotext"),
                     "poppler missing — scan path needs it")
class MediaOcrMarkerTests(unittest.TestCase):
    """图片单独拖入与扫描版 PDF 走两段不同代码，都要标注。"""

    def setUp(self):
        self.d = tempfile.mkdtemp()
        self.saved_settings = os.environ.get("NOTCH_SETTINGS_PATH")

    def tearDown(self):
        if self.saved_settings is None:
            os.environ.pop("NOTCH_SETTINGS_PATH", None)
        else:
            os.environ["NOTCH_SETTINGS_PATH"] = self.saved_settings
        shutil.rmtree(self.d, ignore_errors=True)

    def _write_settings(self, base_url):
        path = os.path.join(self.d, "settings.json")
        with open(path, "w") as f:
            json.dump({"vision": {"base_url": base_url, "model": "fake-model"}}, f)
        os.environ["NOTCH_SETTINGS_PATH"] = path

    def _png(self):
        p = os.path.join(self.d, "img.png")
        with open(p, "wb") as f:
            f.write(b"\x89PNG fake bytes")
        return p

    def _blank_pdf(self, pages=1):
        # 无文字层的 PDF：pdftotext 给空 → 走扫描 OCR 路径。
        objs = [
            b"<< /Type /Catalog /Pages 2 0 R >>",
            b"<< /Type /Pages /Kids [3 0 R] /Count " + str(pages).encode() + b" >>",
            b"<< /Type /Page /Parent 2 0 R /MediaBox [0 0 200 200] "
            b"/Contents 4 0 R /Resources << /Font << /F1 5 0 R >> >> >>",
            b"<< /Length 30 >>\nstream\nBT /F1 12 Tf 20 100 Td ET\nendstream",
            b"<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica >>",
        ]
        out = bytearray(b"%PDF-1.4\n")
        offsets = []
        for i, o in enumerate(objs, 1):
            offsets.append(len(out))
            out += f"{i} 0 obj\n".encode() + o + b"\nendobj\n"
        xref_at = len(out)
        out += f"xref\n0 {len(objs) + 1}\n".encode() + b"0000000000 65535 f \n"
        for off in offsets:
            out += f"{off:010d} 00000 n \n".encode()
        out += (f"trailer\n<< /Size {len(objs) + 1} /Root 1 0 R >>\n"
                f"startxref\n{xref_at}\n%%EOF\n").encode()
        p = os.path.join(self.d, "blank.pdf")
        with open(p, "wb") as f:
            f.write(bytes(out))
        return p

    def test_image_complete_no_marker(self):
        srv = _FakeModelServer([("stop", "IMAGE TEXT")]).start()
        self._write_settings(srv.base_url)
        try:
            from notch_engine.converters.media import image
            out = image(self._png(), {}, lambda f: None)
            self.assertIn("IMAGE TEXT", out)
            self.assertNotIn("可能不完整", out)
        finally:
            srv.stop()

    def test_image_truncated_marked(self):
        srv = _FakeModelServer([("length", "AAA"), ("length", "BBB"),
                                ("length", "CCC"), ("length", "DDD")]).start()
        self._write_settings(srv.base_url)
        try:
            from notch_engine.converters.media import image
            out = image(self._png(), {}, lambda f: None)
            self.assertIn("AAABBBCCCDDD", out)
            self.assertIn("内容可能不完整", out,
                          "图片单独拖入：仍截断必须标注")
        finally:
            srv.stop()

    def test_pdf_scan_page_marked(self):
        srv = _FakeModelServer([("length", "AAA"), ("length", "BBB"),
                                ("length", "CCC"), ("length", "DDD")]).start()
        self._write_settings(srv.base_url)
        try:
            from notch_engine.converters.media import pdf
            out = pdf(self._blank_pdf(), {}, lambda f: None)
            self.assertIn("--- page 1 ---", out)
            self.assertIn("本页可能不完整", out,
                          "扫描版 PDF：仍截断的页必须标注")
        finally:
            srv.stop()

    def test_pdf_scan_page_complete_no_marker(self):
        srv = _FakeModelServer([("stop", "PAGE ONE")]).start()
        self._write_settings(srv.base_url)
        try:
            from notch_engine.converters.media import pdf
            out = pdf(self._blank_pdf(), {}, lambda f: None)
            self.assertIn("PAGE ONE", out)
            self.assertNotIn("可能不完整", out)
        finally:
            srv.stop()


if __name__ == "__main__":
    unittest.main()